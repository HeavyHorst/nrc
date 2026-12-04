package main

import "core:c"
import pr "protocol"
import sql "sqlite"
import db "workspace_db"

// Counts are maintained with mutations; time buckets use the request clock.
sqlite_collect_overview :: proc(store: ^db.Store, workspace: string, now: i64) -> (msg: pr.WorkspaceOverview, rc: c.int) {
	msg.sampled_at = now
	if rc = db.finalize_slices(store); rc != sql.OK do return
	s: ^sql.Statement
	rc = sql.prepare_v2(store.db, "SELECT status,total,covered FROM workspace_task_counts WHERE workspace=?1 AND total>0 ORDER BY status", -1, &s, nil)
	if rc != sql.OK do return
	defer sql.finalize(s)
	if rc = sql.bind_bytes(s, 1, transmute([]byte)workspace); rc != sql.OK do return
	total: i64
	for {
		rc = sql.step(s); if rc == sql.DONE do break
		if rc != sql.ROW do return
		status := sql.column_int64(s, 0)
		count := sql.column_int64(s, 1)
		total += count
		if total > i64(max(u32)) {
			msg.error = transmute([]byte)string("Overview counter representation limit exceeded")
			return msg, sql.OK
		}
		if status == i64(pr.TaskStatus.Note) do continue
		if status < 0 || status >= i64(len(msg.status_counts)) {
			msg.error = transmute([]byte)string("Overview found an unsupported stored task status")
			return msg, sql.OK
		}
		assigned := sql.column_int64(s, 2)
		msg.status_counts[int(status)] = u32(count)
		msg.assigned_tasks += u32(assigned)
		msg.unassigned_tasks += u32(count - assigned)
	}
	// Coverage includes closed slices; the buckets include open slices only.
	slices: ^sql.Statement
	rc = sql.prepare_v2(
		store.db,
		`SELECT kind,bucket,n FROM overview_counts WHERE workspace=?1 AND kind=0
 UNION ALL SELECT kind,bucket,n FROM overview_counts WHERE workspace=?1 AND kind=1 AND bucket=-1`,
		-1,
		&slices,
		nil,
	)
	if rc != sql.OK do return
	defer sql.finalize(slices)
	if rc = sql.bind_bytes(slices, 1, transmute([]byte)workspace); rc != sql.OK do return
	open, absent: i64
	for {
		rc = sql.step(slices); if rc == sql.DONE do break
		if rc != sql.ROW do return
		kind, bucket, n := sql.column_int64(slices, 0), sql.column_int64(slices, 1), sql.column_int64(slices, 2)
		if n > i64(max(u32)) || (kind == 0 && bucket < 5 && n > i64(max(u32)) - open) {
			msg.error = transmute([]byte)string("Overview counter representation limit exceeded")
			return msg, sql.OK
		}
		if kind == 0 && bucket < 5 do open += n
		if kind == 1 {absent = n} else if bucket < 5 {msg.size_buckets[bucket] = u32(n)} else {msg.blocked_buckets[bucket - 5] = u32(n)}
	}
	msg.open_slices = u32(open)
	msg.age_buckets[4] = u32(absent)
	if open == absent {msg.success = true; return msg, sql.OK}
	hour :: i64(3_600_000_000_000)
	cutoffs: [3]i64
	for days, i in ([3]i64{8, 31, 91}) do cutoffs[i] = max(now, days * 24 * hour) - days * 24 * hour
	age: ^sql.Statement
	// Whole hours are counted in one bounded range scan. Only the hour
	// containing each exact (exclusive) cutoff needs individual timestamps.
	rc = sql.prepare_v2(
		store.db,
		`SELECT
 coalesce(sum(n) FILTER (WHERE bucket>?2),0),
 coalesce(sum(n) FILTER (WHERE bucket>?3),0),coalesce(sum(n),0)
 FROM overview_counts WHERE workspace=?1 AND kind=1 AND bucket>?4`,
		-1,
		&age,
		nil,
	)
	if rc != sql.OK do return
	defer sql.finalize(age)
	if rc = sql.bind_bytes(age, 1, transmute([]byte)workspace); rc != sql.OK do return
	for cutoff, i in cutoffs {if rc = sql.bind_int64(age, c.int(i + 2), cutoff / hour); rc != sql.OK do return}
	if rc = sql.step(age); rc != sql.ROW do return msg, rc == sql.DONE ? sql.CORRUPT : rc
	edge: ^sql.Statement
	// Keep the parameterized lower bound before the partial-index predicate:
	// SQLite can otherwise start this seek at zero and scan preceding hours.
	rc = sql.prepare_v2(
		store.db,
		`SELECT count(*) FROM overview_counts h
 CROSS JOIN slice_summaries s INDEXED BY overview_oldest ON s.workspace=h.workspace
 CROSS JOIN slice_metadata m ON m.workspace=s.workspace AND m.asset_id=s.slice_id
 WHERE h.workspace=?1 AND h.kind=1 AND h.bucket=?4 AND s.oldest>?2 AND s.oldest>0 AND s.oldest<?3 AND m.closed=0`,
		-1,
		&edge,
		nil,
	)
	if rc != sql.OK do return
	defer sql.finalize(edge)
	if rc = sql.bind_bytes(edge, 1, transmute([]byte)workspace); rc != sql.OK do return
	previous: i64
	for cutoff, i in cutoffs {
		if rc = sql.bind_int64(edge, 2, cutoff); rc != sql.OK do return
		if rc = sql.bind_int64(edge, 3, (cutoff / hour + 1) * hour); rc != sql.OK do return
		if rc = sql.bind_int64(edge, 4, cutoff / hour); rc != sql.OK do return
		if rc = sql.step(edge); rc != sql.ROW do return msg, rc == sql.DONE ? sql.CORRUPT : rc
		count := sql.column_int64(age, c.int(i)) + sql.column_int64(edge, 0)
		if count < previous || count > open - absent do return msg, sql.CORRUPT
		msg.age_buckets[i] = u32(count - previous)
		previous = count
		if rc = sql.reset(edge); rc != sql.OK do return
	}
	msg.age_buckets[3] = u32(open - absent - previous)
	msg.success = true
	return msg, sql.OK
}

sqlite_workspace_overview :: proc(store: ^db.Store, request: ^db.Request, output: ^db.Command_Output) -> c.int {
	req, err := pr.parseListTaskProjectsRequest(request.body)
	if err != nil || req.conv_id != 0 do return sql.CONSTRAINT
	msg, rc := sqlite_collect_overview(store, request.workspace, request.timestamp)
	if rc != sql.OK do return rc
	msg.correlation_id = req.correlation_id
	buf, frame_rc := db.command_frame(output, pr.getSizeWorkspaceOverview(msg))
	if frame_rc != sql.OK do return frame_rc
	return pr.serializeWorkspaceOverview(msg, buf) == len(buf) ? sql.OK : sql.CONSTRAINT
}
