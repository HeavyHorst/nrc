package sqlite_bench

import nrc "../.."

import "../../clock"
import pr "../../protocol"
import sql "../../sqlite"
import db "../../workspace_db"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

Chronicle_Processing_Case :: enum {
	list_first,
	list_continuation,
	list_active_claim,
	claim_fresh,
	claim_skip_active,
	claim_reap_expired,
	chunk,
	chunk_expired_source,
	reserve,
	commit_publish,
	retry_reserved,
	status_parked,
	requeue_parked,
	delete_fixed,
	delete_note_fanout,
	cleanup_ttl_publish,
	capture_note_create,
}

CHRONICLE_PROCESSING_FIRST :: u64(0x10_0000)
CHRONICLE_PROCESSING_LIVE :: 12
CHRONICLE_PROCESSING_PAGE :: 4
CHRONICLE_PROCESSING_WORKSPACE :: "service"
CHRONICLE_PROCESSING_SUMMARY :: "Benchmark result"

@(test)
benchmark_sqlite_chronicle_processing :: proc(t: ^testing.T) {
	enabled := os.get_env("BENCH_SQLITE_CHRONICLE_PROCESSING", context.allocator); defer delete(enabled)
	if enabled != "1" do return
	base := os.get_env("BENCH_SQLITE_DIR", context.allocator); defer delete(base)
	fmt.println("suite,case,historical_inputs,historical_receipts,initial_pending,delete_receipts,cache,durability,rounds,elapsed_ns")
	for n in ([3]int{1000, 10000, 100000}) {
		dir, err := os.make_directory_temp(base, "nrc-sqlite-chronicle-processing-*", context.allocator)
		if !testing.expect(t, err == nil) do return
		defer {os.remove_all(dir); delete(dir)}
		name := fmt.aprintf("%s/shard.sqlite3", dir); defer delete(name)
		path := strings.clone_to_cstring(name); defer delete(path)
		store, rc := db.open(path, create = true)
		if !testing.expect_value(t, rc, sql.OK) do return
		defer db.close(&store)
		sqlite_chronicle_processing_seed(&store, n)
		for kind in Chronicle_Processing_Case {
			if !sqlite_chronicle_processing_sample(t, &store, kind, n) do return
		}
	}
}

// One published receipt and link per processed input. All but the last receipt
// belong to note 1; note 2 isolates fixed-fanout deletion in the same shard.
sqlite_chronicle_processing_seed :: proc(store: ^db.Store, n: int) {
	assert(db.begin(store) == sql.OK)
	assert(db.configure_chronicle(store, {CHRONICLE_PROCESSING_WORKSPACE}) == sql.OK)
	assert(sql.exec(store.db, "CREATE TEMP TABLE bench_processing_ids(id BLOB PRIMARY KEY, note BLOB) WITHOUT ROWID", nil, nil, nil) == sql.OK)
	s: ^sql.Statement
	assert(sql.prepare_v2(store.db, "INSERT INTO bench_processing_ids VALUES(?1,?2)", -1, &s, nil) == sql.OK)
	for i in 0 ..< n + CHRONICLE_PROCESSING_LIVE {
		assert(sql.bind_id(s, 1, CHRONICLE_PROCESSING_FIRST - u64(n) + u64(i)) == sql.OK)
		assert(sql.bind_id(s, 2, i == n - 1 ? u64(2) : u64(1)) == sql.OK)
		assert(sql.step(s) == sql.DONE && sql.reset(s) == sql.OK)
	}
	assert(sql.finalize(s) == sql.OK)
	assert(
		sql.exec(
			store.db,
			`INSERT INTO chronicle_inputs
 (workspace,source_id,note_id,epoch,captured_at,expires_at,actor_id,actor_name,operation,
 before_present,after_present,before_version,after_version,before_bytes,after_bytes,before_hash,after_hash,state,reason)
 SELECT x'73657276696365',id,note,1,1,2,x'',x'',1,0,1,0,1,0,9,x'',zeroblob(32),1,x''
 FROM bench_processing_ids WHERE id<x'0000000000100000';
 INSERT INTO chronicle_jobs
 (workspace,generation,note_id,epoch,owner,consumer,lease_until,state,source_key,summary,created_at,first_at,last_at,publication_generation)
 SELECT workspace,source_id,note_id,epoch,x'776f726b6572',x'62656e6368',2,1,CAST(zeroblob(24)||source_id AS BLOB),
 x'726573756c74',1,1,1,source_id FROM chronicle_inputs;
 INSERT INTO chronicle_job_inputs SELECT j.workspace,j.generation,0,i.source_id,i.before_hash,i.after_hash
 FROM chronicle_jobs j JOIN chronicle_inputs i ON i.workspace=j.workspace AND i.source_id=j.generation;
 INSERT INTO history_sequences VALUES(x'73657276696365',x'00000000000fffff');`,
			nil,
			nil,
			nil,
		) ==
		sql.OK,
	)
	assert(db.commit(store) == sql.OK)
}

