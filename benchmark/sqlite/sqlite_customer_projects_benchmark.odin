package sqlite_bench

import nrc "../.."
import "../../clock"
import pr "../../protocol"
import sql "../../sqlite"
import db "../../workspace_db"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(test)
benchmark_sqlite_customer_projects :: proc(t: ^testing.T) {
	enabled := os.get_env("BENCH_SQLITE_CUSTOMER_PROJECTS", context.allocator); defer delete(enabled)
	if enabled != "1" do return
	base := os.get_env("BENCH_SQLITE_DIR", context.allocator); defer delete(base)
	old_key := nrc.portal_account_service_key
	nrc.portal_account_service_key = nrc.PORTAL_TEST_KEY
	defer nrc.portal_account_service_key = old_key
	for n in ([3]int{1000, 10000, 100000}) {
		dir, err := os.make_directory_temp(base, "nrc-project-bench-*", context.allocator); if !testing.expect(t, err == nil) do return
		defer {os.remove_all(dir); delete(dir)}
		path := fmt.aprintf("%s/shard.db", dir); defer delete(path)
		cpath := strings.clone_to_cstring(path); defer delete(cpath)
		store, rc := db.open(cpath, create = true); if !testing.expect_value(t, rc, sql.OK) do return
		defer db.close(&store)
		project_bench_seed(&store, n)
		if !project_bench_cases(t, &store, n) do return
	}
}

