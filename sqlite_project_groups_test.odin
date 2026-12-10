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
test_project_groups_preserve_membership_and_task_revisions :: proc(t: ^testing.T) {
	arena: virtual.Arena; assert(virtual.arena_init_growing(&arena) == nil); defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir, e := os.make_directory_temp("", "groups-*", context.allocator); assert(e == nil); defer os.remove_all(dir)
	s, rc := db.open(strings.clone_to_cstring(fmt.aprintf("%s/groups.db", dir)), create = true); assert(rc == sql.OK); defer db.close(&s)
	assert(db.begin(&s) == sql.OK)
	assert(sqlite_chronicle_execute(&s, `INSERT INTO assets VALUES(?1,?2,0,0,zeroblob(8),x'',1,1,0,0,x'',x'')`, "w", {u64(1)}) == sql.OK)
	for id in 1 ..= 2 {assert(sqlite_chronicle_execute(&s, `INSERT INTO customer_projects VALUES(?1,?2,?3,'Project')`, "w", {u64(id), u64(1)}) == sql.OK)}
	call :: proc(t: ^testing.T, s: ^db.Store, q: pr.Customer_Project_Request, expected := "ok") -> pr.Customer_Project_Response {
		req := db.Request {
			workspace = "w",
			subject   = "staff",
		}; r := pr.Customer_Project_Response {
			status = "invalid",
		}
		request := q; if request.project_id == "" do request.project_id = "1"
		testing.expect_value(t, sqlite_customer_project_dispatch(s, &req, request, &r), sql.OK)
		testing.expect_value(t, r.status, expected); return r
	}
	call(t, &s, {op = "group_create", title = " "}, "invalid")
	testing.expect_value(t, call(t, &s, {op = "group_create", title = "Build"}).id, "1")
	call(t, &s, {op = "task_create", project_id = "2", title = "Wrong project", group_id = "1"}, "not_found")
	call(t, &s, {op = "group_rename", project_id = "2", title = "Wrong project", group_id = "1"}, "not_found")
	call(t, &s, {op = "group_rename", title = "Phase", group_id = "1"})
	call(t, &s, {op = "task_create", title = "A", group_id = "1", urgent = true})
	call(t, &s, {op = "task_create", title = "B", group_id = "1"})
	call(t, &s, {op = "task_create", title = "C"})
	call(t, &s, {op = "task_update", title = "A", task_id = "1", if_revision = "1", status = 1, urgent = true}) // Old client omits group_id.
	filtered := call(
		t,
		&s,
		{op = "tasks", group_id = "1", urgent_only = true},
	); testing.expect(t, len(filtered.tasks) == 1 && filtered.tasks[0].group_id == "1")
	groups := call(t, &s, {op = "groups"}).groups; assert(len(groups) == 1)
	testing.expect(t, groups[0].open_count == 1 && groups[0].active_count == 1 && groups[0].done_count == 0 && groups[0].title == "Phase")
	call(t, &s, {op = "task_update", title = "A", task_id = "1", if_revision = "2", status = 2, group_id = "0"})
	ungrouped := call(t, &s, {op = "tasks", group_id = "0"}).tasks; testing.expect(t, len(ungrouped) == 2 && ungrouped[0].group_id == "0")
	call(t, &s, {op = "group_delete", group_id = "1"})
	call(t, &s, {op = "task_update", title = "B", task_id = "2", if_revision = "1"}, "conflict")
	all :=
		call(t, &s, {op = "tasks"}).tasks; testing.expect(t, len(all) == 3 && all[0].revision == "3" && all[1].revision == "2" && all[1].group_id == "0" && all[2].revision == "1")
	testing.expect_value(t, len(call(t, &s, {op = "groups"}).groups), 0)
	call(t, &s, {op = "task_create", title = "Old ID", group_id = "1"}, "not_found")
	testing.expect_value(t, call(t, &s, {op = "group_create", title = "Again"}).id, "2")
	testing.expect_value(t, call(t, &s, {op = "group_create", project_id = "2", title = "Other"}).id, "1")
	assert(db.commit(&s) == sql.OK)
}