sqlite_chronicle_processing_reset :: proc(store: ^db.Store, kind: Chronicle_Processing_Case) {
	assert(db.begin(store) == sql.OK)
	assert(
		sql.exec(
			store.db,
			`DELETE FROM chronicle_jobs WHERE workspace=x'73657276696365' AND generation>=x'0000000000100000';
 DELETE FROM chronicle_inputs WHERE workspace=x'73657276696365' AND source_id>=x'0000000000100000';
 DELETE FROM chronicle_gaps WHERE workspace=x'73657276696365' AND first_source>=x'0000000000100000';
 DELETE FROM chronicle_budgets;
 DELETE FROM chronicle_deletions;
 UPDATE chronicle_workspaces SET claim_generation=x'00000000000fffff',publication_generation=x'00000000000fffff';
 UPDATE history_sequences SET high_water=x'00000000000fffff';`,
			nil,
			nil,
			nil,
		) ==
		sql.OK,
	)
	if kind == .capture_note_create {
		assert(
			sql.exec(
				store.db,
				`DELETE FROM assets;
 DELETE FROM history;
 UPDATE sequences SET high_water=zeroblob(8) WHERE domain='asset';`,
				nil,
				nil,
				nil,
			) ==
			sql.OK,
		)
	} else {
		note := kind == .delete_fixed ? u64(2) : u64(1)
		assert(
			nrc.sqlite_chronicle_execute(
				store,
				`INSERT INTO chronicle_inputs
 (workspace,source_id,note_id,epoch,captured_at,expires_at,actor_id,actor_name,operation,
 before_present,after_present,before_version,after_version,before_bytes,after_bytes,before_hash,after_hash,state,reason)
 SELECT ?1,id,?2,1,1,9223372036854775807,x'',x'',1,0,1,0,1,0,9,x'',zeroblob(32),0,x''
 FROM bench_processing_ids WHERE id>=x'0000000000100000'`,
				CHRONICLE_PROCESSING_WORKSPACE,
				{note},
			) ==
			sql.OK,
		)
		assert(
			sql.exec(
				store.db,
				`INSERT INTO chronicle_raw
 (workspace,source_id,before_title,before_format,before_body,after_title,after_format,after_body)
 SELECT workspace,source_id,x'',x'',x'',x'42656e6368',x'6d61726b646f776e',x'54657874'
 FROM chronicle_inputs WHERE workspace=x'73657276696365' AND source_id>=x'0000000000100000';
 UPDATE history_sequences SET high_water=x'000000000010000b';`,
				nil,
				nil,
				nil,
			) ==
			sql.OK,
		)
	}
	assert(db.commit(store) == sql.OK)
}

sqlite_chronicle_processing_dispatch :: proc(store: ^db.Store, request: ^db.Request, output: ^db.Command_Output) -> c.int {
	rc := db.begin(store)
	if rc != sql.OK do return rc
	rc = nrc.sqlite_execute_command(store, request, output)
	if rc == sql.OK do rc = db.commit(store)
	if rc != sql.OK do db.rollback(store)
	return rc
}

sqlite_chronicle_processing_result :: proc(t: ^testing.T, output: ^db.Command_Output, status: string) -> (r: nrc.SQLite_Chronicle_Response, ok: bool) {
	if !testing.expect_value(t, output.count, 1) do return
	frame := output.frames[0].payload
	if !testing.expect(t, len(frame) > 6 && pr.get_opcode(frame) == .S_Chronicle) do return
	if !testing.expect(t, json.unmarshal(frame[6:], &r) == nil) do return
	ok = testing.expect_value(t, r.status, status)
	return
}

sqlite_chronicle_processing_sources :: proc(sources: []string, offset: int) -> bool {
	if len(sources) != CHRONICLE_PROCESSING_PAGE do return false
	for source, i in sources {
		id, valid := strconv.parse_u64(source)
		if !valid || id != CHRONICLE_PROCESSING_FIRST + u64(offset + i) do return false
	}
	return true
}

