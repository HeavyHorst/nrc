package sqlite_bench

import nrc "../.."

import "../../clock"
import pr "../../protocol"
import sql "../../sqlite"
import db "../../workspace_db"
import "core:c"
import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

SQLITE_TASKS_BENCH_PAGE :: 32
SQLITE_TASKS_BENCH_CORRELATION :: 73
SQLITE_TASKS_BENCH_SAMPLE_NS :: 500_000_000
SQLITE_TASKS_BENCH_WORKSPACE :: "bench"

// No executor queues or network. Reads use the same read-only store settings
// as executor readers, writes commit singly on a WAL/FULL writer. Report
// SQLITE_TASKS,<case>,<workspace rows>,<rounds>,<elapsed ns>.
@(test)
benchmark_sqlite_tasks :: proc(t: ^testing.T) {
	sqlite_tasks_bench_sizes(t, "BENCH_SQLITE_TASKS", sqlite_tasks_bench_reads)
}

@(test)
benchmark_sqlite_task_writes :: proc(t: ^testing.T) {
	sqlite_tasks_bench_sizes(t, "BENCH_SQLITE_TASK_WRITES", sqlite_tasks_bench_writes)
}

sqlite_tasks_bench_sizes :: proc(t: ^testing.T, flag: string, run: proc(_: ^testing.T, _: ^db.Store, _: cstring, _: int)) {
	enabled := os.get_env(flag, context.allocator); defer delete(enabled)
	if enabled != "1" do return
	base := os.get_env("BENCH_SQLITE_DIR", context.allocator); defer delete(base)
	for n in ([3]int{1000, 10000, 100000}) {
		if COMPARE && n > COMPARE_MAX do break
		dir, err := os.make_directory_temp(base, "nrc-sqlite-tasks-bench-*", context.allocator)
		if !testing.expect(t, err == nil) do return
		defer {os.remove_all(dir); delete(dir)}
		name := fmt.aprintf("%s/shard.sqlite3", dir); defer delete(name)
		path := strings.clone_to_cstring(name); defer delete(path)
		store, rc := db.open(path, create = true)
		if !testing.expect_value(t, rc, sql.OK) do return
		defer db.close(&store)
		if !testing.expect_value(t, db.begin(&store), sql.OK) do return
		for id in 1 ..< n + 1 {
			buf: [128]byte
			task := sqlite_tasks_bench_task(n, id, buf[:])
			if !testing.expect_value(t, db.put_task(&store, SQLITE_TASKS_BENCH_WORKSPACE, &task), sql.OK) do return
		}
		if !testing.expect_value(t, db.commit(&store), sql.OK) do return
		run(t, &store, path, n)
	}
}

sqlite_tasks_bench_task :: proc(n, id: int, buf: []byte) -> pr.Task {
	i := id - 1
	status := pr.TaskStatus(i % 4)
	created := i64(id) * 10
	title := fmt.bprintf(buf[:32], "Task %06d", id)
	project := fmt.bprintf(buf[32:64], "project-%02d", (i / 4) % 8)
	assignee := fmt.bprintf(buf[64:96], "member-%04d", i % (n / 100))
	blocked_by: u64
	if id >= 3 && id <= 130 do blocked_by = 1
	if id >= 131 && id < 131 + n / 10 do blocked_by = 2
	if id > n - 8 do blocked_by = 3
	return {
		id = u64(id),
		title = transmute([]byte)title,
		project = transmute([]byte)project,
		assignee = transmute([]byte)assignee,
		status = status,
		order_index = u16(i / 4),
		priority = u8((i / 3) % 4),
		color = pr.TaskColor(i % 6),
		created_at = created,
		updated_at = created + 1,
		completed_at = status == .Done ? created + 2 : 0,
		due_at = i % 5 == 0 ? 0 : i64(n + 1 - id) * 10,
		blocked_by = blocked_by,
	}
}

sqlite_tasks_bench_command :: proc(opcode: pr.Opcode, buf: []byte, size: int) -> db.Request {
	assert(size > 2 && pr.get_opcode(buf[:size]) == opcode)
	return {
		operation = .Command,
		opcode = opcode,
		workspace = SQLITE_TASKS_BENCH_WORKSPACE,
		body = buf[2:size],
		actor = "benchmark",
		subject = "benchmark-user",
		timestamp = 10_000_000,
	}
}

sqlite_tasks_bench_execute :: proc(store: ^db.Store, request: ^db.Request, output: ^db.Command_Output) -> c.int {
	if rc := db.begin(store); rc != sql.OK do return rc
	rc := nrc.sqlite_execute_command(store, request, output)
	if rc == sql.OK do rc = db.commit(store)
	if rc != sql.OK && sql.get_autocommit(store.db) == 0 do db.rollback(store)
	return rc
}

