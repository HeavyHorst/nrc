package sqlite_bench

import nrc "../.."

import "../../clock"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"
import pr "../../protocol"
import sql "../../sqlite"
import db "../../workspace_db"

@(test)
benchmark_sqlite_chronicle :: proc(t: ^testing.T) {
	enabled := os.get_env("BENCH_SQLITE_CHRONICLE", context.allocator); defer delete(enabled)
	if enabled != "1" do return
	base := os.get_env("BENCH_SQLITE_DIR", context.allocator); defer delete(base)
	fmt.println("suite,case,terminal_inputs,pending_inputs,gaps,rounds,elapsed_ns")
	for n in ([3]int{1000, 10000, 100000}) {
		dir, err := os.make_directory_temp(base, "nrc-sqlite-chronicle-bench-*", context.allocator)
		if !testing.expect(t, err == nil) do return
		defer {os.remove_all(dir); delete(dir)}
		name := fmt.aprintf("%s/shard.sqlite3", dir); defer delete(name)
		path := strings.clone_to_cstring(name); defer delete(path)
		store, rc := db.open(path, create = true)
		if !testing.expect_value(t, rc, sql.OK) do return
		defer db.close(&store)
		gap_count := n / 10
		pending_count := min(n / 10, 4096)
		sqlite_chronicle_bench_seed(&store, n, gap_count, pending_count)
		for label in ([?]string{"status_history", "status_history_note", "history", "history_asc", "history_next", "history_asc_next", "history_note", "history_note_asc", "history_note_next", "history_note_asc_next", "gaps", "gaps_asc", "gaps_next", "gaps_asc_next", "gaps_note", "gaps_note_asc", "gaps_note_next", "gaps_note_asc_next", "status_pending", "status_pending_note"}) {
			pending := 0
			if label == "status_pending" {
				assert(db.begin(&store) == sql.OK)
				assert(
					sql.exec(
						store.db,
						`INSERT INTO chronicle_inputs
 (workspace,source_id,note_id,epoch,captured_at,expires_at,actor_id,actor_name,operation,
 before_present,after_present,before_version,after_version,before_bytes,after_bytes,before_hash,after_hash,state,reason)
 SELECT x'73657276696365',id,x'0000000000000001',1,1,9223372036854775807,x'',x'',1,0,1,0,1,0,0,x'',x'',0,x''
 FROM bench_chronicle_ids WHERE kind=2;
 INSERT INTO chronicle_jobs
 (workspace,generation,note_id,epoch,owner,consumer,lease_until,state,source_key,created_at,first_at,last_at)
 SELECT workspace,source_id,note_id,1,x'61',x'62',9223372036854775807,0,CAST(zeroblob(24)||source_id AS BLOB),1,1,1
 FROM chronicle_inputs WHERE state=0 ORDER BY source_id LIMIT 1;
 INSERT INTO chronicle_job_inputs SELECT workspace,generation,0,generation,x'',x'' FROM chronicle_jobs WHERE state=0;`,
						nil,
						nil,
						nil,
					) ==
					sql.OK,
				)
				assert(db.commit(&store) == sql.OK)
			}
			if strings.has_prefix(label, "status_pending") do pending = pending_count
			q := pr.Chronicle_Request {
				op = "status",
			}
			if strings.has_prefix(label, "history") || strings.has_prefix(label, "gaps") {
				q = {
					op           = "history" if strings.has_prefix(label, "history") else "gaps",
					cursor       = "0",
					limit        = 16,
					newest_first = !strings.contains(label, "_asc"),
				}
				if strings.has_suffix(label, "_next") {
					mid := n / 2 if q.op == "history" else n + gap_count / 2
					q.cursor = fmt.aprintf("%d", mid)
				}
			}
			defer {if q.cursor != "" && q.cursor != "0" do delete(q.cursor)}
			if strings.contains(label, "_note") do q.note_id = "1"
			if !sqlite_chronicle_bench_validate(t, &store, q, n, gap_count, pending) do return
			wire: [1024]byte
			len := pr.serializeChronicleRequest(q, 73, wire[:]); assert(len > 2)
			request := db.Request {
				workspace        = "service",
				subject          = "bench",
				chronicle_access = pr.CHRONICLE_ACCESS_READ,
				opcode           = .C_Chronicle,
				body             = wire[2:len],
			}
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
			fmt.printf("CHRONICLE,%s,%d,%d,%d,%d,%d\n", label, n, pending, gap_count, rounds, elapsed)
		}
	}
}