sqlite_chronicle_processing_commit_request :: proc(job: pr.Chronicle_Request) -> pr.Chronicle_Request {
	q := job
	q.op = "commit"; q.outcome = "result"; q.summary = CHRONICLE_PROCESSING_SUMMARY
	q.model = "benchmark"; q.prompt_version = "p1"; q.schema_version = "s1"
	q.input_tokens = 64; q.output_tokens = 30
	return q
}

// A real command establishes each lease/reservation. Only fixture aging is SQL
// so expiry does not depend on sleeps or on the wall clock crossing a boundary.
sqlite_chronicle_processing_prepare :: proc(t: ^testing.T, store: ^db.Store, kind: Chronicle_Processing_Case) -> (q: pr.Chronicle_Request, ok: bool) {
	sqlite_chronicle_processing_reset(store, kind)
	base := pr.Chronicle_Request {
		op       = "claim",
		consumer = pr.CHRONICLE_CONSUMER_VERSION,
		limit    = CHRONICLE_PROCESSING_PAGE,
	}
	#partial switch kind {
	case .list_first, .list_continuation:
		base.op = "list"
		if kind == .list_continuation do base.cursor = "1048579"
		return base, true
	case .claim_fresh, .capture_note_create:
		return base, true
	case .delete_fixed, .delete_note_fanout:
		return {op = "delete", note_id = kind == .delete_fixed ? "2" : "1"}, true
	case:
	}
	claim, rc := nrc.sqlite_chronicle_service_call(t, store, base)
	if !testing.expect(t, rc == sql.OK && claim.status == "claimed" && sqlite_chronicle_processing_sources(claim.sources, 0)) do return
	q = {
		op         = "chunk",
		consumer   = base.consumer,
		epoch      = claim.epoch,
		generation = claim.generation,
		sources    = claim.sources,
	}
	#partial switch kind {
	case .list_active_claim, .claim_skip_active, .claim_reap_expired:
		if kind == .claim_reap_expired {
			assert(
				sql.exec(
					store.db,
					"UPDATE chronicle_jobs SET lease_until=2 WHERE workspace=x'73657276696365' AND generation=x'0000000000100000'",
					nil,
					nil,
					nil,
				) ==
				sql.OK,
			)
		}
		if kind == .list_active_claim do base.op = "list"
		return base, true
	case .chunk, .chunk_expired_source:
		if kind == .chunk_expired_source do sqlite_chronicle_processing_expire_head(store)
		q.cursor = q.sources[0]; q.field = 5; q.length = 4
		return q, true
	case .cleanup_ttl_publish:
		// Complete the second job while the head is unresolved, then let TTL
		// cleanup compact the first four sources and publish the staged result.
		later, later_rc := nrc.sqlite_chronicle_service_call(t, store, base)
		if !testing.expect(t, later_rc == sql.OK && later.status == "claimed" && sqlite_chronicle_processing_sources(later.sources, CHRONICLE_PROCESSING_PAGE)) do return
		q.epoch = later.epoch; q.generation = later.generation; q.sources = later.sources
	case:
	}
	q.op = "reserve"; q.input_tokens = 128; q.output_tokens = 1000
	if kind == .reserve do return q, true
	reserved, reserve_rc := nrc.sqlite_chronicle_service_call(t, store, q)
	if !testing.expect(t, reserve_rc == sql.OK && reserved.status == "reserved") do return
	#partial switch kind {
	case .status_parked, .requeue_parked:
		q.op = "retry"; q.reason = "permanent"
		parked, park_rc := nrc.sqlite_chronicle_service_call(t, store, q)
		if !testing.expect(t, park_rc == sql.OK && parked.status == "parked") do return
		if kind == .status_parked do return {op = "status"}, true
		return {op = "requeue", sources = q.sources[:1]}, true
	case .retry_reserved:
		q.op = "retry"; q.reason = "timeout"
		q.input_tokens = 64; q.output_tokens = 30
		return q, true
	case .commit_publish:
		return sqlite_chronicle_processing_commit_request(q), true
	case .cleanup_ttl_publish:
		staged, stage_rc := nrc.sqlite_chronicle_service_call(t, store, sqlite_chronicle_processing_commit_request(q))
		if !testing.expect(t, stage_rc == sql.OK && staged.status == "staged") do return
		sqlite_chronicle_processing_expire_head(store)
		return q, true
	case:
		unreachable()
	}
}