sqlite_tasks_bench_read_once :: proc(store: ^db.Store, request: ^db.Request) -> u64 {
	if request.operation == .Get_Task {
		if db.begin(store) != sql.OK do return 0
		task, found, rc := db.get_task(store, request.workspace, 0, request.task_id, max_bytes = pr.MAX_PROTOCOL_PAYLOAD_SIZE)
		defer db.destroy_task(&task)
		if rc != sql.OK {db.rollback(store); return 0}
		if db.commit(store) != sql.OK do return 0
		return found ? task.id + 1 : 1
	}
	if request.opcode != .C_ListTaskAssignees do return sqlite_graph_bench_once(store, request)
	output := db.Command_Output {
		limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE,
	}
	defer db.destroy_command_output(&output)
	if sqlite_tasks_bench_execute(store, request, &output) != sql.OK do return 0
	checksum: u64
	for frame in output.frames[:output.count] {
		for b in frame.payload do checksum = checksum * 31 + u64(b)
	}
	return checksum
}

sqlite_tasks_bench_read_sample :: proc(t: ^testing.T, store: ^db.Store, request: ^db.Request, n: int, label: string, cold_work_order := false) {
	if COMPARE && label != "query_CreatedAt_desc_first" && label != "tasks_by_ids_8_full" do return
	expected := sqlite_tasks_bench_read_once(store, request)
	if !testing.expect(t, expected != 0, label) do return
	checksum: u64
	rounds := 0
	elapsed: i64
	if cold_work_order {
		// Invalidate only the selection, not the database page cache. The handler
		// still pays to drop/rebuild its queue and rank the requested page.
		for elapsed < SQLITE_TASKS_BENCH_SAMPLE_NS {
			if !testing.expect_value(t, sql.exec(store.db, "DELETE FROM temp.nrc_work_cache", nil, nil, nil), sql.OK) do return
			start := clock.now_monotonic()
			checksum += sqlite_tasks_bench_read_once(store, request)
			elapsed += i64(time.diff(start, clock.now_monotonic()))
			rounds += 1
		}
	} else {
		pilot_rounds := 1
		pilot: i64
		for {
			start := clock.now_monotonic()
			for _ in 0 ..< pilot_rounds do _ = sqlite_tasks_bench_read_once(store, request)
			pilot = max(i64(time.diff(start, clock.now_monotonic())), 1)
			if pilot >= 30_000_000 do break
			pilot_rounds *= 2
		}
		rounds = max(1, int(SQLITE_TASKS_BENCH_SAMPLE_NS * i64(pilot_rounds) / pilot))
		start := clock.now_monotonic()
		for _ in 0 ..< rounds do checksum += sqlite_tasks_bench_read_once(store, request)
		elapsed = i64(time.diff(start, clock.now_monotonic()))
	}
	if testing.expect_value(t, checksum, expected * u64(rounds)) do fmt.printf("SQLITE_TASKS,%s,%d,%d,%d\n", label, n, rounds, elapsed)
}

