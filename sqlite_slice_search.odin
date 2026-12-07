package main

import "core:c"
import "core:fmt"
import "core:strings"
import pr "protocol"
import sql "sqlite"
import db "workspace_db"

sqlite_search_slices :: proc(store: ^db.Store, request: ^db.Request, output: ^db.Command_Output, req: pr.ListTaskSlicesRequest) -> c.int {
	if strings.rune_count(string(req.name)) < 3 || strings.contains(string(req.name), "\x00") {
		return sqlite_slice_list_error(output, req.correlation_id, "Slice name search requires at least 3 characters and no NUL bytes")
	}
	if req.has_cursor && (req.cursor_sort_at >= 0 || req.cursor_sort_at == min(i64)) {
		return sqlite_slice_list_error(output, req.correlation_id, "Restart the slice name search to load more results")
	}
	name := strings.to_lower(string(req.name)); defer delete(name)
	owner := req.has_owner ? " AND d.owner=?3" : ""
	group := req.has_group ? " AND d.group_id=?4" : ""
	closed := req.include_closed ? "" : " AND d.closed=0"
	project := len(req.project) == 0 ? "" : ` AND EXISTS(SELECT 1 FROM slice_projects p WHERE p.workspace=d.workspace AND p.slice_id=d.asset_id AND p.project=?5)`
	cursor := req.has_cursor ? " AND d.docid<?6" : ""
	seek, scope_from, secondary := group, "slice_name_docs d INDEXED BY slice_docs_group", owner
	covered := false
	{
		by_owner := !req.has_group
		if req.has_owner && req.has_group {
			// Prefer the shorter sample, or the one that reaches further below
			// the cursor when both ranges have 32 entries.
			query := fmt.aprintf(`WITH owner_sample AS (
 SELECT count(*) AS n,min(docid) AS tail FROM (SELECT d.docid FROM slice_name_docs d INDEXED BY slice_docs_owner
 WHERE d.workspace=?1 AND d.owner=?3%s ORDER BY d.docid DESC LIMIT 32)
 ), group_sample AS (
 SELECT count(*) AS n,min(docid) AS tail FROM (SELECT d.docid FROM slice_name_docs d INDEXED BY slice_docs_group
 WHERE d.workspace=?1 AND d.group_id=?4%s ORDER BY d.docid DESC LIMIT 32)
 ) SELECT CASE WHEN o.n<>g.n THEN o.n<g.n WHEN o.n<32 THEN 1 ELSE o.tail<=g.tail END
 FROM owner_sample o CROSS JOIN group_sample g`, cursor, cursor)
			defer delete(query)
			sample, rc := sqlite_slice_search_prepare(store, request.workspace, req, "", query)
			if rc != sql.OK do return rc
			defer sql.finalize(sample)
			if rc = sql.step(sample); rc != sql.ROW do return rc
			by_owner = sql.column_int64(sample, 0) != 0
		}
		if !req.has_owner && !req.has_group {
			seek, scope_from, secondary = "", "slice_name_docs d INDEXED BY slice_docs_workspace", ""
		} else if by_owner {
			seek, scope_from, secondary = owner, "slice_name_docs d INDEXED BY slice_docs_owner", group
		}
		// Secondary filters must not hide work from the budget. One extra
		// row distinguishes reaching the end from exhausting the budget.
		query := fmt.aprintf(`SELECT CASE WHEN instr(d.name_lower,?2)>0%s%s%s THEN 1 ELSE 0 END
 FROM %s WHERE d.workspace=?1%s%s ORDER BY d.docid DESC LIMIT ?7`,
			secondary, closed, project, scope_from, seek, cursor)
		defer delete(query)
		probe, rc := sqlite_slice_search_prepare(store, request.workspace, req, name, query)
		if rc != sql.OK do return rc
		defer sql.finalize(probe)
		need := int(req.limit) + 1
		budget := 4 * need
		if rc = sql.bind_int64(probe, 7, i64(budget + 1)); rc != sql.OK do return rc
		for i in 0 ..= budget {
			rc = sql.step(probe)
			if rc == sql.DONE {covered = true; break}
			if rc != sql.ROW do return rc
			if i == budget do break
			need -= int(sql.column_int64(probe, 0))
			if need == 0 {covered = true; break}
		}
	}
	from, match, order := "slice_name_trigrams CROSS JOIN slice_name_docs d ON d.docid=slice_name_trigrams.rowid",
		` AND slice_name_trigrams MATCH ('"'||replace(CAST(?2 AS TEXT),'"','""')||'"') AND instr(d.name_lower,?2)>0`, "slice_name_trigrams.rowid"
	if covered {
		from = scope_from
		match, order = " AND instr(d.name_lower,?2)>0", "d.docid"
	}
	page_cursor := req.has_cursor ? (covered ? cursor : " AND slice_name_trigrams.rowid<?6") : ""
	query := fmt.aprintf(`SELECT m.asset_id,m.name,m.owner,m.closed,-d.docid,
 s.backlog,s.todo,s.in_progress,s.done,s.blocked,s.notes,s.files,s.tickets,s.oldest,s.last_moved,s.slice_id IS NULL
 FROM %s CROSS JOIN slice_metadata m ON m.workspace=d.workspace AND m.asset_id=d.asset_id
 LEFT JOIN slice_summaries s ON s.workspace=d.workspace AND s.slice_id=d.asset_id
 WHERE d.workspace=?1%s%s%s%s%s%s ORDER BY %s DESC LIMIT ?7`,
		from, match, owner, group, closed, project, page_cursor, order)
	defer delete(query)
	rows, rc := sqlite_slice_search_prepare(store, request.workspace, req, name, query)
	if rc != sql.OK do return rc
	defer sql.finalize(rows)
	if rc = sql.bind_int64(rows, 7, i64(req.limit) + 1); rc != sql.OK do return rc
	return sqlite_slice_page(store, request, rows, req, {success=true, correlation_id=req.correlation_id}, output)
}

sqlite_slice_search_prepare :: proc(store: ^db.Store, workspace: string, req: pr.ListTaskSlicesRequest, name, query: string) -> (^sql.Statement, c.int) {
	c_query := strings.clone_to_cstring(query); defer delete(c_query)
	s: ^sql.Statement
	rc := sql.prepare_v2(store.db, c_query, -1, &s, nil)
	if rc != sql.OK do return nil, rc
	ok := false
	defer if !ok do sql.finalize(s)
	if rc = sql.bind_bytes(s, 1, transmute([]byte)workspace); rc != sql.OK do return nil, rc
	if name != "" {
		if rc = sql.bind_bytes(s, 2, transmute([]byte)name); rc != sql.OK do return nil, rc
		if len(req.project) != 0 {if rc = sql.bind_bytes(s, 5, req.project); rc != sql.OK do return nil, rc}
	}
	if req.has_owner {if rc = sql.bind_bytes(s, 3, req.owner); rc != sql.OK do return nil, rc}
	if req.has_group {if rc = sql.bind_id(s, 4, req.group_id); rc != sql.OK do return nil, rc}
	if req.has_cursor {if rc = sql.bind_int64(s, 6, -req.cursor_sort_at); rc != sql.OK do return nil, rc}
	ok = true
	return s, sql.OK
}
