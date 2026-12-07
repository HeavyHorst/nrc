package main

import "core:c"
import "core:fmt"
import "core:strings"
import pr "protocol"
import sql "sqlite"
import db "workspace_db"

sqlite_list_slices :: proc(store: ^db.Store, request: ^db.Request, output: ^db.Command_Output) -> c.int {
	req, err := pr.parseListTaskSlicesRequest(request.body)
	if err != nil || req.conv_id != 0 do return sql.CONSTRAINT
	if rc := db.finalize_slices(store); rc != sql.OK do return rc
	if req.has_name do return sqlite_search_slices(store, request, output, req)
	return sqlite_list_slices_indexed(store, request, output, req)
}

sqlite_slice_list_error :: proc(output: ^db.Command_Output, correlation: u32, message: string) -> c.int {
	msg := pr.TaskSliceList{correlation_id=correlation, error=transmute([]byte)message}
	buf, rc := db.command_frame(output, pr.getSizeTaskSliceList(msg)); if rc != sql.OK do return rc
	return pr.serializeTaskSliceList(msg, buf) == len(buf) ? sql.OK : sql.CONSTRAINT
}

SLICE_SUMMARY_OVERFLOW :: "Slice listing representation limit exceeded: member category exceeds 65535"

sqlite_slice_page :: proc(
	store: ^db.Store,
	request: ^db.Request,
	rows: ^sql.Statement,
	req: pr.ListTaskSlicesRequest,
	message: pr.TaskSliceList,
	output: ^db.Command_Output,
) -> c.int {
	msg := message
	msg.include_reviews = req.include_reviews
	msg.include_groups = req.include_groups
	rc: c.int
	groups: ^sql.Statement
	defer if groups != nil do sql.finalize(groups)
	if req.include_groups {
		rc = sql.prepare_v2(store.db, "SELECT group_id FROM slice_metadata WHERE workspace=?1 AND asset_id=?2", -1, &groups, nil)
		if rc != sql.OK do return rc
		if rc = sql.bind_bytes(groups, 1, transmute([]byte)request.workspace); rc != sql.OK do return rc
	}
	reviews: ^sql.Statement
	defer if reviews != nil do sql.finalize(reviews)
	if req.include_reviews {
		rc = sql.prepare_v2(
			store.db,
			`SELECT count(*) FROM slice_members m
 CROSS JOIN assets a ON a.workspace=m.workspace AND a.id=m.member_id
 WHERE m.workspace=?1 AND m.slice_id=?2 AND m.member_type=1 AND a.asset_type=?3`,
			-1,
			&reviews,
			nil,
		)
		if rc != sql.OK do return rc
		if rc = sql.bind_bytes(reviews, 1, transmute([]byte)request.workspace); rc != sql.OK do return rc
		if rc = sql.bind_int64(reviews, 3, i64(pr.AssetType.ReviewForm)); rc != sql.OK do return rc
	}
	entries := make([dynamic]pr.TaskSlice, 0, int(req.limit))
	defer {for entry in entries {delete(entry.name); delete(entry.owner)}; delete(entries)}
	size := pr.getSizeTaskSliceList(msg)
	budget := min(pr.MAX_PROTOCOL_PAYLOAD_SIZE, output.limit - size_of(db.Command_Frame))
	for {
		rc = sql.step(rows); if rc == sql.DONE do break
		if rc != sql.ROW do return rc
		if len(entries) == int(req.limit) {msg.has_more = true; break}
		entry := pr.TaskSlice {
			name  = sql.column_bytes_view(rows, 1),
			owner = sql.column_bytes_view(rows, 2),
		}
		entry.slice_id, rc = sql.column_id(rows, 0); if rc != sql.OK do return rc
		closed := sql.column_int64(rows, 3) != 0
		if closed do entry.flags += pr.TaskSliceFlag_CLOSED
		if req.has_name && sql.column_int64(rows, 15) != 0 do return sql.CORRUPT
		for dest, i in ([8]^u16{&entry.backlog, &entry.todo, &entry.in_progress, &entry.done, &entry.blocked, &entry.notes, &entry.files, &entry.tickets}) {
			value := sql.column_int64(rows, c.int(i + 5))
			if value > i64(max(u16)) do return sqlite_slice_list_error(output, req.correlation_id, SLICE_SUMMARY_OVERFLOW)
			dest^ = u16(value)
		}
		entry.oldest_active_at = sql.column_int64(rows, 13); entry.last_moved_at = sql.column_int64(rows, 14)
		entry_size := pr.getSizeTaskSlice(entry) + (req.include_reviews ? 4 : 0) + (req.include_groups ? 8 : 0)
		if size + entry_size > budget {if len(entries) == 0 do return sql.TOOBIG; msg.has_more = true; break}
		if groups != nil {
			if rc = sql.bind_id(groups, 2, entry.slice_id); rc != sql.OK do return rc
			if rc = sql.step(groups); rc != sql.ROW do return rc
			entry.group_id, rc = sql.column_id(groups, 0); if rc != sql.OK do return rc
			if rc = sql.reset(groups); rc != sql.OK do return rc
		}
		if reviews != nil {
			if rc = sql.bind_id(reviews, 2, entry.slice_id); rc != sql.OK do return rc
			if rc = sql.step(reviews); rc != sql.ROW do return rc
			count := sql.column_int64(reviews, 0)
			if count > i64(max(u32)) do return sql.TOOBIG
			entry.reviews = u32(count)
			if rc = sql.reset(reviews); rc != sql.OK do return rc
		}
		entry.name = transmute([]byte)strings.clone(string(entry.name)); entry.owner = transmute([]byte)strings.clone(string(entry.owner))
		append(&entries, entry); size += entry_size
		msg.next_cursor_closed = closed; msg.next_cursor_sort_at = sql.column_int64(rows, 4); msg.next_cursor_slice_id = entry.slice_id
	}
	msg.slices = entries[:]
	buf, frame_rc := db.command_frame(output, size); if frame_rc != sql.OK do return frame_rc
	return pr.serializeTaskSliceList(msg, buf) == len(buf) ? sql.OK : sql.CONSTRAINT
}