// There is no Odin TaskQueryPage response parser. Reuse the production task
// decoder and read the query-specific trailer, including its actual cursor.
sqlite_tasks_bench_query_page :: proc(t: ^testing.T, store: ^db.Store, req: ^pr.TaskQueryRequest, n, total: int, label: string, misses := false) -> bool {
	buf: [1024]byte
	size := pr.serializeTaskQueryRequest(req^, buf[:])
	request := sqlite_tasks_bench_command(.C_QueryTasks, buf[:], size)
	output := db.Command_Output {
		limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE + size_of(db.Command_Frame),
	}
	defer db.destroy_command_output(&output)
	if !testing.expect_value(t, sqlite_tasks_bench_execute(store, &request, &output), sql.OK) || !testing.expect_value(t, output.count, 1) {return false}
	payload := output.frames[0].payload
	if !testing.expect(t, len(payload) > 13 && pr.get_opcode(payload) == .S_TaskQueryPage && payload[10] == 1, label) do return false
	count, _ := endian.get_u16(payload[11:], .Big)
	if !testing.expect_value(t, int(count), min(int(req.limit), total)) do return false
	offset := 13
	last: u64
	for i in 0 ..< int(count) {
		task, next, _, err := pr.parse_task_from_payload(payload, offset, nil)
		if !testing.expect(t, err == nil && task.id > 0 && task.id <= u64(n) && len(task.title) != 0, label) do return false
		if req.sort == .CreatedAt && req.descending && !req.has_cursor && total == n {
			if !testing.expect_value(t, task.id, u64(n - i)) do return false
			if !testing.expect_value(t, task.created_at, i64(n - i) * 10) do return false
		}
		if req.blocked == 1 && !testing.expect(t, task.blocked_by != 0, label) do return false
		if req.overdue_before != 0 && !testing.expect(t, task.due_at > 0 && task.due_at < req.overdue_before && task.status != .Done, label) do return false
		if req.color != 255 && !testing.expect(t, u8(task.color) == req.color, label) do return false
		if i == 0 && req.has_cursor && !testing.expect(t, task.id != req.cursor_task_id, label) do return false
		last = task.id; offset = next
	}
	if !testing.expect(t, len(payload) >= offset + 29, label) do return false
	trailer := payload[offset:]
	if !testing.expect(t, trailer[0] == 1, label) do return false
	number, _ := endian.get_i64(trailer[1:], .Big)
	id, _ := endian.get_u64(trailer[9:], .Big)
	text_size, _ := endian.get_u16(trailer[17:], .Big)
	end := 19 + int(text_size)
	if !testing.expect(t, len(trailer) == end + 10 && id == last, label) do return false
	row_count, _ := endian.get_u32(trailer[end:], .Big)
	error_size, _ := endian.get_u16(trailer[end + 4:], .Big)
	correlation, _ := endian.get_u32(trailer[end + 6:], .Big)
	if !testing.expect(t, int(row_count) == total && error_size == 0 && correlation == SQLITE_TASKS_BENCH_CORRELATION, label) do return false
	if misses {
		sqlite_tasks_bench_read_sample(t, store, &request, n, "query_WorkOrder_cache_miss", true)
	}
	sqlite_tasks_bench_read_sample(t, store, &request, n, label)
	delete(req.cursor_text)
	req.has_cursor = true; req.cursor_number = number; req.cursor_task_id = id
	req.cursor_text = transmute([]byte)strings.clone(string(trailer[19:end]))
	return true
}

sqlite_tasks_bench_queries :: proc(t: ^testing.T, store: ^db.Store, n: int) {
	for raw in int(min(pr.TaskQuerySort)) ..= int(max(pr.TaskQuerySort)) {
		sort := pr.TaskQuerySort(raw)
		for descending in ([2]bool{false, true}) {
			if COMPARE && (sort != .CreatedAt || !descending) do continue
			if sort == .WorkOrder && descending do continue
			req := pr.TaskQueryRequest {
				sort           = sort,
				descending     = descending,
				status_mask    = 15,
				limit          = SQLITE_TASKS_BENCH_PAGE,
				color          = 255,
				correlation_id = SQLITE_TASKS_BENCH_CORRELATION,
			}
			defer delete(req.cursor_text)
			for continuation in ([2]bool{false, true}) {
				label := fmt.aprintf("query_%v_%s_%s", sort, descending ? "desc" : "asc", continuation ? "next" : "first"); defer delete(label)
				if !sqlite_tasks_bench_query_page(t, store, &req, n, n, label, sort == .WorkOrder && !continuation) do return
				if COMPARE do return
			}
		}
	}
	// A single column, and a separate exact text-facet pair. The fixture keeps
	// eight project values while varying assignee cardinality independently.
	for filter in ([?]string{"status", "project_assignee", "blocked", "color", "overdue"}) {
		req := pr.TaskQueryRequest {
			sort           = .CreatedAt,
			status_mask    = 15,
			limit          = 2,
			color          = 255,
			correlation_id = SQLITE_TASKS_BENCH_CORRELATION,
		}
		defer delete(req.cursor_text)
		total := 0
		switch filter {
		case "status":
			req.status_mask = 1 << u8(pr.TaskStatus.Todo); req.limit = SQLITE_TASKS_BENCH_PAGE; total = n / 4
		case "project_assignee":
			req.has_project = true; req.project = transmute([]byte)string("project-00")
			req.has_assignee = true; req.assignee = transmute([]byte)string("member-0000")
			for i in 0 ..< n do if (i / 4) % 8 == 0 && i % (n / 100) == 0 do total += 1
		case "blocked":
			req.blocked = 1; total = 128 + n / 10 + 8
		case "color":
			req.color = 2; total = (n + 3) / 6
		case "overdue":
			req.overdue_before = 10 * i64(n / 2)
			for id in n / 2 + 2 ..= n do if (id - 1) % 5 != 0 && (id - 1) % 4 != int(pr.TaskStatus.Done) do total += 1
		}
		label := fmt.aprintf("query_%s", filter); defer delete(label)
		if !sqlite_tasks_bench_query_page(t, store, &req, n, total, label) do return
	}
}