sqlite_chronicle_processing_expire_head :: proc(store: ^db.Store) {
	assert(
		sql.exec(
			store.db,
			`UPDATE chronicle_inputs SET expires_at=2
 WHERE workspace=x'73657276696365' AND source_id BETWEEN x'0000000000100000' AND x'0000000000100003'`,
			nil,
			nil,
			nil,
		) ==
		sql.OK,
	)
}

sqlite_chronicle_processing_check :: proc(t: ^testing.T, store: ^db.Store, query: cstring, values: []nrc.SQLite_Projection_Value = nil) -> bool {
	s, rc := nrc.sqlite_chronicle_statement(store, query, CHRONICLE_PROCESSING_WORKSPACE, values)
	if !testing.expect_value(t, rc, sql.OK) do return false
	defer sql.finalize(s)
	return testing.expect_value(t, sql.step(s), sql.ROW) && testing.expect(t, sql.column_int64(s, 0) == 1, string(query))
}

sqlite_chronicle_processing_sample :: proc(t: ^testing.T, store: ^db.Store, kind: Chronicle_Processing_Case, n: int) -> bool {
	// Reuse stable read fixtures. For writes, restore/prepare one operation
	// outside each timed interval. One excluded warmup per case; accumulate
	// intervals to ~600 ms without timing fixture or validation work.
	stable :=
		kind == .list_first ||
		kind == .list_continuation ||
		kind == .list_active_claim ||
		kind == .chunk ||
		kind == .chunk_expired_source ||
		kind == .status_parked
	delete_count := kind == .delete_fixed ? 1 : (kind == .delete_note_fanout ? n - 1 : 0)
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return false
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	stable_q: pr.Chronicle_Request
	if stable {
		ok: bool
		stable_q, ok = sqlite_chronicle_processing_prepare(t, store, kind)
		if !ok do return false
	}
	initial_pending := kind == .capture_note_create ? 0 : (kind == .cleanup_ttl_publish ? 8 : CHRONICLE_PROCESSING_LIVE)
	elapsed: i64
	rounds := 0
	for i in 0 ..< max(int) {
		trial: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&trial) == nil) do return false
		defer virtual.arena_destroy(&trial)
		context.allocator = virtual.arena_allocator(&trial)
		q := stable_q
		if !stable {
			ok: bool
			q, ok = sqlite_chronicle_processing_prepare(t, store, kind)
			if !ok do return false
		}
		duration, ok := sqlite_chronicle_processing_once(t, store, kind, q, delete_count)
		if !ok do return false
		if i == 0 do continue
		elapsed += max(duration, 1)
		rounds += 1
		if elapsed >= 600_000_000 do break
	}
	fmt.printf("CHRONICLE_PROCESSING,%v,%d,%d,%d,%d,warm,WAL/FULL,%d,%d\n", kind, n, n, initial_pending, delete_count, rounds, elapsed)
	return true
}

