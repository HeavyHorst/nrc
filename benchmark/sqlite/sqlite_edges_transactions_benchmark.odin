package sqlite_bench

import nrc "../.."

import "../../clock"
import "core:c"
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
benchmark_sqlite_edges_transactions :: proc(t: ^testing.T) {
	enabled := os.get_env("BENCH_SQLITE_EDGES_TRANSACTIONS", context.allocator); defer delete(enabled)
	if enabled != "1" do return
	base := os.get_env("BENCH_SQLITE_DIR", context.allocator); defer delete(base)
	for n in ([3]int{1000, 10000, 100000}) {
		dir, err := os.make_directory_temp(base, "nrc-edges-transactions-*", context.allocator)
		if !testing.expect(t, err == nil) do return
		defer {os.remove_all(dir); delete(dir)}
		name := fmt.aprintf("%s/shard.sqlite3", dir); defer delete(name)
		path := strings.clone_to_cstring(name); defer delete(path)
		store, rc := db.open(path, create = true)
		if !testing.expect_value(t, rc, sql.OK) do return
		defer db.close(&store)
		assert(db.begin(&store) == sql.OK)
		for i in 1 ..= n {
			task := pr.Task {
				id         = u64(i),
				title      = transmute([]byte)string("Existing task"),
				blocked_by = i == 2 ? 1 : 0,
			}
			assert(db.put_task(&store, "bench", &task) == sql.OK)
			// Task 1 has a fixed degree of 64; task 2's degree grows with N.
			source, target := i <= 64 ? u64(1) : u64(2), u64(3 + i % (n - 2))
			if i % 2 == 0 do source, target = target, source
			key := pr.Asset {
				asset_id = u64(i),
			}
			assert(
				nrc.sqlite_projection_write(
					&store,
					"INSERT INTO edges VALUES(?1,?2,?3,?4,?5,?6,?7,0,x'')",
					"bench",
					&key,
					{i64(pr.TargetType.Task), source, i64(pr.TargetType.Task), target, i64(pr.RelationType.References)},
				) ==
				sql.OK,
			)
		}
		assert(db.advance_floor(&store, u64(n), .Edge) == sql.OK)
		assert(db.advance_floor(&store, u64(n)) == sql.OK)
		slice := nrc.slice_test_slice_asset(1, `{"version":1,"name":"Benchmark slice"}`)
		assert(nrc.sqlite_put_asset(&store, "bench", &slice) == sql.OK)
		assert(db.advance_floor(&store, 1, .Asset) == sql.OK)
		assert(db.commit(&store) == sql.OK)
		reader, reader_rc := db.open(path, read_only = true)
		if !testing.expect_value(t, reader_rc, sql.OK) do return
		defer db.close(&reader)
		if !sqlite_edge_bench_reads(t, &store, n) do return
		if !sqlite_edge_bench_writes(t, &store, &reader, n) do return
		if !sqlite_transaction_bench(t, &store, &reader, n) do return
		if !sqlite_transaction_bench_operations(t, &store, &reader, n) do return
	}
}