sqlite_tasks_bench_reads :: proc(t: ^testing.T, _: ^db.Store, path: cstring, n: int) {
	store, rc := db.open(path, read_only = true)
	if !testing.expect_value(t, rc, sql.OK) do return
	defer db.close(&store)
	for hit in ([2]bool{true, false}) {
		id := u64(hit ? n / 2 : n + 1)
		request := db.Request {
			operation = .Get_Task,
			workspace = SQLITE_TASKS_BENCH_WORKSPACE,
			task_id   = id,
		}
		if !testing.expect_value(t, sqlite_tasks_bench_read_once(&store, &request), hit ? id + 1 : 1) do return
		sqlite_tasks_bench_read_sample(t, &store, &request, n, hit ? "get_task_hit" : "get_task_miss")
	}
	sqlite_tasks_bench_queries(t, &store, n)
	buf: [1024]byte
	correlation := u32(SQLITE_TASKS_BENCH_CORRELATION)
	if n == 1000 {
		// The larger workspaces cannot fit a successful full export in one frame.
		size := pr.serializeGetTasksRequest({correlation_id = correlation}, buf[:])
		request := sqlite_tasks_bench_command(.C_GetTasks, buf[:], size)
		output := db.Command_Output {
			limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE + size_of(db.Command_Frame),
		}
		defer db.destroy_command_output(&output)
		if !testing.expect_value(t, sqlite_tasks_bench_execute(&store, &request, &output), sql.OK) || !testing.expect_value(t, output.count, 1) {return}
		tasks: [1000]pr.Task
		page, err := pr.parseTaskListResponse(output.frames[0].payload, tasks[:], nil)
		if !testing.expect(t, err == nil && page.success && len(page.tasks) == n && page.correlation_id == correlation) do return
		sqlite_tasks_bench_read_sample(t, &store, &request, n, "get_tasks_export")
	}
	page_req := pr.ListTasksPagedRequest {
		status_mask    = 15,
		limit          = SQLITE_TASKS_BENCH_PAGE,
		correlation_id = correlation,
	}
	for continuation in ([2]bool{false, true}) {
		size := pr.serializeListTasksPagedRequest(page_req, buf[:])
		request := sqlite_tasks_bench_command(.C_ListTasksPaged, buf[:], size)
		first := u64(n - (continuation ? SQLITE_TASKS_BENCH_PAGE : 0))
		page, ok := sqlite_tasks_bench_list_page(t, &store, &request, SQLITE_TASKS_BENCH_PAGE, n, first, first - SQLITE_TASKS_BENCH_PAGE + 1, true)
		if !ok do return
		sqlite_tasks_bench_read_sample(t, &store, &request, n, continuation ? "list_tasks_next" : "list_tasks_first")
		page_req.has_cursor = true; page_req.cursor_sort_at = page.next_cursor_sort_at; page_req.cursor_task_id = page.next_cursor_task_id
	}
	for count in ([2]int{8, pr.MAX_ID_BATCH_SIZE}) {
		ids: [pr.MAX_ID_BATCH_SIZE]u64
		for &id, i in ids[:count] do id = u64(1 + i * (n - 1) / (count - 1))
		for full in ([2]bool{false, true}) {
			size := pr.serializeGetRecordsByIDsRequest({ids = ids[:count], full_content = full, correlation_id = correlation}, buf[:])
			request := sqlite_tasks_bench_command(.C_GetTasksByIDs, buf[:], size)
			if _, ok := sqlite_tasks_bench_list_page(t, &store, &request, count, count, ids[0], ids[count - 1], false); !ok do return
			label := fmt.aprintf("tasks_by_ids_%d_%s", count, full ? "full" : "preview"); defer delete(label)
			sqlite_tasks_bench_read_sample(t, &store, &request, n, label)
		}
	}
	if COMPARE do return
	for blocker in 1 ..= 2 {
		first := blocker == 1 ? 3 : 131
		for continuation in ([2]bool{false, true}) {
			if !sqlite_tasks_bench_dependents(t, &store, n, blocker, first, continuation) do return
		}
	}
	for assignees in ([2]bool{false, true}) {
		opcode := assignees ? pr.Opcode.C_ListTaskAssignees : pr.Opcode.C_ListTaskProjects
		size := pr.serializeListTaskProjectsRequest(0, correlation, buf[:], opcode)
		request := sqlite_tasks_bench_command(opcode, buf[:], size)
		if !sqlite_tasks_bench_facets(t, &store, &request, n, assignees) do return
		sqlite_tasks_bench_read_sample(t, &store, &request, n, assignees ? "task_assignees" : "task_projects")
	}
}