sqlite_chronicle_processing_once :: proc(
	t: ^testing.T,
	store: ^db.Store,
	kind: Chronicle_Processing_Case,
	q: pr.Chronicle_Request,
	delete_count: int,
) -> (
	elapsed: i64,
	ok: bool,
) {
	if kind == .cleanup_ttl_publish {
		now := nrc.nrc_time_unix_nanos()
		start := clock.now_monotonic()
		rc := db.cleanup_chronicle(store, now)
		elapsed = i64(time.diff(start, clock.now_monotonic()))
		ok =
			testing.expect_value(t, rc, sql.OK) &&
			sqlite_chronicle_processing_check(
				t,
				store,
				`SELECT pending_inputs=4 AND raw_bytes=68
 AND (SELECT count(*) FROM chronicle_gaps WHERE workspace=?1 AND first_source=x'0000000000100000'
      AND last_source=x'0000000000100003' AND input_count=4 AND reason=x'74746c')=1
 AND (SELECT count(*) FROM chronicle_jobs WHERE workspace=?1 AND generation=x'0000000000100001'
      AND state=1 AND publication_generation=x'0000000000100000')=1 FROM chronicle_workspaces WHERE workspace=?1`,
			)
		return
	}
	wire: [8192]byte
	length: int
	request := db.Request {
		workspace = CHRONICLE_PROCESSING_WORKSPACE,
		subject   = "worker",
		actor     = "bench",
	}
	if kind == .capture_note_create {
		request.opcode = .C_CreateAsset
		request.timestamp = nrc.nrc_time_unix_nanos()
		length = pr.serializeCreateAssetRequest(
			{asset_type = .Note, preview = transmute([]byte)string(`{"title":"Bench"}`), payload = transmute([]byte)string("Text"), payload_raw_len = 4},
			wire[:],
		)
	} else {
		request.opcode = .C_Chronicle
		request.chronicle_access = pr.CHRONICLE_ACCESS_SERVICE | pr.CHRONICLE_ACCESS_DELETE | pr.CHRONICLE_ACCESS_READ
		length = pr.serializeChronicleRequest(q, 73, wire[:])
	}
	if !testing.expect(t, length > 2) do return
	request.body = wire[2:length]
	output := db.Command_Output {
		limit = 131072,
	}; defer db.destroy_command_output(&output)
	start := clock.now_monotonic()
	rc := sqlite_chronicle_processing_dispatch(store, &request, &output)
	elapsed = i64(time.diff(start, clock.now_monotonic()))
	if !testing.expect_value(t, rc, sql.OK) do return
	if kind == .capture_note_create {
		ok =
			testing.expect(t, output.count >= 1 && pr.get_opcode(output.frames[0].payload) == .S_AssetCreated) &&
			sqlite_chronicle_processing_check(
				t,
				store,
				`SELECT pending_inputs=1 AND raw_bytes=17 AND EXISTS(
 SELECT 1 FROM chronicle_inputs i JOIN chronicle_raw r USING(workspace,source_id)
 JOIN assets a ON a.workspace=i.workspace AND a.id=i.note_id JOIN history h ON h.workspace=i.workspace AND h.id=i.source_id
 WHERE i.workspace=?1 AND i.source_id=x'0000000000100000' AND i.state=0 AND i.operation=1 AND i.after_version=a.updated_at
 AND length(i.after_hash)=32 AND r.after_title=x'42656e6368' AND r.after_body=x'54657874')
 FROM chronicle_workspaces WHERE workspace=?1`,
			)
		return
	}
	ok = sqlite_chronicle_processing_validate(t, store, kind, &output, delete_count)
	return
}