sqlite_edge_bench_reads :: proc(t: ^testing.T, store: ^db.Store, n: int) -> bool {
	for label in ([?]string{"endpoint_full", "endpoint_first", "endpoint_next", "hub_next", "workspace_full", "workspace_first", "workspace_next"}) {
		if label == "workspace_full" && n > 1000 do continue // Larger exports exceed the wire limit.
		wire: [64]byte
		length: int
		total, count, first := 64, 16, 1
		switch label {
		case "endpoint_full":
			count = 64
			length = pr.serializeListEdgesRequest({target_type = .Task, target_id = 1}, wire[:])
		case "endpoint_first", "endpoint_next", "hub_next":
			target: u64 = 1
			if label == "endpoint_next" do first = 17
			if label == "hub_next" {target = 2; first = n / 2 + 1; total = n - 64}
			length = pr.serializeListEdgesPagedRequest({target_type = .Task, target_id = target, limit = 16, after_edge_id = u64(first - 1)}, wire[:])
		case "workspace_full":
			count = n
			length = pr.serializeListAllEdgesRequest({}, wire[:])
		case "workspace_first", "workspace_next":
			total = n
			if label == "workspace_next" do first = n / 2 + 1
			length = pr.serializeListAllEdgesPagedRequest({limit = 16, after_edge_id = u64(first - 1)}, wire[:])
		}
		assert(length > 2)
		request := db.Request {
			workspace = "bench",
			opcode    = pr.get_opcode(wire[:length]),
			body      = wire[2:length],
		}
		{
			output := db.Command_Output {
				limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE + size_of(db.Command_Frame),
			}
			defer db.destroy_command_output(&output)
			assert(db.begin(store) == sql.OK)
			assert(nrc.sqlite_execute_task_command(store, &request, &output) == sql.OK)
			assert(db.commit(store) == sql.OK)
			if !testing.expect_value(t, output.count, 1) do return false
			p := output.frames[0].payload
			buf: [1000]pr.Edge
			edges: []pr.Edge
			#partial switch request.opcode {
			case .C_ListEdges:
				page, e := pr.parseEdgeListMessage(p, buf[:]); if !testing.expect(t, e == nil) do return false
				edges = page.edges
			case .C_ListAllEdges:
				page, e := pr.parseAllEdgeListMessage(p, buf[:]); if !testing.expect(t, e == nil) do return false
				edges = page.edges
			case .C_ListAllEdgesPaged:
				page, e := pr.parseAllEdgeListPageMessage(p, buf[:])
				if !testing.expect(t, e == nil && page.has_more && page.total_count == u32(total)) do return false
				edges = page.edges
			case .C_ListEdgesPaged:
				if !testing.expect(t, len(p) >= 39 && pr.get_opcode(p) == .S_EdgeListPage && p[20] == 1) do return false
				found_total, _ := endian.get_u32(p[29:], .Big)
				found_count, _ := endian.get_u16(p[33:], .Big)
				if !testing.expect(t, found_total == u32(total) && found_count == u16(count) && len(p) == 39 + count * pr.getSizeEdge({})) do return false
				for i in 0 ..< count {
					buf[i].edge_id, _ = endian.get_u64(p[39 + i * pr.getSizeEdge({}):], .Big)
				}
				edges = buf[:count]
			}
			if !testing.expect_value(t, len(edges), count) do return false
			if !testing.expect(t, edges[0].edge_id == u64(first) && edges[count - 1].edge_id == u64(first + count - 1)) do return false
		}
		expected := sqlite_graph_bench_once(store, &request)
		if !testing.expect(t, expected != 0) do return false
		rounds := 0; checksum: u64
		start := clock.now_monotonic()
		for {
			for _ in 0 ..< 16 do checksum += sqlite_graph_bench_once(store, &request)
			rounds += 16
			if time.diff(start, clock.now_monotonic()) >= 600 * time.Millisecond do break
		}
		elapsed := i64(time.diff(start, clock.now_monotonic()))
		if !testing.expect_value(t, checksum, expected * u64(rounds)) do return false
		fmt.printf("SQLITE_EDGES_TRANSACTIONS,%s,%d,%d,%d\n", label, n, rounds, elapsed)
	}
	return true
}

sqlite_edge_bench_writes :: proc(t: ^testing.T, store, reader: ^db.Store, n: int) -> bool {
	next := u64(n + 1)
	for membership in ([2]bool{false, true}) {
		create, remove: [64]byte
		relation := membership ? pr.RelationType.MemberOf : .References
		length := pr.serializeCreateEdgeRequest(
			{source_type = .Task, source_id = 1, target_type = .Asset, target_id = 1, relation = relation, correlation_id = 71},
			create[:],
		)
		assert(length > 2)
		request := db.Request {
			workspace = "bench",
			actor     = "bench",
			subject   = "bench",
			timestamp = 100,
			opcode    = .C_CreateEdge,
			body      = create[2:length],
		}
		elapsed: [2]i64; rounds := 0
		for min(elapsed[0], elapsed[1]) < 600_000_000 {
			for i in 0 ..< 2 {
				if i == 0 {request.opcode = .C_CreateEdge; request.body = create[2:length]} else {
					size := pr.serializeDeleteEdgeRequest(0, next, remove[:], 71)
					assert(size > 2)
					request.opcode = .C_DeleteEdge; request.body = remove[2:size]
				}
				output := db.Command_Output {
					limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE,
				}
				defer db.destroy_command_output(&output)
				start := clock.now_monotonic()
				assert(db.begin(store) == sql.OK)
				assert(nrc.sqlite_execute_task_command(store, &request, &output) == sql.OK)
				assert(db.commit(store) == sql.OK)
				elapsed[i] += i64(time.diff(start, clock.now_monotonic()))
				if !testing.expect_value(t, output.count, 2) do return false
				if i == 0 {
					msg, err := pr.parseEdgeCreatedMessage(output.frames[0].payload)
					if !testing.expect(t, err == nil && msg.edge.edge_id == next && msg.edge.relation == relation) do return false
				} else {
					msg, err := pr.parseEdgeDeletedMessage(output.frames[0].payload)
					if !testing.expect(t, err == nil && msg.edge_id == next) do return false
				}
				if !sqlite_write_bench_count(t, reader, "SELECT count(*) FROM edges WHERE workspace=?1 AND id=?2 AND source_id=?3 AND target_id=?3 AND relation=?4", "bench", {next, u64(1), i64(relation)}, i64(1 - i)) do return false
				if !sqlite_write_bench_history(t, reader, "bench", 3, next, next, i == 0 ? "created" : "deleted", 1) do return false
				if membership {
					s, rc := nrc.sqlite_chronicle_statement(reader, "SELECT backlog FROM slice_summaries WHERE workspace=?1 AND slice_id=?2", "bench", {u64(1)})
					assert(rc == sql.OK); defer sql.finalize(s)
					if !testing.expect(t, sql.step(s) == sql.ROW && sql.column_int64(s, 0) == i64(1 - i)) do return false
				}
			}
			next += 1; rounds += 1
		}
		for label, i in ([2]string{"create", "delete"}) do fmt.printf("SQLITE_EDGES_TRANSACTIONS,edge_%s_%s,%d,%d,%d\n", label, membership ? "membership" : "generic", n, rounds, elapsed[i])
	}
	return true
}