// Return cursor fields only: task byte slices refer to the destroyed output.
sqlite_tasks_bench_list_page :: proc(
	t: ^testing.T,
	store: ^db.Store,
	request: ^db.Request,
	count, total: int,
	first, last: u64,
	has_more: bool,
) -> (
	pr.TaskListPage,
	bool,
) {
	output := db.Command_Output {
		limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE + size_of(db.Command_Frame),
	}
	defer db.destroy_command_output(&output)
	if !testing.expect_value(t, sqlite_tasks_bench_execute(store, request, &output), sql.OK) || !testing.expect_value(t, output.count, 1) {return {}, false}
	tasks: [pr.MAX_ID_BATCH_SIZE]pr.Task
	page, err := pr.parseTaskListPage(output.frames[0].payload, tasks[:], nil)
	if !testing.expect(
		t,
		err == nil &&
		page.success &&
		page.correlation_id == SQLITE_TASKS_BENCH_CORRELATION &&
		int(page.total_count) == total &&
		len(page.tasks) == count &&
		page.has_more == has_more,
	) {return {}, false}
	if !testing.expect(t, page.tasks[0].id == first && page.tasks[count - 1].id == last) do return {}, false
	return {next_cursor_task_id = page.next_cursor_task_id, next_cursor_sort_at = page.next_cursor_sort_at}, true
}

sqlite_tasks_bench_dependents :: proc(t: ^testing.T, store: ^db.Store, n, blocker, initial: int, continuation: bool) -> bool {
	request_buf: [64]byte
	correlation := u32(SQLITE_TASKS_BENCH_CORRELATION)
	count := SQLITE_TASKS_BENCH_PAGE
	first := initial + (continuation ? count : 0)
	size := pr.serializeListTaskDependentsRequest(
		{task_id = u64(blocker), limit = u16(count), after_task_id = continuation ? u64(first - 1) : 0, correlation_id = correlation},
		request_buf[:],
	)
	request := sqlite_tasks_bench_command(.C_ListTaskDependents, request_buf[:], size)
	output := db.Command_Output {
		limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE + size_of(db.Command_Frame),
	}
	defer db.destroy_command_output(&output)
	if !testing.expect_value(t, sqlite_tasks_bench_execute(store, &request, &output), sql.OK) || !testing.expect_value(t, output.count, 1) {return false}
	data: [SQLITE_TASKS_BENCH_PAGE][128]byte
	tasks: [SQLITE_TASKS_BENCH_PAGE]pr.Task
	for &task, i in tasks do task = sqlite_tasks_bench_task(n, first + i, data[i][:])
	expected: [8192]byte
	expected_size := pr.serializeTaskDependentsPage(
		{task_id = u64(blocker), success = true, tasks = tasks[:], has_more = true, next_task_id = u64(first + count - 1), correlation_id = correlation},
		expected[:],
	)
	if !testing.expect(t, expected_size > 0 && string(output.frames[0].payload) == string(expected[:expected_size])) do return false
	label := fmt.aprintf("task_dependents_%s_%s", blocker == 1 ? "fixed128" : "growing", continuation ? "next" : "first"); defer delete(label)
	sqlite_tasks_bench_read_sample(t, store, &request, n, label)
	return true
}

sqlite_tasks_bench_facets :: proc(t: ^testing.T, store: ^db.Store, request: ^db.Request, n: int, assignees: bool) -> bool {
	output := db.Command_Output {
		limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE,
	}
	defer db.destroy_command_output(&output)
	count := assignees ? n / 100 : 8
	opcode := assignees ? pr.Opcode.S_TaskAssignees : pr.Opcode.S_TaskProjects
	if !testing.expect_value(t, sqlite_tasks_bench_execute(store, request, &output), sql.OK) ||
	   !testing.expect_value(t, output.count, (count + 127) / 128) {return false}
	for frame, chunk in output.frames[:output.count] {
		first := chunk * 128
		names: [128]string
		data: [128][16]byte
		for &name, i in names[:min(128, count - first)] do name = fmt.bprintf(data[i][:], assignees ? "member-%04d" : "project-%02d", first + i)
		expected: [4096]byte
		size := pr.serializeTaskProjects(
			{projects = names[:min(128, count - first)], has_more = chunk + 1 < output.count, correlation_id = SQLITE_TASKS_BENCH_CORRELATION},
			expected[:],
			opcode,
		)
		if !testing.expect(t, size > 0 && string(frame.payload) == string(expected[:size])) do return false
	}
	return true
}

