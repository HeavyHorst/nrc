package sqlite_bench

import nrc "../.."

import "../../clock"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import pr "../../protocol"
import sql "../../sqlite"
import db "../../workspace_db"

@(test)
benchmark_sqlite_slice_register :: proc(t: ^testing.T) {
	enabled := os.get_env("BENCH_SQLITE_SLICE_REGISTER", context.allocator); defer delete(enabled)
	if enabled != "1" do return
	base := os.get_env("BENCH_SQLITE_DIR", context.allocator); defer delete(base)
	for n in ([3]int{1000, 10000, 100000}) {
		if COMPARE && n > COMPARE_MAX do break
		dir, err := os.make_directory_temp(base, "nrc-slice-register-*", context.allocator)
		if !testing.expect(t, err == nil) do return
		defer {os.remove_all(dir); delete(dir)}
		name := fmt.aprintf("%s/shard.sqlite3", dir); defer delete(name)
		path := strings.clone_to_cstring(name); defer delete(path)
		store, rc := db.open(path, create = true)
		if !testing.expect_value(t, rc, sql.OK) do return
		defer db.close(&store)
		assert(db.begin(&store) == sql.OK)
		for i in 1 ..= n {
			// Exactly 64 slices match the sparse filters at every size. Each
			// slice has one task, plus one unassigned task in the workspace.
			owner := i > n - 64 ? "needle" : "background"
			buf: [96]byte
			// Exactly 100 scattered name hits, below the probe's 25% hit rate.
			suffix := " scattered" if i % (n / 100) == 0 else ""
			preview := fmt.bprintf(buf[:], `%s"version":1,"name":"%s slice%s","owner":"%s"}`, "{", owner, suffix, owner)
			asset := nrc.slice_test_slice_asset(u64(i), preview, i64(i))
			assert(nrc.sqlite_put_asset(&store, "bench", &asset, insert_only = true) == sql.OK)
			task := pr.Task {
				id      = u64(i),
				status  = .Todo,
				project = transmute([]byte)owner,
			}
			assert(db.put_task(&store, "bench", &task) == sql.OK)
			key := pr.Asset {
				asset_id = u64(i),
			}
			assert(
				nrc.sqlite_projection_write(
					&store,
					"INSERT INTO edges VALUES(?1,?2,?3,?4,?5,?6,?7,0,x'')",
					"bench",
					&key,
					{i64(pr.TargetType.Task), u64(i), i64(pr.TargetType.Asset), u64(i), i64(pr.RelationType.MemberOf)},
				) ==
				sql.OK,
			)
		}
		unassigned := pr.Task {
			id     = u64(n + 1),
			status = .Todo,
		}
		assert(db.put_task(&store, "bench", &unassigned) == sql.OK)
		assert(db.commit(&store) == sql.OK)
		for label in ([?]string{"first", "middle_cursor", "owner", "project", "name", "name_next", "name_sparse", "name_sparse_next", "ungrouped", "owners_facet"}) {
			if !sqlite_slice_register_bench_case(t, &store, n, label) do return
			if COMPARE do break
		}
		if COMPARE do continue
		assert(db.begin(&store) == sql.OK)
		group := pr.Asset {
			asset_id   = u64(n + 1),
			asset_type = .SliceGroup,
			preview    = transmute([]byte)string(`{"version":1,"name":"Group"}`),
		}
		assert(nrc.sqlite_put_asset(&store, "bench", &group, insert_only = true) == sql.OK)
		for i in n - 63 ..= n {
			preview := fmt.aprintf(`%s"version":2,"name":"needle slice","owner":"needle","closed":%v,"group_id":"%d"}`, "{", i > n - 32, n + 1)
			defer delete(preview)
			asset := nrc.slice_test_slice_asset(u64(i), preview, i64(i))
			assert(nrc.sqlite_put_asset(&store, "bench", &asset) == sql.OK)
		}
		// Increase the membership of one closed slice without changing page size.
		for i in 1 ..= n / 10 {
			key := pr.Asset {
				asset_id = u64(n + i + 1),
			}
			assert(
				nrc.sqlite_projection_write(
					&store,
					"INSERT INTO edges VALUES(?1,?2,?3,?4,?5,?6,?7,0,x'')",
					"bench",
					&key,
					{i64(pr.TargetType.Task), u64(i), i64(pr.TargetType.Asset), u64(n), i64(pr.RelationType.MemberOf)},
				) ==
				sql.OK,
			)
		}
		assert(db.commit(&store) == sql.OK)
		for label in ([?]string{"group_open", "group_closed_cursor", "group_name", "group_name_next", "name_broad", "name_broad_next", "name_broad_owner", "name_broad_owner_next", "name_broad_ungrouped", "name_broad_ungrouped_next", "name_broad_owner_group", "name_broad_owner_group_next"}) {
			if !sqlite_slice_register_bench_case(t, &store, n, label) do return
		}
	}
}

