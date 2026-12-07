package sqlite_bench

import nrc "../.."

import "../../clock"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import pr "../../protocol"
import sql "../../sqlite"
import db "../../workspace_db"

MAINTENANCE_BENCH_WORKSPACE :: "monitor-maintenance-bench"
MAINTENANCE_BENCH_SEEN :: 101
MAINTENANCE_BENCH_STALE_AFTER :: 3 * 10 + 2
MAINTENANCE_BENCH_DUE :: MAINTENANCE_BENCH_SEEN + MAINTENANCE_BENCH_STALE_AFTER
MAINTENANCE_BENCH_TAIL :: 16
MAINTENANCE_BENCH_RELEVANT :: nrc.MONITOR_MAINTENANCE_BATCH + MAINTENANCE_BENCH_TAIL
MAINTENANCE_BENCH_TARGET_NS :: 600_000_000

// Warm, file-backed WAL/FULL, with the normal store cache and checkpoints.
// Time only the writer transaction and production dispatcher; exclude fixture
// preparation, checks on the reader, and the executor queue and worker timer.
@(test)
benchmark_sqlite_monitoring_maintenance :: proc(t: ^testing.T) {
	enabled := os.get_env("BENCH_SQLITE_MONITORING_MAINTENANCE", context.allocator)
	defer delete(enabled)
	if enabled != "1" do return
	base := os.get_env("BENCH_SQLITE_DIR", context.allocator)
	defer delete(base)
	fmt.eprintln("SQLite monitoring maintenance: warm cache, WAL/FULL, one transaction per operation")
	fmt.println("suite,case,instances,rounds,elapsed_ns")
	for n in ([3]int{1_000, 10_000, 100_000}) {
		dir, err := os.make_directory_temp(base, "nrc-monitor-maintenance-bench-*", context.allocator)
		if !testing.expect(t, err == nil) do return
		defer {os.remove_all(dir); delete(dir)}
		name := fmt.aprintf("%s/shard.sqlite3", dir)
		defer delete(name)
		path := strings.clone_to_cstring(name)
		defer delete(path)
		writer, rc := db.open(path, create = true)
		if !testing.expect_value(t, rc, sql.OK) do return
		defer db.close(&writer)
		reader, read_rc := db.open(path, read_only = true)
		if !testing.expect_value(t, read_rc, sql.OK) do return
		defer db.close(&reader)
		if !sqlite_maintenance_bench_scalar(t, &writer, "SELECT journal_mode = 'wal' FROM pragma_journal_mode", 1) ||
		   !sqlite_maintenance_bench_scalar(t, &writer, "PRAGMA synchronous", 2) {
			return
		}
		if !sqlite_maintenance_bench_seed(t, &writer, n) || !sqlite_maintenance_bench_scalar(t, &reader, "SELECT count(*) FROM monitor_instances", i64(n)) {
			return
		}

		floor, split := u64(n - MAINTENANCE_BENCH_RELEVANT), u64(n - MAINTENANCE_BENCH_TAIL)
		state: ^sql.Statement
		if !testing.expect_value(
			t,
			sql.prepare_v2(
				reader.db,
				`SELECT count(*), count(CASE WHEN freshness=3 AND failures=0 AND recoveries=0 THEN 1 END),
			 count(CASE WHEN freshness=1 AND failures=1 AND recoveries=0 THEN 1 END)
			 FROM monitor_instances WHERE workspace=?1 AND id>?2 AND id<=?3`,
				-1,
				&state,
				nil,
			),
			sql.OK,
		) {
			return
		}
		defer sql.finalize(state)
		if !testing.expect_value(t, sql.bind_bytes(state, 1, transmute([]byte)string(MAINTENANCE_BENCH_WORKSPACE)), sql.OK) do return
		if !sqlite_maintenance_bench_read_state(t, state, floor, u64(n), MAINTENANCE_BENCH_RELEVANT) do return
		idle := db.Request {
			operation = .Monitor_Maintenance,
			timestamp = MAINTENANCE_BENCH_DUE,
		}
		if !sqlite_maintenance_bench_no_writes(t, &writer, n, "idle_empty_index", idle, 0, 0) do return

		// Restore only the two tail pages outside timing. The synthetic reset
		// restores the initial evaluation's exact state without changing IDs,
		// receipts, or the cache footprint from one sample to the next.
		rearm: ^sql.Statement
		if !testing.expect_value(
			t,
			sql.prepare_v2(
				writer.db,
				"UPDATE monitor_instances SET freshness=1,failures=1 WHERE workspace=?1 AND id>?2 AND freshness=3 AND failures=0 AND recoveries=0",
				-1,
				&rearm,
				nil,
			),
			sql.OK,
		) {
			return
		}
		defer sql.finalize(rearm)
		if !testing.expect_value(t, sql.bind_bytes(rearm, 1, transmute([]byte)string(MAINTENANCE_BENCH_WORKSPACE)), sql.OK) ||
		   !testing.expect_value(t, sql.bind_id(rearm, 2, floor), sql.OK) ||
		   !sqlite_maintenance_bench_rearm(t, &writer, rearm) {
			return
		}
		fresh := db.Request {
			operation = .Monitor_Maintenance,
			timestamp = MAINTENANCE_BENCH_DUE - 1,
		}
		if !sqlite_maintenance_bench_no_writes(t, &writer, n, "full_page_not_due", fresh, split, u64(n)) ||
		   !sqlite_maintenance_bench_read_state(t, state, floor, u64(n), 0) {
			return
		}

		full_ns, tail_ns: i64
		full_rounds, tail_rounds: int
		due := idle
		for sweep := 0; full_ns < MAINTENANCE_BENCH_TARGET_NS || tail_ns < MAINTENANCE_BENCH_TARGET_NS; sweep += 1 {
			if sweep > 0 && !sqlite_maintenance_bench_rearm(t, &writer, rearm) do return
			elapsed, cursor, through, ok := sqlite_maintenance_bench_batch(t, &writer, due, split, u64(n))
			if !ok ||
			   !sqlite_maintenance_bench_read_state(t, state, floor, split, nrc.MONITOR_MAINTENANCE_BATCH) ||
			   !sqlite_maintenance_bench_read_state(t, state, split, u64(n), 0) {
				return
			}
			next := db.Request {
				operation       = .Monitor_Maintenance,
				timestamp       = due.timestamp,
				monitor_cursor  = cursor,
				monitor_through = through,
			}
			continued_ns, _, _, continued := sqlite_maintenance_bench_batch(t, &writer, next, 0, 0)
			if !continued || !sqlite_maintenance_bench_read_state(t, state, split, u64(n), MAINTENANCE_BENCH_TAIL) do return
			// Discard the first sweep as warmup, and cap both cases independently.
			if sweep == 0 do continue
			if full_ns < MAINTENANCE_BENCH_TARGET_NS {full_rounds += 1; full_ns += elapsed}
			if tail_ns < MAINTENANCE_BENCH_TARGET_NS {tail_rounds += 1; tail_ns += continued_ns}
		}
		fmt.printf("SQLITE_MONITORING_MAINTENANCE,due_full_commit,%d,%d,%d\n", n, full_rounds, full_ns)
		fmt.printf("SQLITE_MONITORING_MAINTENANCE,due_tail_commit,%d,%d,%d\n", n, tail_rounds, tail_ns)
	}
}