sqlite_transaction_bench :: proc(t: ^testing.T, store, reader: ^db.Store, n: int) -> bool {
	edge_floor: u64
	{
		s: ^sql.Statement
		assert(sql.prepare_v2(store.db, "SELECT high_water FROM sequences WHERE domain='edge'", -1, &s, nil) == sql.OK)
		defer sql.finalize(s)
		assert(sql.step(s) == sql.ROW)
		rc: c.int
		edge_floor, rc = sql.column_id(s, 0)
		assert(rc == sql.OK)
	}
	b: [4][512]byte
	task := pr.serializeTransactionTaskCreate({title = transmute([]byte)string("New task"), blocked_by = {.Existing, .Task, 0}}, b[0][:])
	note := pr.serializeTransactionAssetCreate(
		{asset_type = .Note, parent_type = .Task, parent = {.CreatedBy, .Task, 0}, preview = transmute([]byte)string(`{"project":"Bench"}`)},
		b[1][:],
	)
	edge := pr.serializeTransactionEdgeCreate({source = {.CreatedBy, .Asset, 1}, target = {.Existing, .Task, 2}, relation = .RelatedTo}, b[2][:])
	blocked := pr.serializeTransactionDelete({entity = {.Existing, .Task, 1}}, b[3][:], .Task)
	ops := [4]pr.TransactionOperation{{.TaskCreate, b[0][:task]}, {.AssetCreate, b[1][:note]}, {.EdgeCreate, b[2][:edge]}, {.TaskDelete, b[3][:blocked]}}
	// The live dependent prevents deleting task 1 after the task insert but
	// before the note and edge writes. The commit case must reuse the same IDs.
	for rejected in ([2]bool{true, false}) {
		wire: [4096]byte
		length := pr.serializeApplyTransactionRequest(71, ops[:rejected ? 4 : 3], wire[:])
		assert(length > 2)
		request := db.Request {
			opcode    = .C_ApplyTransaction,
			workspace = "bench",
			actor     = "bench",
			subject   = "bench",
			body      = wire[2:length],
		}
		elapsed: i64; rounds := 0
		for elapsed < 600_000_000 {
			request.timestamp = i64(rounds + 1)
			output := db.Command_Output {
				limit = 256 * 1024,
			}
			defer db.destroy_command_output(&output)
			start := clock.now_monotonic()
			assert(db.begin(store) == sql.OK)
			assert(nrc.sqlite_execute_task_command(store, &request, &output) == sql.OK)
			assert(db.commit(store) == sql.OK)
			elapsed += i64(time.diff(start, clock.now_monotonic()))
			results := [3]pr.TransactionOperationResult {
				{.TaskCreate, u64(n + rounds + 1)},
				{.AssetCreate, u64(rounds + 2)},
				{.EdgeCreate, edge_floor + u64(rounds + 1)},
			}
			want: [64]byte
			size := pr.serializeTransactionResult(71, rejected ? .Rejected : .Committed, rejected ? 3 : max(u16), results[:rejected ? 0 : 3], want[:])
			if !testing.expect(t, output.count > 0 && (!rejected || output.count == 1) && string(output.frames[output.count - 1].payload) == string(want[:size])) do return false
			want_rows: i64 = rejected ? 0 : 1
			task_id, note_id, edge_id := results[0].entity_id, results[1].entity_id, results[2].entity_id
			if !sqlite_write_bench_count(t, reader, "SELECT count(*) FROM assets WHERE workspace=?1 AND id=?2 AND parent_type=1 AND parent_id=?3", "bench", {note_id, task_id}, want_rows) do return false
			if !sqlite_write_bench_count(t, reader, "SELECT count(*) FROM edges WHERE workspace=?1 AND id=?2 AND source_id=?3 AND target_id=?4", "bench", {edge_id, note_id, u64(2)}, want_rows) do return false
			for result, i in results {
				if !sqlite_write_bench_history(t, reader, "bench", i64(i + 1), result.entity_id, result.entity_id, "created", want_rows) do return false
			}
			if rejected {
				if !testing.expect(t, sqlite_write_bench_floor(reader, "task") == u64(n) && sqlite_write_bench_floor(reader, "asset") == 1 && sqlite_write_bench_floor(reader, "edge") == edge_floor) do return false
			}
			rounds += 1
		}
		id := rejected ? u64(n + 1) : u64(n + rounds)
		saved, found, rc := db.get_task(reader, "bench", 0, id); defer db.destroy_task(&saved)
		if !testing.expect(t, rc == sql.OK && found != rejected && (rejected || string(saved.title) == "New task")) do return false
		fmt.printf("SQLITE_EDGES_TRANSACTIONS,transaction_%s,%d,%d,%d\n", rejected ? "rollback" : "commit", n, rounds, elapsed)
	}
	return true
}
