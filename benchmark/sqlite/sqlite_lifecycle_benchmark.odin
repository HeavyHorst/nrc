package sqlite_bench

import nrc "../.."

import "../../clock"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:testing"
import "core:time"
import pr "../../protocol"
import sql "../../sqlite"
import db "../../workspace_db"

@(test)
benchmark_sqlite_chronicle_startup :: proc(t: ^testing.T) {
	enabled := os.get_env("BENCH_SQLITE_LIFECYCLE", context.allocator); defer delete(enabled)
	if enabled != "1" do return
	base := os.get_env("BENCH_SQLITE_DIR", context.allocator); defer delete(base)
	// Run this benchmark with one test thread: it drives production startup's
	// process-wide environment input. Restore it even when a check fails.
	key := "NRC_CHRONICLE_WORKSPACES"
	previous, existed := os.lookup_env(key, context.allocator); defer delete(previous)
	defer if existed {assert(os.set_env(key, previous) == nil)} else {_ = os.unset_env(key)}
	fmt.println("suite,case,shards,configured_workspaces,stored_workspaces,cache,rounds,elapsed_ns")
	for n in ([?]int{16, 256, 4096}) {
		dir, err := os.make_directory_temp(base, "nrc-sqlite-startup-*", context.allocator); if !testing.expect(t, err == nil) do return
		defer {os.remove_all(dir); delete(dir)}
		lock, ok := nrc.sqlite_storage_layout_gate(dir, 1)
		if !testing.expect(t, ok) do return
		defer nrc.release_data_directory_lock(&lock)
		generation := nrc.FRESH_STORAGE_LAYOUT_GENERATION
		lists: [2]string
		defer for text in lists do delete(text)
		counts: [2][nrc.LOGICAL_SHARD_COUNT]int
		for side in 0 ..< 2 {
			names := make([]string, n)
			defer {for name in names do delete(name); delete(names)}
			for &name, i in names {
				name = fmt.aprintf("%s-bench-%d", side == 0 ? "a" : "b", i)
				counts[side][nrc.shard_for_workspace(transmute([]byte)name)] += 1
			}
			lists[side] = strings.join(names, ",")
		}
		all := fmt.aprintf("%s,%s", lists[0], lists[1]); defer delete(all)
		assert(os.set_env(key, all) == nil)
		assert(nrc.sqlite_start_chronicle(dir, generation))
		assert(os.set_env(key, lists[0]) == nil)
		assert(nrc.sqlite_start_chronicle(dir, generation))
		elapsed: i64
		rounds := 0
		side := 0
		for warmup := true; elapsed < 600_000_000; warmup = false {
			// Switch between disjoint lists: every pass fences the previous set
			// and re-enables the other. Configuration rows already exist.
			side = 1 - side
			assert(os.set_env(key, lists[side]) == nil)
			start := clock.now_monotonic()
			configured := nrc.sqlite_start_chronicle(dir, generation)
			duration := i64(time.diff(start, clock.now_monotonic()))
			if !testing.expect(t, configured) do return
			if !warmup {rounds += 1; elapsed += duration}
			if warmup || elapsed >= 600_000_000 {
				if !sqlite_chronicle_bench_check(t, dir, generation, &counts, side, i64(rounds + 3)) do return
			}
		}
		fmt.printf("SQLITE_CHRONICLE_STARTUP,chronicle_startup_reconfigure,%d,%d,%d,warm_os,%d,%d\n", nrc.LOGICAL_SHARD_COUNT, n, 2 * n, rounds, elapsed)
	}
}

sqlite_chronicle_bench_check :: proc(t: ^testing.T, dir: string, generation: u64, counts: ^[2][nrc.LOGICAL_SHARD_COUNT]int, side: int, epoch: i64) -> bool {
	for shard in 0 ..< nrc.LOGICAL_SHARD_COUNT {
		name := nrc.sqlite_shard_path(dir, generation, shard); defer delete(name)
		path := strings.clone_to_cstring(name); defer delete(path)
		store, rc := db.open(path, read_only = true)
		if !testing.expect_value(t, rc, sql.OK) do return false
		defer db.close(&store)
		s: ^sql.Statement
		assert(
			sql.prepare_v2(
				store.db,
				`SELECT count(*),
 count(*) FILTER(WHERE enabled=1 AND epoch=?1 AND disabled_through_epoch=?1-1 AND substr(workspace,1,1)=?2),
 count(*) FILTER(WHERE enabled=0 AND epoch=?1 AND disabled_through_epoch=?1 AND substr(workspace,1,1)!=?2)
 FROM chronicle_workspaces`,
				-1,
				&s,
				nil,
			) ==
			sql.OK,
		)
		defer sql.finalize(s)
		assert(sql.bind_int64(s, 1, epoch) == sql.OK)
		prefix := side == 0 ? "a" : "b"
		assert(sql.bind_bytes(s, 2, transmute([]byte)prefix) == sql.OK)
		if !testing.expect_value(t, sql.step(s), sql.ROW) do return false
		on, off := counts[side][shard], counts[1 - side][shard]
		if !testing.expect(t, sql.column_int64(s, 0) == i64(on + off) && sql.column_int64(s, 1) == i64(on) && sql.column_int64(s, 2) == i64(off), fmt.tprintf("shard %d, epoch %d", shard, epoch)) do return false
	}
	return true
}

