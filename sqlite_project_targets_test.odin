package main

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import pr "protocol"
import sql "sqlite"
import db "workspace_db"

@(test)
test_project_inspector_sources_counts_and_scope :: proc(t: ^testing.T) {
	arena: virtual.Arena
	assert(virtual.arena_init_growing(&arena) == nil); defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir, err := os.make_directory_temp("", "inspector-*", context.allocator); assert(err == nil); defer os.remove_all(dir)
	s, rc := db.open(strings.clone_to_cstring(fmt.aprintf("%s/test.db", dir)), create = true); assert(rc == sql.OK); defer db.close(&s)
	assert(db.begin(&s) == sql.OK)
	exec :: sqlite_chronicle_execute
	for w in ([2]string{"first", "other"}) {
		assert(exec(&s, `INSERT INTO assets VALUES(?1,?2,0,0,zeroblob(8),x'',1,1,0,0,x'',x'')`, w, {u64(1)}) == sql.OK)
		assert(exec(&s, `INSERT INTO customer_projects VALUES(?1,?2,?2,'Project')`, w, {u64(1)}) == sql.OK)
	}
	for id in 1 ..= 21 {
		assert(
			exec(
				&s,
				`INSERT INTO review_runs(workspace,id,form_id,label,kind,previous_run,revision) VALUES(?1,?2,?3,?4,'qa',zeroblob(8),1)`,
				"first",
				{u64(id), u64(1), "QA run"},
			) ==
			sql.OK,
		)
	}
	call :: proc(
		t: ^testing.T,
		s: ^db.Store,
		op: string,
		target := "1",
		kind := "review",
		cursor := "",
		w := "first",
		portal := false,
	) -> pr.Customer_Project_Response {
		req := db.Request {
			workspace          = w,
			subject            = "staff",
			portal_account_bot = portal,
		}; r := pr.Customer_Project_Response {
			status = "invalid",
		}
		q := pr.Customer_Project_Request {
			op         = op,
			project_id = "1",
			kind       = kind,
			target_id  = target,
			cursor     = cursor,
		}
		testing.expect_value(t, sqlite_customer_project_dispatch(s, &req, q, &r), sql.OK); return r
	}
	for id in 1 ..= 21 {testing.expect_value(t, call(t, &s, "project_link", fmt.aprintf("%d", id)).status, "ok")}
	for op in ([3]string{"project_links", "project_link", "project_unlink"}) {testing.expect_value(t, call(t, &s, op, portal = true).status, "forbidden")}
	testing.expect_value(t, call(t, &s, "project_link", w = "other").status, "not_found")
	testing.expect_value(t, call(t, &s, "project_link", kind = "ticket").status, "not_found")
	testing.expect_value(t, call(t, &s, "project_link", kind = "form").status, "invalid")
	testing.expect_value(t, call(t, &s, "project_links", cursor = "bad").status, "invalid")
	for id in 1 ..= 3 {
		assert(exec(&s, `INSERT INTO customer_project_tasks VALUES(?1,?2,?3,1,'Task','',0,0,'[]','','',zeroblob(8))`, "first", {u64(1), u64(id)}) == sql.OK)
		assert(exec(&s, `INSERT INTO customer_project_links VALUES(?1,?2,?3,'review',?2)`, "first", {u64(1), u64(id)}) == sql.OK)
	}
	assert(exec(&s, `UPDATE customer_project_tasks SET status=1 WHERE workspace=?1 AND id=?2`, "first", {u64(2)}) == sql.OK)
	assert(exec(&s, `UPDATE customer_project_tasks SET status=2 WHERE workspace=?1 AND id=?2`, "first", {u64(3)}) == sql.OK)
	projects := call(t, &s, "list").projects; assert(len(projects) == 1)
	testing.expect(t, projects[0].open_count == 1 && projects[0].active_count == 1 && projects[0].done_count == 1)
	page := call(t, &s, "project_links"); assert(len(page.links) == 20); testing.expect_value(t, page.cursor, "20")
	link := page.links[0]; testing.expect(t, link.direct && link.task_count == 3 && link.title == "QA run" && link.status == "open")
	last := call(t, &s, "project_links", cursor = page.cursor); testing.expect(t, len(last.links) == 1 && last.links[0].id == "21" && last.cursor == "")
	testing.expect_value(t, call(t, &s, "project_unlink").status, "ok")
	derived := call(t, &s, "project_links").links[0]; testing.expect(t, !derived.direct && derived.task_count == 3)
	assert(exec(&s, `DELETE FROM customer_project_tasks WHERE workspace=?1`, "first", nil) == sql.OK)
	after := call(t, &s, "project_links"); testing.expect(t, len(after.links) == 20 && after.links[0].id == "2" && after.cursor == "")
	counts := call(t, &s, "list").projects[0]; testing.expect(t, counts.open_count == 0 && counts.active_count == 0 && counts.done_count == 0)
	assert(db.commit(&s) == sql.OK)
}