project_bench_seed :: proc(s: ^db.Store, n: int) {
	exec :: nrc.sqlite_chronicle_execute
	assert(db.begin(s) == sql.OK)
	for typ, i in ([?]pr.AssetType{.CustomerCompany, .Ticket, .ReviewForm, .CustomerContact, .CustomerContact}) {
		assert(exec(s, `INSERT INTO assets VALUES(?1,?2,?3,0,zeroblob(8),x'',1,1,0,0,x'',x'')`, "bench", {u64(i + 1), i64(typ)}) == sql.OK)
	}
	assert(
		exec(
			s,
			`UPDATE assets SET preview=?3 WHERE workspace=?1 AND id=?2`,
			"bench",
			{u64(1), `{"version":1,"ticket_groups":[{"id":"support","name":"Support","contact_ids":["4","5"]}]}`},
		) ==
		sql.OK,
	)
	assert(
		exec(
			s,
			`UPDATE assets SET preview=?3 WHERE workspace=?1 AND id=?2`,
			"bench",
			{u64(2), `{"version":1,"title":"Shared","company_id":"1","contact_id":"5","requester":"other@example.test","status":"open"}`},
		) ==
		sql.OK,
	)
	for cid in 4 ..= 5 {assert(exec(s, `INSERT INTO edges VALUES(?1,?2,?3,?2,?3,?4,?5,1,x'61')`, "bench", {u64(cid), i64(pr.TargetType.Asset), u64(1), i64(pr.RelationType.MemberOf)}) == sql.OK)}
	assert(
		exec(
			s,
			`INSERT INTO portal_accounts(workspace,id,revision,login,requester,name,company_id,contact_id,password_hash,disabled) VALUES(?1,?2,1,?3,?4,?3,?2,?6,?5,0)`,
			"bench",
			{u64(1), "member", "member@example.test", nrc.PORTAL_TEST_HASH, u64(4)},
		) ==
		sql.OK,
	)
	assert(
		exec(
			s,
			`INSERT INTO ticket_metadata(workspace,asset_id,title,status,assignee,company_id,contact_id,requester,requester_name,priority,follow_up_at) VALUES(?1,?2,x'',x'',x'',zeroblob(8),zeroblob(8),?3,x'',x'',0)`,
			"bench",
			{u64(2), "other@example.test"},
		) ==
		sql.OK,
	)
	assert(
		exec(
			s,
			`INSERT INTO review_runs(workspace,id,form_id,label,kind,previous_run,revision) VALUES(?1,?2,?2,x'61','customer',zeroblob(8),1)`,
			"bench",
			{u64(3)},
		) ==
		sql.OK,
	)
	assert(
		exec(s, `INSERT INTO review_participants VALUES(?1,?2,?3,'portal',?4,x'61',0,zeroblob(8))`, "bench", {u64(3), u64(1), "member@example.test"}) ==
		sql.OK,
	)
	for i in 1 ..= n {
		id := u64(i)
		assert(exec(s, `INSERT INTO customer_projects VALUES(?1,?2,?3,'Pilot')`, "bench", {id, u64(1)}) == sql.OK)
		assert(
			exec(
				s,
				`INSERT INTO customer_project_tasks VALUES(?1,?2,?3,1,'Import','Sample task',0,?4,'["Import"]','Support','2028-02-29',zeroblob(8))`,
				"bench",
				{u64(1), id, i64(i % 31 == 0)},
			) ==
			sql.OK,
		)
		assert(
			exec(
				s,
				`INSERT INTO customer_project_comments(workspace,project_id,task_id,id,author,body) VALUES(?1,?2,?2,?3,'Support','Comment')`,
				"bench",
				{u64(1), id},
			) ==
			sql.OK,
		)
		file := fmt.aprintf("att_%032x", id); defer delete(file)
		assert(exec(s, `INSERT INTO customer_project_files VALUES(?1,?2,?3,?4,?5,73)`, "bench", {u64(1), id, file, "Brief.txt"}) == sql.OK)
	}
	for project in ([2]u64{1, u64(n)}) do assert(exec(s, `INSERT INTO customer_project_members VALUES(?1,?2,?3)`, "bench", {project, u64(1)}) == sql.OK)
	// A large roster on this shard must not be materialized for another workspace's deadline page.
	assert(exec(s, `INSERT INTO assets VALUES(?1,?2,0,0,zeroblob(8),x'',1,1,0,0,x'',x'')`, "neighbor", {u64(1)}) == sql.OK)
	assert(exec(s, `INSERT INTO customer_projects VALUES(?1,?2,?2,'Neighbor')`, "neighbor", {u64(1)}) == sql.OK)
	assert(
		exec(
			s,
			`INSERT INTO customer_project_people SELECT 1000000+row_number() OVER (),?1,id,x'61' FROM customer_projects WHERE workspace=CAST('bench' AS BLOB)`,
			"neighbor",
			nil,
		) ==
		sql.OK,
	)
	assert(
		exec(s, `INSERT INTO customer_project_staff SELECT workspace,?2,id FROM customer_project_people WHERE workspace=?1`, "neighbor", {u64(1)}) == sql.OK,
	)
	assert(exec(s, `INSERT INTO customer_project_people VALUES(1,?1,CAST('staff' AS BLOB),CAST('Support' AS BLOB))`, "bench", nil) == sql.OK)
	for kind, i in ([2]string{"ticket", "review"}) do assert(exec(s, `INSERT INTO customer_project_links VALUES(?1,?2,?2,CAST(?3 AS TEXT),?4)`, "bench", {u64(1), kind, u64(i + 2)}) == sql.OK)
	assert(
		exec(
			s,
			`INSERT INTO review_runs(workspace,id,form_id,label,kind,previous_run,revision) SELECT workspace,id,?2,x'61','customer',zeroblob(8),1 FROM customer_projects WHERE workspace=?1 AND id!=?2`,
			"bench",
			{u64(3)},
		) ==
		sql.OK,
	)
	assert(
		exec(
			s,
			`INSERT INTO customer_project_targets SELECT workspace,?2,'review',id,1,0 FROM review_runs WHERE workspace=?1 ON CONFLICT DO UPDATE SET direct=1`,
			"bench",
			{u64(1)},
		) ==
		sql.OK,
	)
	assert(
		exec(
			s,
			`INSERT INTO customer_project_groups(workspace,project_id,id,title) SELECT workspace,?2,id,'Phase' FROM customer_projects WHERE workspace=?1`,
			"bench",
			{u64(1)},
		) ==
		sql.OK,
	)
	assert(exec(s, `UPDATE customer_project_tasks SET group_id=?2 WHERE workspace=?1 AND project_id=?2`, "bench", {u64(1)}) == sql.OK)
	assert(db.commit(s) == sql.OK)
}