@(test)
benchmark_sqlite_shard_access :: proc(t: ^testing.T) {
	enabled := os.get_env("BENCH_SQLITE_LIFECYCLE", context.allocator); defer delete(enabled)
	if enabled != "1" do return
	base := os.get_env("BENCH_SQLITE_DIR", context.allocator); defer delete(base)
	fmt.println("suite,case,fixture_shards,reads_per_round,cache,rounds,elapsed_ns")
	for n in ([?]int{4, 32, 128}) {
		dir, err := os.make_directory_temp(base, "nrc-sqlite-shard-access-*", context.allocator); if !testing.expect(t, err == nil) do return
		defer {os.remove_all(dir); delete(dir)}
		paths := make([]cstring, n)
		defer {for path in paths do delete(path); delete(paths)}
		requests := make([]db.Request, n)
		defer {for request in requests do delete(request.workspace); delete(requests)}
		for i, remaining := 0, n; remaining > 0; i += 1 {
			buf: [40]byte
			name := fmt.bprintf(buf[:], "shard-access-bench-%d", i)
			shard := int(nrc.shard_for_workspace(transmute([]byte)name))
			if shard >= n || requests[shard].workspace != "" do continue
			requests[shard] = {
				operation  = .Get_Task,
				shard      = shard,
				workspace  = strings.clone(name),
				task_id    = 1,
				request_id = u64(shard + 1),
			}
			remaining -= 1
		}
		for request, shard in requests {
			name := fmt.aprintf("%s/shard-%03d.sqlite3", dir, shard); defer delete(name)
			paths[shard] = strings.clone_to_cstring(name)
			store, rc := db.open(paths[shard], create = true); assert(rc == sql.OK)
			assert(db.begin(&store) == sql.OK)
			task := pr.Task {
				id         = 1,
				status     = .Todo,
				updated_at = i64(shard + 1),
			}
			assert(db.put_task(&store, request.workspace, &task) == sql.OK)
			assert(db.commit(&store) == sql.OK)
			assert(db.close(&store) == sql.OK)
		}
		// The executor keeps one lazily opened Store per path/lane until join.
		// There is no handle LRU. Compare first touch to warm traversal and
		// repeated hits on one shard, without simulating eviction.
		for label in ([?]string{"reader_hot_one_shard", "reader_warm_shard_sweep", "reader_first_touch_sweep"}) {
			hot := label == "reader_hot_one_shard"
			first_touch := label == "reader_first_touch_sweep"
			expected := i64(hot ? n : n * (n + 1) / 2)
			elapsed: i64
			rounds := 0
			executor: ^db.Executor
			defer if executor != nil do sqlite_bench_close_executor(executor)
			for warmup := true; elapsed < 600_000_000; warmup = false {
				if executor == nil {
					e, err := db.start_executor(paths, 1, 4, 64 * 1024, 1024, context.allocator)
					if !testing.expect_value(t, err, .None) do return
					executor = e
				}
				start := clock.now_monotonic()
				sum := sqlite_bench_shard_sweep(&executor.ports[0], requests, hot)
				duration := i64(time.diff(start, clock.now_monotonic()))
				if !testing.expect_value(t, sum, expected) do return
				if first_touch {sqlite_bench_close_executor(executor); executor = nil}
				if !warmup {elapsed += duration; rounds += 1}
			}
			cache := first_touch ? "warm_os_new_reader_handles" : "warm_reader_handles"
			fmt.printf("SQLITE_SHARD_ACCESS,%s,%d,%d,%s,%d,%d\n", label, n, n, cache, rounds, elapsed)
		}
	}
}

sqlite_bench_close_executor :: proc(e: ^db.Executor) {
	db.finish_submissions(&e.ports[0])
	db.join_executor(e)
	db.destroy_executor(e)
}

sqlite_bench_shard_sweep :: proc(port: ^db.Worker_Port, requests: []db.Request, hot: bool) -> (sum: i64) {
	for i in 0 ..< len(requests) {
		r := requests[hot ? 0 : i]
		assert(db.submit(port, r))
		for {
			if job, ok := db.receive(port); ok {
				valid :=
					job.result.status == sql.OK &&
					job.result.found &&
					job.result.task.id == r.task_id &&
					job.request.request_id == r.request_id &&
					job.result.task.updated_at == i64(r.shard + 1)
				sum += job.result.task.updated_at
				db.release_completion(port, job)
				if !valid do return -1
				break
			}
			db.rearm_completions(port)
			fds := [1]linux.Poll_Fd{{fd = port.wake.fd, events = {.IN}}}
			ready, err := linux.poll(fds[:], 5000)
			if err == .EINTR do continue
			assert(err == .NONE && ready == 1, "SQLite benchmark completion wake timed out")
		}
	}
	return
}
