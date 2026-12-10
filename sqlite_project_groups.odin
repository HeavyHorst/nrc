package main

import "core:c"
import "core:fmt"
import "core:strings"
import pr "protocol"
import sql "sqlite"
import db "workspace_db"

sqlite_customer_project_groups :: proc(
	store: ^db.Store,
	w: string,
	project, cursor: u64,
	q: pr.Customer_Project_Request,
	r: ^pr.Customer_Project_Response,
) -> c.int {
	if q.op == "groups" {
		s, rc := sqlite_chronicle_statement(
			store,
			`SELECT id,title,open_count,active_count,done_count FROM customer_project_groups WHERE workspace=?1 AND project_id=?2 AND id>?3 AND title IS NOT NULL ORDER BY id LIMIT 51`,
			w,
			{project, cursor},
		); if rc != sql.OK do return rc
		defer sql.finalize(s)
		rows := make(type_of(r.groups), 50); n := 0
		for {
			rc = sql.step(s); if rc == sql.DONE do break; if rc != sql.ROW do return rc
			if n == len(rows) {r.cursor = rows[n - 1].id; break}
			id, irc := sql.column_id(s, 0); if irc != sql.OK do return irc
			rows[n] = {
				fmt.aprintf("%d", id),
				strings.clone(string(sql.column_bytes_view(s, 1))),
				sql.column_int64(s, 2),
				sql.column_int64(s, 3),
				sql.column_int64(s, 4),
			}; n += 1
		}
		r.groups = rows[:n]; r.status = "ok"; return sql.OK
	}
	if q.op != "group_delete" && !sqlite_customer_project_title(q.title) do return sql.OK
	if q.op == "group_create" {
		id, rc := sqlite_customer_project_next(
			store,
			w,
			`SELECT id FROM customer_project_groups WHERE workspace=?1 AND project_id=?2 ORDER BY id DESC LIMIT 1`,
			{project},
		); if rc != sql.OK do return rc
		rc = sqlite_chronicle_execute(
			store,
			`INSERT INTO customer_project_groups(workspace,project_id,id,title) VALUES(?1,?2,?3,CAST(?4 AS TEXT))`,
			w,
			{project, id, q.title},
		); if rc != sql.OK do return rc
		r.id = fmt.aprintf("%d", id)
	} else {
		id, ok := pr.portal_account_id(q.group_id); if !ok do return sql.OK
		SCOPE :: ` WHERE (workspace,project_id,id)=(?1,?2,?3) AND title IS NOT NULL`
		query: cstring = `UPDATE customer_project_groups SET title=CAST(?4 AS TEXT)` + SCOPE
		values := [?]SQLite_Projection_Value{project, id, q.title}; n := 3
		if q.op == "group_delete" {query = `UPDATE customer_project_groups SET title=NULL` + SCOPE; n = 2}
		rc := sqlite_chronicle_execute(store, query, w, values[:n]); if rc != sql.OK do return rc
		changed, crc := sqlite_slice_name_migration_scalar(store.db, "SELECT changes()"); if crc != sql.OK do return crc
		if changed == 0 {r.status = "not_found"; return sql.OK}
		if q.op == "group_delete" {
			rc = sqlite_chronicle_execute(
				store,
				`UPDATE customer_project_tasks SET group_id=zeroblob(8),revision=revision+1 WHERE workspace=?1 AND project_id=?2 AND group_id=?3`,
				w,
				{project, id},
			); if rc != sql.OK do return rc
		}
	}
	r.status = "ok"; return sql.OK
}