sqlite_maintenance_bench_seed :: proc(t: ^testing.T, store: ^db.Store, n: int) -> bool {
	preview := `{"version":1,"name":"Maintenance fixture","evaluator":"checker","enabled":true,"interval_ns":10,"timeout_ns":2,"failures":5,"recoveries":5,"missing":3}`
	payload := `{"kind":"tcp"}`
	asset := pr.Asset {
		asset_id        = 1,
		asset_type      = .Monitor,
		created_at      = 100,
		updated_at      = 100,
		preview         = transmute([]byte)preview,
		payload         = transmute([]byte)payload,
		payload_raw_len = u32(len(payload)),
	}
	if !testing.expect_value(t, db.begin(store), sql.OK) do return false
	defer if sql.get_autocommit(store.db) == 0 do db.rollback(store)
	if !testing.expect_value(t, nrc.sqlite_put_asset(store, MAINTENANCE_BENCH_WORKSPACE, &asset, true), sql.OK) do return false
	for base := 0; base < n; base += 512 {
		inputs: [512]db.Monitor_Evaluation
		outputs: [512]db.Monitor_Application
		count := min(len(inputs), n - base)
		defer for i in 0 ..< count do delete(inputs[i].identity)
		for i in 0 ..< count {
			inputs[i] = {1, fmt.aprintf("probe-%06d", base + i + 1), {5, 5, 3, MAINTENANCE_BENCH_STALE_AFTER}, {1, MAINTENANCE_BENCH_SEEN, .Failing, 7.25}}
		}
		if !testing.expect_value(t, db.apply_monitor_evaluations(store, MAINTENANCE_BENCH_WORKSPACE, inputs[:count], outputs[:count]), sql.OK) do return false
		for result, i in outputs[:count] {
			if !testing.expect(t, result.instance_id == u64(base + i + 1) && !result.replayed) do return false
		}
	}
	// Model historical instances already aged by maintenance; no timing here.
	if !testing.expect_value(t, sql.exec(store.db, "UPDATE monitor_instances SET freshness=3,failures=0,recoveries=0", nil, nil, nil), sql.OK) do return false
	return testing.expect_value(t, db.commit(store), sql.OK)
}