sqlite_chronicle_processing_validate :: proc(
	t: ^testing.T,
	store: ^db.Store,
	kind: Chronicle_Processing_Case,
	output: ^db.Command_Output,
	delete_count: int,
) -> bool {
	#partial switch kind {
	case .status_parked:
		r, ok := sqlite_chronicle_processing_result(t, output, "ok")
		return ok && testing.expect(t, r.failed == 4 && sqlite_chronicle_processing_sources(r.sources, 0))
	case .requeue_parked:
		r, ok := sqlite_chronicle_processing_result(t, output, "requeued")
		return(
			ok &&
			testing.expect(t, len(r.sources) == 1 && r.sources[0] == "1048576") &&
			sqlite_chronicle_processing_check(
				t,
				store,
				`SELECT count(*)=4 AND sum(retry_at=expires_at)=3 AND sum(attempts)=4
 FROM chronicle_inputs WHERE workspace=?1 AND state=0 AND source_id BETWEEN x'0000000000100000' AND x'0000000000100003'`,
			) \
		)
	case .list_first, .list_continuation, .list_active_claim:
		r, ok := sqlite_chronicle_processing_result(t, output, "ok")
		if !ok || !testing.expect(t, len(r.inputs) == CHRONICLE_PROCESSING_PAGE && r.more) do return false
		offset := kind == .list_first ? 0 : CHRONICLE_PROCESSING_PAGE
		for row, i in r.inputs {
			id, valid := strconv.parse_u64(row.source_id)
			if !testing.expect(t, valid && id == CHRONICLE_PROCESSING_FIRST + u64(offset + i) && row.note_id == "1" && row.lengths[5] == 4) do return false
		}
		return testing.expect_value(t, r.cursor, r.inputs[len(r.inputs) - 1].source_id)
	case .claim_fresh, .claim_skip_active, .claim_reap_expired:
		r, ok := sqlite_chronicle_processing_result(t, output, "claimed")
		offset := kind == .claim_skip_active ? CHRONICLE_PROCESSING_PAGE : 0
		generation := CHRONICLE_PROCESSING_FIRST + u64(kind != .claim_fresh)
		return(
			ok &&
			testing.expect(t, r.generation == (kind == .claim_fresh ? "1048576" : "1048577") && sqlite_chronicle_processing_sources(r.sources, offset)) &&
			sqlite_chronicle_processing_check(
				t,
				store,
				`SELECT claim_generation=?2 AND
 (SELECT count(*) FROM chronicle_jobs WHERE workspace=?1 AND state=0)=?3 AND
 (SELECT count(*) FROM chronicle_job_inputs WHERE workspace=?1 AND generation=?2)=4
 FROM chronicle_workspaces WHERE workspace=?1`,
				{generation, i64(kind == .claim_skip_active ? 2 : 1)},
			) \
		)
	case .chunk, .chunk_expired_source:
		live := kind == .chunk
		r, ok := sqlite_chronicle_processing_result(t, output, live ? "ok" : "expired")
		return ok && testing.expect_value(t, r.chunk, live ? "VGV4dA==" : "")
	case .reserve:
		_, ok := sqlite_chronicle_processing_result(t, output, "reserved")
		return(
			ok &&
			sqlite_chronicle_processing_check(
				t,
				store,
				`SELECT calls=1 AND input_tokens=128 AND output_tokens=1000
 AND (SELECT reserved FROM chronicle_jobs WHERE workspace=?1 AND generation=x'0000000000100000')=1
 AND (SELECT count(*) FROM chronicle_inputs WHERE workspace=?1 AND source_id>=x'0000000000100000' AND attempts=1 AND retry_at>0)=4
 FROM chronicle_budgets WHERE workspace=?1`,
			) \
		)
	case .commit_publish:
		r, ok := sqlite_chronicle_processing_result(t, output, "committed")
		return(
			ok &&
			testing.expect_value(t, r.summary, CHRONICLE_PROCESSING_SUMMARY) &&
			sqlite_chronicle_processing_check(
				t,
				store,
				`SELECT pending_inputs=8 AND raw_bytes=136
 AND EXISTS(SELECT 1 FROM chronicle_jobs WHERE workspace=?1 AND generation=x'0000000000100000' AND state=1 AND publication_generation=generation)
 AND (SELECT count(*) FROM chronicle_inputs WHERE workspace=?1 AND source_id>=x'0000000000100000' AND state=1)=4
 AND EXISTS(SELECT 1 FROM chronicle_budgets WHERE workspace=?1 AND calls=1 AND input_tokens=64 AND output_tokens=30)
 FROM chronicle_workspaces WHERE workspace=?1`,
			) \
		)
	case .retry_reserved:
		_, ok := sqlite_chronicle_processing_result(t, output, "released")
		return(
			ok &&
			sqlite_chronicle_processing_check(
				t,
				store,
				`SELECT calls=1 AND input_tokens=64 AND output_tokens=30
 AND NOT EXISTS(SELECT 1 FROM chronicle_jobs WHERE workspace=?1 AND generation=x'0000000000100000')
 AND NOT EXISTS(SELECT 1 FROM chronicle_job_inputs WHERE workspace=?1 AND generation=x'0000000000100000')
 AND (SELECT count(*) FROM chronicle_inputs WHERE workspace=?1 AND source_id>=x'0000000000100000' AND state=0 AND attempts=1 AND retry_at>0)=4
 FROM chronicle_budgets WHERE workspace=?1`,
			) \
		)
	case .delete_fixed, .delete_note_fanout:
		r, ok := sqlite_chronicle_processing_result(t, output, "deleted")
		note := kind == .delete_fixed ? u64(2) : u64(1)
		if !ok ||
		   !testing.expect_value(t, r.deleted_through, "1048587") ||
		   !sqlite_chronicle_processing_check(
				   t,
				   store,
				   `SELECT pending_inputs=0 AND raw_bytes=0
 AND (SELECT count(*) FROM chronicle_jobs WHERE workspace=?1 AND note_id=?2 AND state=3 AND length(summary)=0)=?3
 AND EXISTS(SELECT 1 FROM chronicle_deletions WHERE workspace=?1 AND note_id=?2 AND through_source=x'000000000010000b')
 FROM chronicle_workspaces WHERE workspace=?1`,
				   {note, i64(delete_count)},
			   ) {
			return false
		}
		// Restore only these synthetic historical receipts. Never include reset
		// work in the sample or accidentally benchmark an already-deleted note.
		return testing.expect_value(
			t,
			nrc.sqlite_chronicle_execute(
				store,
				`UPDATE chronicle_jobs SET state=1,summary=x'726573756c74'
 WHERE workspace=?1 AND note_id=?2 AND state=3`,
				CHRONICLE_PROCESSING_WORKSPACE,
				{note},
			),
			sql.OK,
		)
	}
	unreachable()
}