// Ordinary pages seek the durable ordering index before fetching record fields.
sqlite_list_slices_indexed :: proc(store: ^db.Store, request: ^db.Request, output: ^db.Command_Output, req: pr.ListTaskSlicesRequest) -> c.int {
	msg := pr.TaskSliceList {
		success        = true,
		correlation_id = req.correlation_id,
	}
	unfiltered := !req.has_owner && !req.has_group && len(req.project) == 0
	ungrouped := req.has_group && req.group_id == 0 && !req.has_owner && len(req.project) == 0
	with_counts := unfiltered && !req.has_cursor
	owner := req.has_owner ? " AND m.owner=?2" : ""
	group := req.has_group ? " AND m.group_id=?10" : ""
	group_index := req.has_group ? " INDEXED BY slice_group_page" : ""
	count_scope := " AND (?5 OR m.closed=0)"
	if req.has_group && !req.include_closed do count_scope = " AND m.closed=0"
	project :: "(?3=x'' OR EXISTS(SELECT 1 FROM slice_projects p WHERE p.workspace=m.workspace AND p.slice_id=m.asset_id AND p.project=?3))"
	project_from :: `FROM slice_projects p INDEXED BY slice_projects_filter
 CROSS JOIN slice_metadata m ON m.workspace=p.workspace AND m.asset_id=p.slice_id`
	count_query: string
	if unfiltered {
		// On the first unfiltered page, check closed slices even when they
		// are excluded from the total, just as the full-scan path did.
		count_query = `SELECT
 coalesce((SELECT sum(total) FROM slice_register_totals WHERE workspace=?1 AND closed IN (0,?4)),0),
 EXISTS(SELECT 1 FROM slice_register_issues WHERE workspace=?1 AND issue=2 AND closed IN (0,?5)),
 EXISTS(SELECT 1 FROM slice_register_issues WHERE workspace=?1 AND issue=1 AND closed IN (0,?5))`
	} else if ungrouped {
		count_query = `SELECT
 coalesce((SELECT sum(ungrouped) FROM slice_register_totals WHERE workspace=?1 AND closed IN (0,?4)),0),
 EXISTS(SELECT 1 FROM slice_register_issues i CROSS JOIN slice_metadata m ON m.workspace=i.workspace AND m.asset_id=i.slice_id
 WHERE i.workspace=?1 AND i.issue=2 AND i.closed IN (0,?5) AND m.group_id=?10),
 EXISTS(SELECT 1 FROM slice_register_issues i CROSS JOIN slice_metadata m ON m.workspace=i.workspace AND m.asset_id=i.slice_id
 WHERE i.workspace=?1 AND i.issue=1 AND i.closed IN (0,?5) AND m.group_id=?10)`
	} else if len(req.project) > 0 && !req.has_group {
		// Missing summaries remain an error even outside the selected project.
		// Count and overflow checks, however, only need that project's records.
		issue_owner :=
			req.has_owner ? " AND EXISTS(SELECT 1 FROM slice_metadata m WHERE m.workspace=i.workspace AND m.asset_id=i.slice_id AND m.owner=?2)" : ""
		count_query = fmt.aprintf(
			`SELECT
 coalesce(sum(?4 OR m.closed=0),0),
 coalesce(max(max(s.backlog,s.todo,s.in_progress,s.done,s.blocked,s.notes,s.files,s.tickets)>65535),0),
 EXISTS(SELECT 1 FROM slice_register_issues i WHERE i.workspace=?1 AND i.issue=1 AND i.closed IN (0,?5)%s)
 %s LEFT JOIN slice_summaries s ON s.workspace=m.workspace AND s.slice_id=m.asset_id
 WHERE p.workspace=?1 AND p.project=?3%s AND (?5 OR m.closed=0)`,
			issue_owner,
			project_from,
			owner,
		)
	} else {
		count_query = fmt.aprintf(
			`SELECT
 coalesce(sum(%s AND (?4 OR m.closed=0)),0),
 coalesce(max(%s AND max(s.backlog,s.todo,s.in_progress,s.done,s.blocked,s.notes,s.files,s.tickets)>65535),0),
 coalesce(max(s.slice_id IS NULL),0)
 FROM slice_metadata m%s LEFT JOIN slice_summaries s ON s.workspace=m.workspace AND s.slice_id=m.asset_id
 WHERE m.workspace=?1%s%s%s`,
			project,
			project,
			group_index,
			owner,
			group,
			count_scope,
		)
	}
	defer if !unfiltered && !ungrouped do delete(count_query)
	c_count := strings.clone_to_cstring(count_query); defer delete(c_count)
	count: ^sql.Statement
	rc := sql.prepare_v2(store.db, c_count, -1, &count, nil); if rc != sql.OK do return rc
	defer sql.finalize(count)
	if rc = sql.bind_bytes(count, 1, transmute([]byte)request.workspace); rc != sql.OK do return rc
	if rc = sql.bind_bytes(count, 2, req.owner); rc != sql.OK do return rc
	if rc = sql.bind_bytes(count, 3, req.project); rc != sql.OK do return rc
	if rc = sql.bind_int64(count, 4, req.include_closed ? 1 : 0); rc != sql.OK do return rc
	if rc = sql.bind_int64(count, 5, req.include_closed || with_counts ? 1 : 0); rc != sql.OK do return rc
	if req.has_group {if rc = sql.bind_id(count, 10, req.group_id); rc != sql.OK do return rc}
	if rc = sql.step(count); rc != sql.ROW do return rc
	if sql.column_int64(count, 2) != 0 do return sql.CORRUPT
	if sql.column_int64(count, 1) != 0 do return sqlite_slice_list_error(output, req.correlation_id, SLICE_SUMMARY_OVERFLOW)
	total := sql.column_int64(count, 0)
	if total > i64(max(u32)) do return sql.TOOBIG
	msg.total_count = u32(total)
	if with_counts {
		counts: ^sql.Statement
		rc = sql.prepare_v2(
			store.db,
			"SELECT coalesce(sum(total),0),coalesce(sum(covered),0) FROM workspace_task_counts WHERE workspace=?1 AND status!=?2",
			-1,
			&counts,
			nil,
		)
		if rc != sql.OK do return rc
		defer sql.finalize(counts)
		if rc = sql.bind_bytes(counts, 1, transmute([]byte)request.workspace); rc != sql.OK do return rc
		if rc = sql.bind_int64(counts, 2, i64(pr.TaskStatus.Note)); rc != sql.OK do return rc
		if rc = sql.step(counts); rc != sql.ROW do return rc
		all := sql.column_int64(counts, 0); covered := sql.column_int64(counts, 1)
		if all > i64(max(u32)) do return sql.TOOBIG
		msg.assigned_tasks = u32(covered); msg.unassigned_tasks = u32(all - covered)
	}
	index := req.has_owner ? "slice_owner_page" : "slice_page"
	if req.has_group do index = "slice_group_page"
	closed := req.include_closed ? "" : " AND m.closed=0"
	// A whole project fitting in one page has bounded sorting work. For larger
	// projects, keep the ordering-index seek rather than sorting every match.
	project_page := !req.has_group && len(req.project) > 0 && total <= i64(req.limit) + 1
	base: string
	if project_page {
		base = fmt.aprintf("SELECT m.asset_id AS id,m.closed,m.sort_at %s WHERE p.workspace=?1 AND p.project=?3%s%s", project_from, owner, closed)
	} else {
		base = fmt.aprintf(
			"SELECT m.asset_id AS id,m.closed,m.sort_at FROM slice_metadata m INDEXED BY %s WHERE m.workspace=?1%s%s%s AND %s",
			index,
			owner,
			closed,
			group,
			project,
		)
	}
	defer delete(base)
	keys: string
	if !req.has_cursor {
		keys = fmt.aprintf("%s ORDER BY closed,sort_at DESC,id LIMIT ?9", base)
	} else if !req.include_closed && req.cursor_closed {
		keys = fmt.aprintf("%s AND 0 LIMIT ?9", base)
	} else if project_page {
		// Visit project matches once, then sort narrow keys before loading fields.
		keys = fmt.aprintf(
			`%s AND (m.closed>?6 OR (m.closed=?6 AND
 (m.sort_at<?7 OR (m.sort_at=?7 AND m.asset_id>?8)))) ORDER BY closed,sort_at DESC,id LIMIT ?9`,
			base,
		)
	} else {
		// Disjoint ranges preserve mixed ASC/DESC ordering without OFFSET.
		// Each emits at most limit+1 keys; a project filter can examine more.
		later: string
		if req.include_closed && !req.cursor_closed {
			later = fmt.aprintf(" UNION ALL SELECT * FROM (%s AND m.closed>?6 ORDER BY closed,sort_at DESC,id LIMIT ?9)", base)
		}
		defer delete(later)
		keys = fmt.aprintf(
			`SELECT * FROM (%s AND m.closed=?6 AND m.sort_at=?7 AND m.asset_id>?8 ORDER BY closed,sort_at DESC,id LIMIT ?9)
 UNION ALL SELECT * FROM (%s AND m.closed=?6 AND m.sort_at<?7 ORDER BY closed,sort_at DESC,id LIMIT ?9)
 %s ORDER BY closed,sort_at DESC,id LIMIT ?9`,
			base,
			base,
			later,
		)
	}
	defer delete(keys)
	query := fmt.aprintf(
		`WITH page AS MATERIALIZED (%s)
 SELECT p.id,m.name,m.owner,p.closed,p.sort_at,s.backlog,s.todo,s.in_progress,s.done,s.blocked,s.notes,s.files,s.tickets,s.oldest,s.last_moved
 FROM page p CROSS JOIN slice_metadata m ON m.workspace=?1 AND m.asset_id=p.id
 CROSS JOIN slice_summaries s ON s.workspace=?1 AND s.slice_id=p.id
 ORDER BY p.closed,p.sort_at DESC,p.id`,
		keys,
	)
	defer delete(query)
	c_query := strings.clone_to_cstring(query); defer delete(c_query)
	rows: ^sql.Statement
	rc = sql.prepare_v2(store.db, c_query, -1, &rows, nil); if rc != sql.OK do return rc
	defer sql.finalize(rows)
	if rc = sql.bind_bytes(rows, 1, transmute([]byte)request.workspace); rc != sql.OK do return rc
	if rc = sql.bind_bytes(rows, 2, req.owner); rc != sql.OK do return rc
	if rc = sql.bind_bytes(rows, 3, req.project); rc != sql.OK do return rc
	if rc = sql.bind_int64(rows, 6, req.cursor_closed ? 1 : 0); rc != sql.OK do return rc
	if rc = sql.bind_int64(rows, 7, req.cursor_sort_at); rc != sql.OK do return rc
	if rc = sql.bind_id(rows, 8, req.cursor_slice_id); rc != sql.OK do return rc
	if rc = sql.bind_int64(rows, 9, i64(req.limit) + 1); rc != sql.OK do return rc
	if req.has_group {if rc = sql.bind_id(rows, 10, req.group_id); rc != sql.OK do return rc}
	return sqlite_slice_page(store, request, rows, req, msg, output)
}
