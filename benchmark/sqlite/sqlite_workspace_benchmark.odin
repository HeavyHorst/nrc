package sqlite_bench

import nrc "../.."

import "../../clock"
import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import pr "../../protocol"
import sql "../../sqlite"
import db "../../workspace_db"

@(test)
benchmark_sqlite_workspace :: proc(t: ^testing.T) {
	enabled := os.get_env("BENCH_SQLITE_WORKSPACE", context.allocator); defer delete(enabled)
	if enabled != "1" do return
	base := os.get_env("BENCH_SQLITE_DIR", context.allocator); defer delete(base)
	for n in ([3]int{1000, 10000, 100000}) {
		if COMPARE && n > COMPARE_MAX do break
		dir, err := os.make_directory_temp(base, "nrc-sqlite-workspace-bench-*", context.allocator)
		if !testing.expect(t, err == nil) do return
		defer {os.remove_all(dir); delete(dir)}
		path := fmt.aprintf("%s/shard.sqlite3", dir); defer delete(path)
		cpath := strings.clone_to_cstring(path); defer delete(cpath)
		store, rc := db.open(cpath, create = true)
		if !testing.expect_value(t, rc, sql.OK) do return
		defer db.close(&store)
		assert(db.begin(&store) == sql.OK)
		for i in 1 ..= n {
			task := pr.Task {
				id     = u64(i),
				status = .Todo,
				due_at = i64(i),
				title  = transmute([]byte)string("Scheduled work"),
			}
			assert(db.put_task(&store, "bench", &task) == sql.OK)
			preview := i % 10 == 0 ? `{"version":1,"title":"Needle Company"}` : `{"version":1,"title":"Other Company"}`
			if i % 20 == 1 do preview = `{"version":1,"title":"Other Company","archived":true}`
			company := pr.Asset {
				asset_id   = u64(i),
				asset_type = .CustomerCompany,
				preview    = transmute([]byte)preview,
			}
			assert(nrc.sqlite_put_asset(&store, "bench", &company, true) == sql.OK)
			contact := pr.Asset {
				asset_id   = u64(n + i),
				asset_type = .CustomerContact,
				preview    = transmute([]byte)string(`{"version":1,"title":"Common Contact"}`),
			}
			if i % 20 == 2 do contact.preview = transmute([]byte)string(`{"version":1,"title":"Quartz Contact"}`)
			if i == n / 2 + 3 do contact.preview = transmute([]byte)string(`{"version":1,"title":"Sapphire Contact"}`)
			assert(nrc.sqlite_put_asset(&store, "bench", &contact, true) == sql.OK)
			source, target := contact.asset_id, company.asset_id
			if i % 40 == 2 {source, target = target, source}
			assert(
				nrc.sqlite_projection_write(
					&store,
					"INSERT INTO edges VALUES(?1,?2,?3,?4,?3,?5,?6,0,x'')",
					"bench",
					&company,
					{i64(pr.TargetType.Asset), source, target, i64(pr.RelationType.MemberOf)},
				) ==
				sql.OK,
			)
		}
		assert(db.commit(&store) == sql.OK)
		for label in ([?]string{"calendar_first", "calendar_cursor", "customers_first", "customers_archived", "customers_search_cursor", "customers_contact_cursor", "customers_rare_cursor", "customers_no_match", "overview", "overview_open_slices"}) {
			if COMPARE && label != "overview" do continue
			wire: [256]byte
			length: int
			request := db.Request {
				workspace = "bench",
				actor     = "bench",
				timestamp = i64(n + 1),
			}
			switch label {
			case "calendar_first", "calendar_cursor":
				q := pr.CalendarRequest {
					start          = 1,
					end            = i64(n + 1),
					limit          = 16,
					correlation_id = 73,
				}
				if label == "calendar_cursor" {q.has_cursor = true; q.cursor = {i64(n / 2), 0, u64(n / 2)}}
				length = pr.serializeCalendarRequest(q, wire[:]); request.opcode = .C_QueryCalendar
			case "customers_first", "customers_archived", "customers_search_cursor", "customers_contact_cursor", "customers_rare_cursor", "customers_no_match":
				q := pr.SearchCustomersRequest {
					limit          = 16,
					correlation_id = 73,
				}
				if label == "customers_search_cursor" {q.query = transmute([]byte)string("needle"); q.after_company_id = u64(n / 2)}
				if label == "customers_contact_cursor" {q.query = transmute([]byte)string("quartz"); q.after_company_id = u64(n / 2)}
				if label == "customers_rare_cursor" {q.query = transmute([]byte)string("sapphire"); q.after_company_id = u64(n / 2)}
				if label == "customers_no_match" {q.query = transmute([]byte)string("absent"); q.after_company_id = u64(n / 2)}
				q.include_archived = label == "customers_archived"
				length = pr.serializeSearchCustomersRequest(q, wire[:]); request.opcode = .C_SearchCustomers
			case "overview", "overview_open_slices":
				if label == "overview_open_slices" {
					request.workspace = "bench-open-slices"
					request.timestamp = 10 * 86_400_000_000_000
					sqlite_workspace_bench_seed_slices(&store, request.workspace, n)
				}
				request.opcode = .C_GetWorkspaceOverview
				length = pr.serializeListTaskProjectsRequest(0, 73, wire[:], request.opcode)
			}
			assert(length > 2)
			request.body = wire[2:length]
			if !sqlite_workspace_bench_validate(t, &store, &request, label, n) do return
			expected := sqlite_graph_bench_once(&store, &request)
			if !testing.expect(t, expected != 0) do return
			pilot_rounds := 1
			pilot: i64
			for {
				start := clock.now_monotonic()
				for _ in 0 ..< pilot_rounds do _ = sqlite_graph_bench_once(&store, &request)
				pilot = max(i64(time.diff(start, clock.now_monotonic())), 1)
				if pilot >= 50_000_000 do break
				pilot_rounds *= 2
			}
			rounds := max(1, int(600_000_000 * i64(pilot_rounds) / pilot))
			checksum: u64
			start := clock.now_monotonic()
			for _ in 0 ..< rounds do checksum += sqlite_graph_bench_once(&store, &request)
			elapsed := i64(time.diff(start, clock.now_monotonic()))
			if !testing.expect_value(t, checksum, expected * u64(rounds)) do return
			fmt.printf("SQLITE_WORKSPACE,%s,%d,%d,%d\n", label, n, rounds, elapsed)
		}
	}
}

