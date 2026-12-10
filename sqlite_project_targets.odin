package main

import "core:c"
import "core:fmt"
import "core:strings"
import pr "protocol"
import sql "sqlite"
import db "workspace_db"

sqlite_customer_project_targets :: proc(
	store: ^db.Store,
	workspace: string,
	project, cursor: u64,
	q: pr.Customer_Project_Request,
	r: ^pr.Customer_Project_Response,
) -> c.int {
	if q.kind != "ticket" && q.kind != "review" do return sql.OK
	if q.op == "project_links" {
		PAGE :: ` FROM customer_project_targets l CROSS JOIN `
		SCOPE :: ` WHERE l.workspace=?1 AND l.project_id=?2 AND l.kind=CAST(?3 AS TEXT) AND l.target_id>?4 ORDER BY l.target_id LIMIT 21`
		query: cstring =
			`SELECT l.target_id,l.direct,l.task_count,t.title,t.status,t.assignee` +
			PAGE +
			`ticket_metadata t ON (t.workspace,t.asset_id)=(l.workspace,l.target_id)` +
			SCOPE
		if q.kind == "review" do query = `SELECT l.target_id,l.direct,l.task_count,t.label,coalesce(nullif(t.decision,''),'open')` + PAGE + `review_runs t ON (t.workspace,t.id)=(l.workspace,l.target_id)` + SCOPE
		s, rc := sqlite_chronicle_statement(store, query, workspace, {project, q.kind, cursor}); if rc != sql.OK do return rc
		defer sql.finalize(s)
		rows := make(type_of(r.links), 20); n := 0
		for {
			rc = sql.step(s); if rc == sql.DONE do break; if rc != sql.ROW do return rc
			if n == len(rows) {r.cursor = rows[n - 1].id; break}
			id, irc := sql.column_id(s, 0); if irc != sql.OK do return irc
			rows[n] = {
				kind       = q.kind,
				id         = fmt.aprintf("%d", id),
				direct     = sql.column_int64(s, 1) != 0,
				task_count = sql.column_int64(s, 2),
				title      = strings.clone(string(sql.column_bytes_view(s, 3))),
				status     = strings.clone(string(sql.column_bytes_view(s, 4))),
			}
			if q.kind == "ticket" do rows[n].assignee = strings.clone(string(sql.column_bytes_view(s, 5)))
			n += 1
		}
		r.links = rows[:n]; r.status = "ok"; return sql.OK
	}
	target, ok := pr.portal_account_id(q.target_id); if !ok do return sql.OK
	KEY :: ` WHERE (workspace,project_id,kind,target_id)=(?1,?2,CAST(?3 AS TEXT),?4)`
	if q.op == "project_unlink" {
		for query in ([2]cstring{`DELETE FROM customer_project_targets` + KEY + ` AND task_count=0`, `UPDATE customer_project_targets SET direct=0` + KEY + ` AND direct=1`}) {
			rc := sqlite_chronicle_execute(store, query, workspace, {project, q.kind, target}); if rc != sql.OK do return rc
		}
	} else {
		INSERT :: `INSERT INTO customer_project_targets SELECT ?1,?2,CAST(?3 AS TEXT),?4,1,0 FROM `
		UPSERT :: ` ON CONFLICT(workspace,project_id,kind,target_id) DO UPDATE SET direct=1`
		query: cstring = INSERT + `ticket_metadata WHERE (workspace,asset_id)=(?1,?4)` + UPSERT
		if q.kind == "review" do query = INSERT + `review_runs WHERE (workspace,id)=(?1,?4)` + UPSERT
		rc := sqlite_chronicle_execute(store, query, workspace, {project, q.kind, target}); if rc != sql.OK do return rc
		changed, crc := sqlite_slice_name_migration_scalar(store.db, "SELECT changes()"); if crc != sql.OK do return crc
		if changed == 0 {r.status = "not_found"; return sql.OK}
	}
	r.status = "ok"; return sql.OK
}