sqlite_chronicle_bench_seed :: proc(store: ^db.Store, n, gaps, pending: int) {
	assert(db.begin(store) == sql.OK)
	assert(db.configure_chronicle(store, {"service"}) == sql.OK)
	note := pr.Asset {
		asset_id   = 1,
		asset_type = .Note,
		preview    = transmute([]byte)string(`{"title":"Benchmark note"}`),
	}
	assert(nrc.sqlite_put_asset(store, "service", &note, true) == sql.OK)
	note.asset_id = 2
	assert(nrc.sqlite_put_asset(store, "service", &note, true) == sql.OK)
	assert(sql.exec(store.db, "CREATE TEMP TABLE bench_chronicle_ids(id BLOB PRIMARY KEY, kind INTEGER) WITHOUT ROWID", nil, nil, nil) == sql.OK)
	s: ^sql.Statement
	assert(sql.prepare_v2(store.db, "INSERT INTO bench_chronicle_ids VALUES(?1,?2)", -1, &s, nil) == sql.OK)
	for i in 1 ..= n + gaps + pending {
		kind: i64 = i <= n ? 0 : i <= n + gaps ? 1 : 2
		assert(sql.bind_id(s, 1, u64(i)) == sql.OK && sql.bind_int64(s, 2, kind) == sql.OK)
		assert(sql.step(s) == sql.DONE && sql.reset(s) == sql.OK)
	}
	assert(sql.finalize(s) == sql.OK)
	assert(
		sql.exec(
			store.db,
			`INSERT INTO chronicle_inputs
 (workspace,source_id,note_id,epoch,captured_at,expires_at,actor_id,actor_name,operation,
 before_present,after_present,before_version,after_version,before_bytes,after_bytes,before_hash,after_hash,state,reason)
 SELECT x'73657276696365',id,CASE WHEN instr('13579BDF',substr(hex(id),16,1))>0 THEN x'0000000000000001' ELSE x'0000000000000002' END,1,1,2,x'',x'',1,0,1,0,1,0,0,x'',x'',
 CASE WHEN substr(id,8,1)=x'00' THEN 2 ELSE 1 END,x'' FROM bench_chronicle_ids WHERE kind=0;
 INSERT INTO chronicle_jobs
 (workspace,generation,note_id,epoch,owner,consumer,lease_until,state,source_key,summary,created_at,first_at,last_at,publication_generation)
 SELECT workspace,source_id,note_id,1,x'61',x'62',2,state,CAST(zeroblob(24)||source_id AS BLOB),x'726573756c74',1,1,1,source_id
 FROM chronicle_inputs;
 INSERT INTO chronicle_job_inputs SELECT workspace,generation,0,generation,x'',x'' FROM chronicle_jobs;
 INSERT INTO chronicle_gaps
 SELECT x'73657276696365',id,id,CASE WHEN instr('13579BDF',substr(hex(id),16,1))>0 THEN x'0000000000000001' ELSE x'0000000000000002' END,x'74746c',1,1,1 FROM bench_chronicle_ids WHERE kind=1;`,
			nil,
			nil,
			nil,
		) ==
		sql.OK,
	)
	assert(db.commit(store) == sql.OK)
}

sqlite_chronicle_bench_validate :: proc(t: ^testing.T, store: ^db.Store, q: pr.Chronicle_Request, n, gaps, pending: int) -> bool {
	// The test helper decodes into the caller's allocator; use a scoped arena.
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return false
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	r, rc := nrc.sqlite_chronicle_service_call(t, store, q, access = pr.CHRONICLE_ACCESS_READ)
	if !testing.expect_value(t, rc, sql.OK) || !testing.expect_value(t, r.status, "ok") do return false
	cursor, _ := strconv.parse_int(q.cursor)
	step := -1 if q.newest_first else 1
	switch q.op {
	case "status":
		testing.expect_value(t, r.pending, i64(pending))
		testing.expect_value(t, r.acknowledged, i64(n / 256 if q.note_id == "" else 0))
		testing.expect_value(t, r.processing, i64(pending > 0 ? 1 : 0))
		testing.expect_value(t, r.failed, i64(0))
		testing.expect_value(t, r.expired, i64(0))
		testing.expect_value(t, r.gap_count, i64(gaps if q.note_id == "" else gaps / 2))
	case "history":
		if !testing.expect_value(t, len(r.entries), 16) do return false
		id := n if q.newest_first else 1
		if cursor != 0 do id = cursor + step
		for entry in r.entries {
			for id % 256 == 0 || (q.note_id != "" && id % 2 == 0) do id += step
			testing.expect_value(t, entry.generation, fmt.aprintf("%d", id))
			testing.expect(t, entry.source_available)
			if !testing.expect_value(t, len(entry.sources), 1) do return false
			testing.expect_value(t, entry.sources[0], entry.generation)
			id += step
		}
		testing.expect_value(t, r.cursor, r.entries[15].generation)
		testing.expect(t, r.more)
	case "gaps":
		if !testing.expect_value(t, len(r.gaps), 16) do return false
		id := n + gaps if q.newest_first else n + 1
		if cursor != 0 do id = cursor + step
		for row in r.gaps {
			if q.note_id != "" && id % 2 == 0 do id += step
			testing.expect_value(t, row.first_source, fmt.aprintf("%d", id))
			testing.expect(t, row.source_available)
			testing.expect_value(t, row.input_count, i64(1))
			id += step
		}
		testing.expect_value(t, r.cursor, r.gaps[15].first_source)
		testing.expect(t, r.more)
	}
	return true
}