SQLite_Tasks_Bench_Write :: enum {
	put_insert,
	put_replace,
	remove_task,
	create_task,
	create_task_blocked,
	update_title,
	update_attachment,
	move_explicit,
	move_append,
	complete_unblock8,
	complete_unblock128,
	delete_task,
	delete_task_edge,
	create_task_keyed,
	create_task_replay,
	delete_task_replay,
}

sqlite_tasks_bench_writes :: proc(t: ^testing.T, store: ^db.Store, _: cstring, n: int) {
	workspace := SQLITE_TASKS_BENCH_WORKSPACE
	correlation := u32(SQLITE_TASKS_BENCH_CORRELATION)
	for raw in int(min(SQLite_Tasks_Bench_Write)) ..= int(max(SQLite_Tasks_Bench_Write)) {
		kind := SQLite_Tasks_Bench_Write(raw)
		if COMPARE && kind != .put_replace do continue
		id := kind == .put_insert ? n + 1 : kind == .complete_unblock8 ? 3 : kind == .complete_unblock128 ? 1 : n - 9
		child_first := kind == .complete_unblock8 ? n - 7 : 3
		children := kind == .complete_unblock8 ? 8 : kind == .complete_unblock128 ? 128 : 0
		edge_id := u64(n + 100)
		buf: [1024]byte
		seed_buf: [128]byte
		seed := sqlite_tasks_bench_task(n, id, seed_buf[:])
		task := seed
		changed_title := "Benchmark mutation"
		task.title = transmute([]byte)changed_title
		attachments := [1]pr.Attachment {
			{file_id = transmute([]byte)string("01ARZ3NDEKTSV4RRFFQ69G5FAV"), filename = transmute([]byte)string("bench.txt"), size = 32},
		}
		request: db.Request
		status := pr.TaskStatus.Todo
		order: u16 = 9
		original: pr.Task
		keyed := kind == .create_task_keyed || kind == .create_task_replay
		switch kind {
		case .put_insert, .put_replace, .remove_task:
		case .create_task, .create_task_blocked, .create_task_keyed, .create_task_replay:
			task.id = 0; task.status = .Todo
			task.blocked_by = kind == .create_task_blocked ? 1 : 0
			if kind == .create_task_keyed {
				// Populate the receipt index at the same scale as the task table.
				seed_sql :: `INSERT INTO operation_receipts(workspace,principal,operation_id,fingerprint,opcode,result)
					SELECT workspace,CAST('u:fixture' AS BLOB),CAST(zeroblob(8)||id AS BLOB),zeroblob(32),21,id FROM tasks`
				if !testing.expect_value(t, sql.exec(store.db, seed_sql, nil, nil, nil), sql.OK) do return
			}
			if kind == .create_task_replay {
				original = task
				first_replayed := true
				if !testing.expect_value(t, sqlite_tasks_bench_primitive(store, .create_task_keyed, &original, &first_replayed), sql.OK) do return
				if !testing.expect(t, !first_replayed && original.id > u64(n) && original.order_index == u16(n / 4)) do return
				task.created_at += 100; task.updated_at = task.created_at
			}
		case .update_title, .update_attachment, .complete_unblock8, .complete_unblock128:
			update := pr.UpdateTaskRequest {
				task_id              = u64(id),
				status               = pr.TaskStatus(255),
				priority             = 255,
				color                = pr.TaskColor(255),
				preserve_attachments = true,
				correlation_id       = correlation,
			}
			if kind == .update_title do update.title = task.title
			if kind == .update_attachment {update.preserve_attachments = false; update.attachments = attachments[:]}
			if children > 0 do update.status = .Done
			size := pr.serializeUpdateTaskRequest(update, buf[:])
			request = sqlite_tasks_bench_command(.C_UpdateTask, buf[:], size)
		case .move_explicit, .move_append:
			move := pr.MoveTaskRequest {
				task_id        = u64(id),
				status         = status,
				order_index    = order,
				correlation_id = correlation,
			}
			if kind == .move_append {move.flags = {.Append}; order = u16(n / 4)}
			size := pr.serializeMoveTaskRequest(move, buf[:])
			request = sqlite_tasks_bench_command(.C_MoveTask, buf[:], size)
		case .delete_task, .delete_task_edge, .delete_task_replay:
			size := pr.serializeDeleteTaskRequest(0, u64(id), buf[:], correlation)
			request = sqlite_tasks_bench_command(.C_DeleteTask, buf[:], size)
			when !COMPARE {
				if kind == .delete_task_replay {
					request.operation_id = {
						0 = 2,
					}
					first := db.Command_Output {
						limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE,
					}
					defer db.destroy_command_output(&first)
					if !testing.expect_value(t, sqlite_tasks_bench_execute(store, &request, &first), sql.OK) do return
					// The delete_task_edge fixture restored its link. Only the first delete emits that cascade.
					if !sqlite_tasks_bench_validate_write(t, &first, .delete_task_edge, u64(id), edge_id, children, child_first, order, changed_title, &attachments[0]) do return
					request.timestamp += 100
				}
			}
		}
		if kind == .delete_task_edge && !testing.expect_value(t, sqlite_tasks_bench_reset(store, n, &seed, false, 0, 0, edge_id), sql.OK) do return
		if COMPARE {
			if !testing.expect_value(t, sqlite_tasks_bench_primitive(store, kind, &task), sql.OK) do return
			if !testing.expect_value(t, sqlite_tasks_bench_primitive(store, kind, &seed), sql.OK) do return
		}
		elapsed: i64
		rounds := 0
		for elapsed < SQLITE_TASKS_BENCH_SAMPLE_NS {
			output := db.Command_Output {
				limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE,
			}
			defer db.destroy_command_output(&output)
			current := task // Create_Task fills a new ID and position.
			replayed := kind != .create_task_replay
			start := clock.now_monotonic()
			rc := sql.OK
			if request.workspace != "" {
				rc = sqlite_tasks_bench_execute(store, &request, &output)
			} else {
				rc = sqlite_tasks_bench_primitive(store, kind, &current, &replayed)
			}
			elapsed += i64(time.diff(start, clock.now_monotonic()))
			if !testing.expect_value(t, rc, sql.OK) do return
			if keyed && !testing.expect_value(t, replayed, kind == .create_task_replay) do return
			if kind == .create_task_replay {
				if !testing.expect(t, current.id == original.id && current.order_index == original.order_index && current.created_at == original.created_at) do return
				rounds += 1
				continue
			}
			if !sqlite_tasks_bench_validate_write(t, &output, kind, u64(id), edge_id, children, child_first, order, changed_title, &attachments[0]) do return
			if kind == .delete_task_replay {
				rounds += 1
				continue
			}
			created := kind == .create_task || kind == .create_task_blocked || kind == .create_task_keyed
			insert := kind == .put_insert || created
			// Check the committed row separately from an ACK before restoring the
			// fixture. Restores, result validation and destruction are untimed.
			row, found, read_rc := db.get_task(store, workspace, 0, insert ? current.id : u64(id))
			defer db.destroy_task(&row)
			removed := kind == .remove_task || kind == .delete_task || kind == .delete_task_edge
			if !testing.expect(t, read_rc == sql.OK && found == !removed) do return
			if (insert || kind == .put_replace || kind == .update_title) && !testing.expect_value(t, string(row.title), changed_title) do return
			if created && !testing.expect(t, row.id > u64(n) && row.blocked_by == task.blocked_by && row.order_index == u16(n / 4)) do return
			if keyed && !testing.expect(t, row.order_index == current.order_index && row.created_at == task.created_at && current.created_at == task.created_at) do return
			if !testing.expect_value(t, sqlite_tasks_bench_reset(store, n, &seed, insert, current.id, children, kind == .delete_task_edge ? edge_id : 0, keyed), sql.OK) do return
			rounds += 1
		}
		fmt.printf("SQLITE_TASKS,%v,%d,%d,%d\n", kind, n, rounds, elapsed)
	}
}