sqlite_slice_register_bench_case :: proc(t: ^testing.T, store: ^db.Store, n: int, label: string) -> bool {
	wire: [128]byte
	length: int
	first, total := n, n
	limit, stride := 16, 1
	name_search := false
	group_id: u64
	closed := false
	if label == "owners_facet" {
		length = pr.serializeListTaskProjectsRequest(0, 71, wire[:], .C_ListSliceOwners)
	} else {
		q := pr.ListTaskSlicesRequest {
			limit          = 16,
			correlation_id = 71,
		}
		case_name := strings.trim_suffix(label, "_next")
		switch case_name {
		case "first":
		case "middle_cursor":
			q.has_cursor = true; q.cursor_sort_at = i64(n / 2); q.cursor_slice_id = u64(n / 2)
			first = n / 2 - 1
		case "owner":
			q.has_owner = true; q.owner = transmute([]byte)string("needle"); total = 64
		case "project":
			q.project = transmute([]byte)string("needle"); total = 64
		case "name":
			q.has_name = true; q.name = transmute([]byte)string("NEEDLE"); total = 64
		case "name_sparse":
			q.has_name = true; q.name = transmute([]byte)string("SCATTERED")
			stride, total = n / 100, 100
		case "name_broad", "name_broad_owner", "name_broad_ungrouped", "name_broad_owner_group":
			q.has_name = true; q.name = transmute([]byte)string("SLICE")
			limit = 100; q.limit = 100
			q.has_owner = case_name == "name_broad_owner" || case_name == "name_broad_owner_group"
			if q.has_owner {q.owner = transmute([]byte)string("background")}
			q.has_group = case_name == "name_broad_ungrouped" || case_name == "name_broad_owner_group"
			first = n - (64 if q.has_owner || q.has_group else 32)
			total = first
		case "ungrouped":
			q.has_group = true
		case "group_open", "group_closed_cursor", "group_name":
			group_id = u64(n + 1)
			q.has_group = true; q.include_groups = true; q.group_id = group_id
			first, total = n - 32, 32
			if label == "group_closed_cursor" {
				q.include_closed = true; q.has_cursor = true
				q.cursor_sort_at = i64(n - 63); q.cursor_slice_id = u64(n - 63)
				first, total, closed = n, 64, true
			}
			if case_name == "group_name" {q.has_name = true; q.name = transmute([]byte)string("NEEDLE")}
		}
		name_search = q.has_name
		length = pr.serializeListTaskSlicesRequest(q, wire[:])
		if strings.has_suffix(label, "_next") {
			request := db.Request {
				workspace = "bench",
				opcode    = .C_ListTaskSlices,
				body      = wire[2:length],
			}
			output := db.Command_Output {
				limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE,
			}
			defer db.destroy_command_output(&output)
			assert(db.begin(store) == sql.OK)
			assert(nrc.sqlite_execute_command(store, &request, &output) == sql.OK)
			assert(db.commit(store) == sql.OK)
			if !testing.expect_value(t, output.count, 1) do return false
			page, err := pr.parseTaskSliceList(output.frames[0].payload); defer delete(page.slices)
			if !testing.expect(t, err == nil && page.success && page.has_more && len(page.slices) == limit, label) do return false
			if !testing.expect_value(t, page.next_cursor_slice_id, u64(first - (limit - 1) * stride)) do return false
			q.has_cursor = true
			q.cursor_sort_at = page.next_cursor_sort_at
			q.cursor_slice_id = page.next_cursor_slice_id
			first -= limit * stride; total -= limit
			length = pr.serializeListTaskSlicesRequest(q, wire[:])
		}
	}
	assert(length > 2)
	request := db.Request {
		workspace = "bench",
		opcode    = pr.get_opcode(wire[:length]),
		body      = wire[2:length],
	}
	{
		output := db.Command_Output {
			limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE,
		}
		defer db.destroy_command_output(&output)
		assert(db.begin(store) == sql.OK)
		assert(nrc.sqlite_execute_command(store, &request, &output) == sql.OK)
		assert(db.commit(store) == sql.OK)
		if !testing.expect_value(t, output.count, 1) do return false
		p := output.frames[0].payload
		if label == "owners_facet" {
			want: [96]byte
			count := pr.serializeTaskProjects({projects = {"background", "needle"}, correlation_id = 71}, want[:], .S_SliceOwners)
			if !testing.expect(t, count > 0 && string(p) == string(want[:count])) do return false
		} else {
			page, err := pr.parseTaskSliceList(p); defer delete(page.slices)
			want_total := name_search ? u32(0) : u32(total)
			if !testing.expect(t, err == nil && page.success && len(page.slices) == min(limit, total) && page.has_more == (total > limit) && page.total_count == want_total, label) do return false
			if !testing.expect(t, page.assigned_tasks == (label == "first" ? u32(n) : 0) && page.unassigned_tasks == (label == "first" ? 1 : 0), label) do return false
			for item, i in page.slices {
				want_todo := 1 + (n / 10 if closed && i == 0 else 0)
				if !testing.expect(t, item.slice_id == u64(first - i * stride) && int(item.todo) == want_todo && item.group_id == group_id && (item.flags & pr.TaskSliceFlag_CLOSED != {}) == closed, label) do return false
			}
		}
	}
	expected := sqlite_graph_bench_once(store, &request)
	if !testing.expect(t, expected != 0) do return false
	checksum: u64; rounds := 0
	start := clock.now_monotonic()
	for {
		checksum += sqlite_graph_bench_once(store, &request); rounds += 1
		if time.diff(start, clock.now_monotonic()) >= 600 * time.Millisecond do break
	}
	elapsed := i64(time.diff(start, clock.now_monotonic()))
	if !testing.expect_value(t, checksum, expected * u64(rounds)) do return false
	fmt.printf("SQLITE_SLICE_REGISTER,%s,%d,warm,WAL_FULL,%d,%d\n", label, n, rounds, elapsed)
	return true
}