sqlite_maintenance_bench_scalar :: proc(t: ^testing.T, store: ^db.Store, query: cstring, expected: i64) -> bool {
	s: ^sql.Statement
	if !testing.expect_value(t, sql.prepare_v2(store.db, query, -1, &s, nil), sql.OK) do return false
	defer sql.finalize(s)
	return testing.expect_value(t, sql.step(s), sql.ROW) && testing.expect_value(t, sql.column_int64(s, 0), expected)
}

sqlite_maintenance_bench_read_state :: proc(t: ^testing.T, s: ^sql.Statement, after, through: u64, stale: int) -> bool {
	defer sql.reset(s)
	return(
		testing.expect_value(t, sql.bind_id(s, 2, after), sql.OK) &&
		testing.expect_value(t, sql.bind_id(s, 3, through), sql.OK) &&
		testing.expect_value(t, sql.step(s), sql.ROW) &&
		testing.expect_value(t, sql.column_int64(s, 0), i64(through - after)) &&
		testing.expect_value(t, sql.column_int64(s, 1), i64(stale)) &&
		testing.expect_value(t, sql.column_int64(s, 2), i64(through - after) - i64(stale)) \
	)
}

sqlite_maintenance_bench_rearm :: proc(t: ^testing.T, writer: ^db.Store, s: ^sql.Statement) -> bool {
	if !testing.expect_value(t, db.begin(writer), sql.OK) do return false
	defer if sql.get_autocommit(writer.db) == 0 do db.rollback(writer)
	rc := sql.step(s)
	reset_rc := sql.reset(s)
	return(
		testing.expect_value(t, rc, sql.DONE) &&
		testing.expect_value(t, reset_rc, sql.OK) &&
		sqlite_maintenance_bench_scalar(t, writer, "SELECT changes()", MAINTENANCE_BENCH_RELEVANT) &&
		testing.expect_value(t, db.commit(writer), sql.OK) \
	)
}

sqlite_maintenance_bench_execute :: proc(writer: ^db.Store, request: ^db.Request, output: ^db.Command_Output) -> c.int {
	if rc := db.begin(writer); rc != sql.OK do return rc
	rc := nrc.sqlite_execute_task_command(writer, request, output)
	if rc == sql.OK do rc = db.commit(writer)
	if rc != sql.OK && sql.get_autocommit(writer.db) == 0 do db.rollback(writer)
	return rc
}

sqlite_maintenance_bench_batch :: proc(
	t: ^testing.T,
	writer: ^db.Store,
	request: db.Request,
	expected_cursor, expected_through: u64,
) -> (
	elapsed: i64,
	cursor, through: u64,
	ok: bool,
) {
	r := request
	output: db.Command_Output
	defer db.destroy_command_output(&output)
	start := clock.now_monotonic()
	rc := sqlite_maintenance_bench_execute(writer, &r, &output)
	elapsed = max(1, i64(time.diff(start, clock.now_monotonic())))
	cursor, through = output.monitor_cursor, output.monitor_through
	ok =
		testing.expect_value(t, rc, sql.OK) &&
		testing.expect_value(t, output.count, 0) &&
		testing.expect_value(t, cursor, expected_cursor) &&
		testing.expect_value(t, through, expected_through)
	return
}

sqlite_maintenance_bench_no_writes :: proc(t: ^testing.T, writer: ^db.Store, n: int, label: string, request: db.Request, cursor, through: u64) -> bool {
	_, _, _, warm := sqlite_maintenance_bench_batch(t, writer, request, cursor, through)
	if !warm do return false
	// Detect writes even if the final logical state is the same. The check is
	// outside timing and uses the same writer connection as the workload.
	changes: ^sql.Statement
	if !testing.expect_value(t, sql.prepare_v2(writer.db, "SELECT total_changes()", -1, &changes, nil), sql.OK) do return false
	defer sql.finalize(changes)
	if !testing.expect_value(t, sql.step(changes), sql.ROW) do return false
	before := sql.column_int64(changes, 0)
	if !testing.expect_value(t, sql.reset(changes), sql.OK) do return false
	rounds: int
	elapsed: i64
	for elapsed < MAINTENANCE_BENCH_TARGET_NS {
		// Time blocks to amortize stopwatch overhead on the empty-index case.
		r := request
		accepted := 0
		start := clock.now_monotonic()
		for _ in 0 ..< 64 {
			output: db.Command_Output
			rc := sqlite_maintenance_bench_execute(writer, &r, &output)
			if rc == sql.OK && output.count == 0 && output.monitor_cursor == cursor && output.monitor_through == through do accepted += 1
			db.destroy_command_output(&output)
		}
		elapsed += max(1, i64(time.diff(start, clock.now_monotonic())))
		if !testing.expect_value(t, accepted, 64) do return false
		rounds += 64
	}
	if !testing.expect_value(t, sql.step(changes), sql.ROW) || !testing.expect_value(t, sql.column_int64(changes, 0), before) {
		return false
	}
	fmt.printf("SQLITE_MONITORING_MAINTENANCE,%s,%d,%d,%d\n", label, n, rounds, elapsed)
	return true
}