sqlite_tasks_bench_primitive :: proc(store: ^db.Store, kind: SQLite_Tasks_Bench_Write, task: ^pr.Task, replayed: ^bool = nil) -> c.int {
	rc := db.begin(store)
	if rc != sql.OK do return rc
	defer if sql.get_autocommit(store.db) == 0 do db.rollback(store)
	#partial switch kind {
	case .put_insert, .put_replace:
		rc = db.put_task(store, SQLITE_TASKS_BENCH_WORKSPACE, task)
	case .create_task, .create_task_blocked:
		rc, _ = db.create_task(store, SQLITE_TASKS_BENCH_WORKSPACE, task, "benchmark-user")
	case .create_task_keyed, .create_task_replay:
		when !COMPARE {
			err: db.Create_Task_Error
			rc, err = db.create_task(store, SQLITE_TASKS_BENCH_WORKSPACE, task, "benchmark-user", [16]byte{0 = 1}, replayed)
			if rc == sql.OK && err != .None do return sql.MISUSE
		}
	case .remove_task:
		rc = db.remove_task(store, SQLITE_TASKS_BENCH_WORKSPACE, 0, task.id)
	case:
		return sql.MISUSE
	}
	return rc == sql.OK ? db.commit(store) : rc
}

sqlite_tasks_bench_reset :: proc(
	store: ^db.Store,
	n: int,
	seed: ^pr.Task,
	insert: bool,
	inserted_id: u64,
	children: int,
	edge_id: u64,
	keyed := false,
) -> c.int {
	workspace := SQLITE_TASKS_BENCH_WORKSPACE
	if rc := db.begin(store); rc != sql.OK do return rc
	defer if sql.get_autocommit(store.db) == 0 do db.rollback(store)
	if insert {
		if rc := db.remove_task(store, workspace, 0, inserted_id); rc != sql.OK do return rc
		if keyed {
			reset_sql :: `DELETE FROM operation_receipts WHERE workspace=CAST('bench' AS BLOB) AND principal=CAST('u:benchmark-user' AS BLOB)`
			if rc := sql.exec(store.db, reset_sql, nil, nil, nil); rc != sql.OK do return rc
		}
	} else {
		if rc := db.put_task(store, workspace, seed); rc != sql.OK do return rc
	}
	if children > 0 {
		first := children == 8 ? n - 7 : 3
		for id in first ..< first + children {
			buf: [128]byte
			task := sqlite_tasks_bench_task(n, id, buf[:])
			if rc := db.put_task(store, workspace, &task); rc != sql.OK do return rc
		}
	}
	if edge_id != 0 {
		key := pr.Asset {
			asset_id = edge_id,
		}
		rc := nrc.sqlite_projection_write(
			store,
			"INSERT INTO edges VALUES(?1,?2,?3,?4,?5,?6,?7,0,x'')",
			workspace,
			&key,
			{i64(pr.TargetType.Task), seed.id - 1, i64(pr.TargetType.Task), seed.id, i64(pr.RelationType.References)},
		)
		if rc != sql.OK do return rc
	}
	return db.commit(store)
}