project_bench_cases :: proc(t: ^testing.T, s: ^db.Store, n: int) -> bool {
	exec :: nrc.sqlite_chronicle_execute
	focus := os.get_env("BENCH_SQLITE_PROJECT_FEEDS_ONLY", context.allocator); defer delete(focus)
	inspector := os.get_env("BENCH_SQLITE_PROJECT_INSPECTOR_ONLY", context.allocator); defer delete(inspector)
	if focus == "1" {assert(exec(s, `INSERT INTO customer_project_staff VALUES(?1,?2,1)`, "bench", {u64(1)}) == sql.OK)}
	for label in ([?]string{"inspector_counts", "inspector_ticket", "inspector_reviews", "inspector_deep", "inspector_link", "inspector_unlink", "inspector_groups", "inspector_groups_deep", "inspector_group_tasks", "inspector_group_urgent", "inspector_group_create", "inspector_group_rename", "inspector_group_delete", "staff_list", "directory", "staff_add", "assignees", "attention_empty", "attention_sparse", "calendar_empty", "calendar_sparse", "calendar_deep", "attention_first", "attention_deep", "staff_remove", "portal_sparse_list", "portal_empty_page", "tasks", "choices_first", "choices_staff_deep", "choices_portal_deep", "urgent_tasks", "urgent_none", "urgent_last", "portal_assigned_last", "task_get", "comments_next", "files", "staff_links", "portal_links", "gc_reference_rows", "create", "grant", "revoke", "task_create", "task_update", "comment_add", "attach", "unlink", "link"}) {
		if inspector == "1" && !strings.has_prefix(label, "inspector_") do continue
		if focus == "1" && !strings.has_prefix(label, "attention_") && !strings.has_prefix(label, "calendar_") do continue
		switch label {
		case "tasks":
			assert(db.begin(s) == sql.OK)
			assert(
				exec(
					s,
					`INSERT INTO portal_accounts SELECT workspace,id,1,id,id,CAST('Portal' AS BLOB),?2,zeroblob(8),?3,0 FROM customer_projects WHERE workspace=?1 AND id>?2`,
					"bench",
					{u64(1), nrc.PORTAL_TEST_HASH},
				) ==
				sql.OK,
			)
			assert(
				exec(s, `INSERT INTO customer_project_members SELECT workspace,?2,id FROM portal_accounts WHERE workspace=?1 AND id>?2`, "bench", {u64(1)}) ==
				sql.OK,
			)
			assert(
				exec(
					s,
					`INSERT INTO customer_project_people SELECT row_number() OVER (ORDER BY id)+1,workspace,id,CAST('Staff' AS BLOB) FROM customer_projects WHERE workspace=?1 AND id>?2`,
					"bench",
					{u64(1)},
				) ==
				sql.OK,
			)
			assert(
				exec(s, `INSERT INTO customer_project_staff SELECT workspace,?2,id FROM customer_project_people WHERE workspace=?1`, "bench", {u64(1)}) ==
				sql.OK,
			)
			assert(
				exec(
					s,
					`UPDATE customer_project_tasks SET assignee=CASE id WHEN ?2 THEN CAST(?4 AS TEXT) ELSE CAST(?5 AS TEXT) END WHERE workspace=?1 AND project_id=?2 AND id IN (?2,?3)`,
					"bench",
					{u64(1), u64(2), fmt.aprintf("portal:%016x", n), fmt.aprintf("nrc:%d", n)},
				) ==
				sql.OK,
			)
			assert(db.commit(s) == sql.OK)
		case "attention_first":
			assert(exec(s, `UPDATE customer_project_tasks SET assignee='nrc:1' WHERE workspace=?1`, "bench", nil) == sql.OK)
		case "staff_remove":
			assert(exec(s, `UPDATE customer_project_tasks SET assignee='' WHERE workspace=?1 AND id!=?2`, "bench", {u64(n)}) == sql.OK)
		case "attention_sparse":
			assert(
				exec(
					s,
					`UPDATE customer_project_tasks SET assignee='nrc:1',due_date='2028-03-01' WHERE workspace=?1 AND project_id=?2 AND id=?3`,
					"bench",
					{u64(1), u64(n)},
				) ==
				sql.OK,
			)
		case "portal_empty_page":
			assert(exec(s, `DELETE FROM customer_project_members WHERE workspace=?1 AND project_id=?2`, "bench", {u64(n)}) == sql.OK)
		case "urgent_none":
			assert(exec(s, `UPDATE customer_project_tasks SET urgent=0 WHERE workspace=?1 AND urgent=1`, "bench", nil) == sql.OK)
		case "urgent_last":
			assert(exec(s, `UPDATE customer_project_tasks SET urgent=1 WHERE (workspace,project_id,id)=(?1,?2,?3)`, "bench", {u64(1), u64(n)}) == sql.OK)
		case "portal_assigned_last":
			assert(
				exec(
					s,
					`UPDATE customer_project_tasks SET assignee='portal:0000000000000001' WHERE (workspace,project_id,id)=(?1,?2,?3)`,
					"bench",
					{u64(1), u64(n)},
				) ==
				sql.OK,
			)
		}
		elapsed: i64; rounds := 0
		for elapsed < 550_000_000 {
			arena: virtual.Arena; assert(virtual.arena_init_growing(&arena) == nil); defer virtual.arena_destroy(&arena)
			context.allocator = virtual.arena_allocator(&arena)
			if label == "gc_reference_rows" {
				stmt: ^sql.Statement; rows, bytes: int
				start := clock.now_monotonic()
				assert(sql.prepare_v2(s.db, nrc.ATTACHMENT_GC_REFERENCE_QUERY, -1, &stmt, nil) == sql.OK)
				for {rc := sql.step(stmt); if rc == sql.DONE do break; assert(rc == sql.ROW); rows += 1; bytes += len(sql.column_bytes_view(stmt, 0))}
				sql.finalize(stmt)
				elapsed += i64(time.diff(start, clock.now_monotonic())); rounds += 1
				assert(rows == n && bytes == 36 * n); continue
			}
			q := pr.Customer_Project_Request {
				op         = label,
				project_id = "1",
				task_id    = "1",
			}
			portal := false
			switch label {
			case "assignees",
			     "choices_first",
			     "choices_staff_deep",
			     "choices_portal_deep",
			     "tasks",
			     "portal_sparse_list",
			     "portal_assigned_last",
			     "portal_empty_page",
			     "portal_links",
			     "comments_next",
			     "files",
			     "task_create",
			     "task_update",
			     "comment_add",
			     "attach":
				portal = true
			}
			if portal {q.account_id = "1"; q.account_revision = "1"; q.requester = "member@example.test"; q.service_key = nrc.PORTAL_TEST_KEY}
			switch label {
			case "staff_list", "portal_sparse_list", "portal_empty_page":
				q.op = "list"; q.cursor = "1"
			case "inspector_counts":
				q.op = "list"
			case "inspector_groups", "inspector_groups_deep":
				q.op = "groups"; if label == "inspector_groups_deep" do q.cursor = fmt.aprintf("%d", n - 52)
			case "inspector_group_tasks", "inspector_group_urgent":
				q.op = "tasks"; q.group_id = "1"; q.urgent_only = label == "inspector_group_urgent"
			case "inspector_group_create", "inspector_group_rename", "inspector_group_delete":
				q.op = label[len("inspector_"):]; q.group_id = "2"; q.title = fmt.aprintf("Phase %d", rounds)
				if q.op == "group_delete" {
					assert(
						exec(
							s,
							`UPDATE customer_project_groups SET title='Phase' WHERE workspace=?1 AND project_id=?2 AND id=?3`,
							"bench",
							{u64(1), u64(2)},
						) ==
						sql.OK,
					)
					assert(
						exec(
							s,
							`UPDATE customer_project_tasks SET group_id=?3 WHERE workspace=?1 AND project_id=?2 AND id=?4`,
							"bench",
							{u64(1), u64(2), u64(n)},
						) ==
						sql.OK,
					)
				}
			case "inspector_ticket", "inspector_reviews", "inspector_deep":
				q.op = "project_links"; q.kind = label == "inspector_ticket" ? "ticket" : "review"
				if label == "inspector_deep" do q.cursor = fmt.aprintf("%d", n - 22)
			case "inspector_link", "inspector_unlink":
				q.op = label == "inspector_link" ? "project_link" : "project_unlink"; q.kind = "ticket"; q.target_id = "2"
				assert(
					exec(
						s,
						`UPDATE customer_project_targets SET direct=?4 WHERE workspace=?1 AND project_id=?2 AND kind='ticket' AND target_id=?3`,
						"bench",
						{u64(1), u64(2), i64(label == "inspector_unlink")},
					) ==
					sql.OK,
				)
			case "attention_empty", "attention_sparse", "attention_first", "attention_deep":
				q.op = "attention"
				if label == "attention_deep" {q.cursor = fmt.aprintf("0/1/%d", n - 22)}
			case "calendar_empty", "calendar_sparse", "calendar_deep":
				q.op = "calendar"; q.start_day = "2028-03-01"; q.end_day = "2028-04-01"
				if label == "calendar_empty" {q.start_day = "2028-04-01"; q.end_day = "2028-05-01"}
				if label == "calendar_deep" {q.start_day = "2028-02-01"; q.end_day = "2028-03-01"; q.cursor = fmt.aprintf("2028-02-29/1/%d", n - 22)}
			case "urgent_tasks", "urgent_none", "urgent_last":
				q.op = "tasks"; q.urgent_only = true
			case "choices_first", "choices_staff_deep", "choices_portal_deep":
				q.op = "assignees"
				if label == "choices_staff_deep" do q.cursor = fmt.aprintf("nrc:%d", n - 51)
				if label == "choices_portal_deep" do q.cursor = fmt.aprintf("portal:%016x", n - 51)
			case "portal_assigned_last":
				q.op = "tasks"; q.assignee = "portal:0000000000000001"
			case "comments_next":
				q.op = "comments"; q.cursor = fmt.aprintf("%d", n / 2)
			case "portal_links", "staff_links":
				q.op = "links"
			case "create":
				q.company_id = "1"; q.title = "New project"
			case "grant", "revoke":
				q.project_id = "2"; q.account_id = "1"
				if label ==
				   "grant" {assert(exec(s, `DELETE FROM customer_project_members WHERE (workspace,project_id,account_id)=(?1,?2,?3)`, "bench", {u64(2), u64(1)}) == sql.OK)} else {assert(exec(s, `INSERT OR IGNORE INTO customer_project_members VALUES(?1,?2,?3)`, "bench", {u64(2), u64(1)}) == sql.OK)}
			case "task_create", "task_update":
				q.assignee = "portal:0000000000000001"
				q.title = "Changed"; q.if_revision = fmt.aprintf("%d", rounds + 1)
			case "staff_add", "staff_remove":
				q.assignee = "nrc:1"
				if label == "staff_remove" {assert(exec(s, `INSERT OR IGNORE INTO customer_project_staff VALUES(?1,?2,1)`, "bench", {u64(1)}) == sql.OK)}
			case "comment_add":
				q.description = "Another comment"
			case "attach":
				q.file_id = "att_ffffffffffffffffffffffffffffffff"; q.filename = "Notes.txt"; q.size = 18
				assert(
					exec(s, `DELETE FROM customer_project_files WHERE (workspace,project_id,task_id,file_id)=(?1,?2,?2,?3)`, "bench", {u64(1), q.file_id}) ==
					sql.OK,
				)
			case "link", "unlink":
				q.kind = "ticket"; q.target_id = "2"
				if label ==
				   "link" {assert(exec(s, `DELETE FROM customer_project_links WHERE (workspace,project_id,task_id,kind,target_id)=(?1,?2,?2,'ticket',?3)`, "bench", {u64(1), u64(2)}) == sql.OK)} else {assert(exec(s, `INSERT OR IGNORE INTO customer_project_links VALUES(?1,?2,?2,'ticket',?3)`, "bench", {u64(1), u64(2)}) == sql.OK)}
			}
			payload, err := json.marshal(q); assert(err == nil)
			wire := make([]byte, len(payload) + 4); copy(wire, payload)
			req := db.Request {
				workspace          = "bench",
				subject            = "staff",
				actor              = "Support",
				portal_account_bot = portal,
				operation          = .Command,
				opcode             = .C_CustomerProject,
				body               = wire,
			}
			out := db.Command_Output {
				limit = 131072,
			}; defer db.destroy_command_output(&out)
			start := clock.now_monotonic()
			assert(db.begin(s) == sql.OK); assert(nrc.sqlite_execute_command(s, &req, &out) == sql.OK); assert(db.commit(s) == sql.OK)
			elapsed += i64(time.diff(start, clock.now_monotonic()))
			assert(out.count == 1); r: pr.Customer_Project_Response
			assert(json.unmarshal(out.frames[0].payload[6:], &r) == nil)
			if !testing.expect(t, r.status == "ok", fmt.aprintf("%s: %s", label, r.status)) do return false
			switch label {
			case "staff_list":
				assert(len(r.projects) == 50 && r.projects[0].id == "2" && r.cursor == "51")
			case "inspector_counts":
				assert(len(r.projects) == 50 && r.projects[0].open_count == i64(n) && r.projects[1].open_count == 0)
			case "inspector_groups", "inspector_groups_deep":
				assert(
					len(r.groups) == 50 &&
					r.cursor == fmt.aprintf("%d", label == "inspector_groups" ? 50 : n - 2) &&
					r.groups[0].open_count == (label == "inspector_groups" ? i64(n) : 0),
				)
			case "inspector_group_tasks", "inspector_group_urgent":
				assert(len(r.tasks) == 20 && r.tasks[0].group_id == "1" && r.cursor == (q.urgent_only ? "620" : "20"))
			case "inspector_group_create":
				assert(r.id == fmt.aprintf("%d", n + rounds + 1))
			case "inspector_group_delete":
				v, rc := nrc.sqlite_slice_name_migration_scalar(
					s.db,
					`SELECT revision FROM customer_project_tasks WHERE workspace=CAST('bench' AS BLOB) AND project_id=x'0000000000000001' AND group_id=zeroblob(8) ORDER BY id DESC LIMIT 1`,
				)
				assert(rc == sql.OK && v == i64(rounds + 2))
			case "inspector_ticket":
				assert(len(r.links) == 1 && !r.links[0].direct && r.links[0].task_count == 1)
			case "inspector_reviews", "inspector_deep":
				assert(len(r.links) == 20 && r.links[0].direct && r.cursor == fmt.aprintf("%d", label == "inspector_reviews" ? 20 : n - 2))
			case "inspector_link", "inspector_unlink":
				v, rc := nrc.sqlite_slice_name_migration_scalar(
					s.db,
					`SELECT direct FROM customer_project_targets WHERE workspace=CAST('bench' AS BLOB) AND kind='ticket' AND task_count=1`,
				)
				assert(rc == sql.OK && v == i64(label == "inspector_link"))
			case "directory":
				assert(len(r.people) == 1 && r.people[0].key == "nrc:1")
			case "attention_empty", "calendar_empty":
				assert(len(r.work) == 0)
			case "attention_sparse", "calendar_sparse":
				assert(len(r.work) == 1 && r.work[0].mine && r.work[0].id == fmt.aprintf("%d", n))
			case "attention_first":
				assert(len(r.work) == 20 && r.work[0].last_comment == fmt.aprintf("%d", n) && r.cursor != "")
			case "attention_deep", "calendar_deep":
				assert(len(r.work) == 20 && r.work[0].id == fmt.aprintf("%d", n - 21) && r.cursor != "")
			case "assignees":
				assert(len(r.people) == 2 && r.people[0].key == "nrc:1")
			case "choices_first", "choices_staff_deep", "choices_portal_deep":
				assert(len(r.people) == 50 && r.cursor == r.people[49].key)
				assert(
					r.people[0].key ==
					(label == "choices_first" ? "nrc:1" : label == "choices_staff_deep" ? fmt.aprintf("nrc:%d", n - 50) : fmt.aprintf("portal:%016x", n - 50)),
				)
			case "portal_sparse_list":
				assert(len(r.projects) == 1 && r.projects[0].id == fmt.aprintf("%d", n))
			case "portal_empty_page":
				assert(len(r.projects) == 0 && r.cursor == "")
			case "urgent_none":
				assert(len(r.tasks) == 0 && r.cursor == "")
			case "urgent_last", "portal_assigned_last":
				assert(len(r.tasks) == 1 && r.tasks[0].id == fmt.aprintf("%d", n) && r.cursor == "")
			case "tasks", "urgent_tasks":
				assert(len(r.tasks) == 20 && r.tasks[0].id == (q.urgent_only ? "31" : "1") && r.cursor == (q.urgent_only ? "620" : "20"))
				if portal {assert(len(r.groups) == 1 && r.groups[0].title == "Phase" && r.groups[0].id == "1")}
				if portal {assert(len(r.people) == 2 && r.people[0].name == "Portal" && r.people[1].name == "Staff" && r.tasks[2].assignee == "")}
			case "task_get":
				assert(len(r.tasks) == 1 && r.tasks[0].description == "Sample task")
			case "comments_next":
				assert(len(r.comments) == 20 && r.comments[0].id == fmt.aprintf("%d", n / 2 + 1) && r.cursor == fmt.aprintf("%d", n / 2 + 20))
			case "files":
				assert(len(r.files) == 1 && r.files[0].size == 73)
			case "staff_links", "portal_links":
				assert(len(r.links) == 2 && r.links[0].kind == "review" && r.links[0].id == "3" && r.links[1].kind == "ticket" && r.links[1].id == "2")
			case "create", "task_create", "comment_add":
				assert(r.id == fmt.aprintf("%d", n + 1 + rounds))
			case "task_update":
				assert(r.id == "1")
			case "grant", "revoke", "attach", "link", "unlink":
				query: cstring = `SELECT count(*) FROM customer_project_members WHERE workspace=CAST('bench' AS BLOB) AND project_id=x'0000000000000002'`
				if label == "attach" do query = `SELECT count(*) FROM customer_project_files WHERE workspace=CAST('bench' AS BLOB) AND file_id=CAST('att_ffffffffffffffffffffffffffffffff' AS BLOB) AND size=18`
				if label == "link" || label == "unlink" do query = `SELECT count(*) FROM customer_project_links WHERE workspace=CAST('bench' AS BLOB) AND kind='ticket'`
				count, rc := nrc.sqlite_slice_name_migration_scalar(s.db, query); assert(rc == sql.OK && count == i64(label != "revoke" && label != "unlink"))
			}
			rounds += 1
		}
		fmt.printf("SQLITE_CUSTOMER_PROJECTS,%s,%d,%d,%d\n", label, n, rounds, elapsed)
	}
	return true
}