sqlite_workspace_bench_seed_slices :: proc(store: ^db.Store, workspace: string, n: int) {
	open_preview :: `{"version":1,"name":"Open"}`
	closed_preview :: `{"version":1,"name":"Closed","closed":true}`
	assert(db.begin(store) == sql.OK)
	for i in 1 ..= 2 {
		task := pr.Task{id = u64(i), status = .Todo, created_at = 1, blocked_by = 2 if i == 1 else 0}
		assert(db.put_task(store, workspace, &task) == sql.OK)
	}
	// Half of the open slices share one blocked task; a closed slice covers
	// the other task without contributing to the open-slice buckets.
	for id in 1 ..= n + 1 {
		preview := open_preview if id <= n else closed_preview
		asset := pr.Asset{asset_id = u64(id), asset_type = .Slice, preview = transmute([]byte)preview}
		assert(nrc.sqlite_put_asset(store, workspace, &asset, insert_only = true) == sql.OK)
		if id > n / 2 && id <= n do continue
		assert(nrc.sqlite_projection_write(store, "INSERT INTO edges VALUES(?1,?2,?3,?4,?5,?6,?7,0,x'')", workspace, &asset,
			{i64(pr.TargetType.Task), u64(1 if id <= n else 2), i64(pr.TargetType.Asset), u64(id), i64(pr.RelationType.MemberOf)}) == sql.OK)
	}
	assert(db.commit(store) == sql.OK)
}

sqlite_workspace_bench_validate :: proc(t: ^testing.T, store: ^db.Store, request: ^db.Request, label: string, n: int) -> bool {
	output := db.Command_Output {
		limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE + size_of(db.Command_Frame),
	}
	defer db.destroy_command_output(&output)
	assert(db.begin(store) == sql.OK)
	if !testing.expect_value(t, nrc.sqlite_execute_command(store, request, &output), sql.OK) {db.rollback(store); return false}
	assert(db.commit(store) == sql.OK)
	if !testing.expect_value(t, output.count, 1) do return false
	p := output.frames[0].payload
	switch label {
	case "calendar_first", "calendar_cursor":
		if !testing.expect(t, len(p) >= 34 && pr.get_opcode(p) == .S_CalendarPage) do return false
		count, _ := endian.get_u16(p[10:], .Big)
		cursor, _ := endian.get_u64(p[22:], .Big)
		return testing.expect(t, count == 16 && p[12] == 1 && cursor == u64(label == "calendar_cursor" ? n / 2 + 16 : 16))
	case "customers_first", "customers_archived", "customers_search_cursor", "customers_contact_cursor", "customers_rare_cursor", "customers_no_match":
		if !testing.expect(t, len(p) >= 29 && pr.get_opcode(p) == .S_CustomerSearchPage) do return false
		count, _ := endian.get_u16(p[23:], .Big)
		total, _ := endian.get_u32(p[19:], .Big)
		cursor, _ := endian.get_u64(p[11:], .Big)
		want_total, want_cursor := n - n / 20, 17
		if label == "customers_archived" {want_total, want_cursor = n, 16}
		if label == "customers_search_cursor" {want_total, want_cursor = n / 10, n / 2 + 160}
		if label == "customers_contact_cursor" {want_total, want_cursor = n / 20, n / 2 + 302}
		if label == "customers_rare_cursor" do return testing.expect(t, count == 1 && p[10] == 0 && total == 1 && cursor == u64(n / 2 + 3), label)
		if label == "customers_no_match" do return testing.expect(t, count == 0 && p[10] == 0 && total == 0 && cursor == 0, label)
		return testing.expect(t, count == 16 && p[10] == 1 && total == u32(want_total) && cursor == u64(want_cursor), label)
	case "overview":
		if !testing.expect(t, len(p) >= 103 && pr.get_opcode(p) == .S_WorkspaceOverview) do return false
		todo, _ := endian.get_u32(p[19 + 4 * int(pr.TaskStatus.Todo):], .Big)
		unassigned, _ := endian.get_u32(p[39:], .Big)
		return testing.expect(t, p[10] == 1 && todo == u32(n) && unassigned == u32(n))
	case "overview_open_slices":
		half := u32(n / 2)
		msg := pr.WorkspaceOverview{success = true, sampled_at = request.timestamp, assigned_tasks = 2, open_slices = u32(n),
			size_buckets = {half, half, 0, 0, 0}, blocked_buckets = {half, half, 0}, age_buckets = {0, half, 0, 0, half}, correlation_id = 73}
		msg.status_counts[pr.TaskStatus.Todo] = 2
		buf: [128]byte
		size := pr.serializeWorkspaceOverview(msg, buf[:])
		return testing.expect_value(t, string(p), string(buf[:size]))
	}
	return false
}