sqlite_tasks_bench_validate_write :: proc(
	t: ^testing.T,
	output: ^db.Command_Output,
	kind: SQLite_Tasks_Bench_Write,
	id, edge_id: u64,
	children, first: int,
	order: u16,
	title: string,
	attachment: ^pr.Attachment,
) -> bool {
	correlation := u32(SQLITE_TASKS_BENCH_CORRELATION)
	#partial switch kind {
	case .put_insert, .put_replace, .remove_task, .create_task, .create_task_blocked, .create_task_keyed:
		return true
	case .delete_task_replay:
		when !COMPARE {
			expected: [16]byte
			size := pr.serializeOperationReplay(.C_DeleteTask, id, correlation, expected[:])
			return testing.expect(
				t,
				size == len(expected) &&
				output.count == 1 &&
				output.frames[0].audience == .Requester &&
				string(output.frames[0].payload) == string(expected[:]),
			)
		}
	case .delete_task, .delete_task_edge:
		edges := kind == .delete_task_edge ? 1 : 0
		if !testing.expect_value(t, output.count, edges + 2) do return false
		if edges != 0 {
			msg, err := pr.parseEdgeDeletedMessage(output.frames[0].payload)
			if !testing.expect(t, err == nil && msg.edge_id == edge_id) do return false
		}
		msg, err := pr.parseTaskDeleted(output.frames[edges].payload)
		return testing.expect(t, err == nil && msg.task_id == id && msg.correlation_id == correlation && output.frames[edges].audience == .Requester)
	case .move_explicit, .move_append:
		if !testing.expect_value(t, output.count, 2) do return false
		msg, err := pr.parseTaskMoved(output.frames[0].payload)
		return testing.expect(t, err == nil && msg.task_id == id && msg.correlation_id == correlation && msg.status == .Todo && msg.order_index == order)
	case .update_title, .update_attachment, .complete_unblock8, .complete_unblock128:
		if !testing.expect_value(t, output.count, children + 2) do return false
		for i in 0 ..< children {
			child, err := pr.parseTaskUpdated(output.frames[i].payload, nil)
			if !testing.expect(t, err == nil && child.task.id == u64(first + i) && child.task.blocked_by == 0 && output.frames[i].audience == .Subscribers) do return false
		}
		attachments: [pr.MAX_ATTACHMENTS_PER_TASK]pr.Attachment
		msg, err := pr.parseTaskUpdated(output.frames[children].payload, attachments[:])
		if !testing.expect(t, err == nil && msg.task.id == id && msg.correlation_id == correlation) do return false
		if kind == .update_title do return testing.expect_value(t, string(msg.task.title), title)
		if kind == .update_attachment do return testing.expect(t, len(msg.task.attachments) == 1 && string(msg.task.attachments[0].file_id) == string(attachment.file_id))
		return testing.expect(t, msg.task.status == .Done && msg.task.completed_at > 0)
	}
	return false
}
