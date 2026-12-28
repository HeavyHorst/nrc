package workspace_db

import pr "../protocol"
import sql "../sqlite"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sync/chan"
import "core:sys/linux"
import "core:testing"
import "core:time"

Probe_Event :: struct {
	op:                               string,
	start, stop:                      i64,
	job, sequence, counter:           u64,
	rows_before, rows_after:          i64,
	ids_before, ids_after:            i64,
	sql_start, sql_stop:              i64,
	point_start, point_stop:          i64,
	trial:                            int,
	key:                              u64,
	credits:                          int,
	more, failed:                     bool,
	status:                           c.int,
	frames:                           int,
	found, autocommit:                bool,
	bytes, writers, writer_bytes:     int,
	own_slots, own_bytes, own_writes: int,
	accepted, write:                  bool,
}

probe_logs: [3][dynamic; 512]Probe_Event
probe_published: chan.Chan(bool)
probe_gate: bool
probe_batch: bool
probe_pair: bool
probe_contended: bool
probe_two_waves: bool
probe_arrivals: int

// Four single-digit request IDs. Preserve order and duplicates, not just depth.
probe_pending :: proc(port: ^Worker_Port) -> (ids: int) {
	for job := port.head; job != nil; job = job.next {
		assert(ids < 1000)
		ids = 10 * ids + int(job.request.request_id)
	}
	return
}

probe_now :: proc() -> i64 {
	if probe_batch || probe_contended {
		// Both lanes need the same timebase even when threads migrate.
		ts, err := linux.clock_gettime(.MONOTONIC_RAW)
		assert(err == .NONE)
		return i64(ts.time_sec) * 1e9 + i64(ts.time_nsec)
	}
	// Compare raw cycles across owners without per-thread clock calibration.
	sync.atomic_thread_fence(.Seq_Cst)
	return i64(time.read_cycle_counter())
}

probe_begin :: proc(op: string, job: ^Completion) -> Probe_Event {
	return {
		op = op,
		job = job.request.request_id,
		key = job.request.ordering_key,
		sequence = job.sequence,
		more = job.result.command.more,
		failed = job.result.delivery_failed,
		status = job.result.status,
		frames = job.result.command.count,
		found = job.result.found,
		start = probe_now(),
	}
}

probe_end :: proc(tid: int, event: Probe_Event, credits := 0) {
	if probe_batch do return
	e := event
	e.stop = probe_now()
	e.credits = credits
	append(&probe_logs[tid], e)
	if probe_gate && event.op == "publish" do chan.send(probe_published, true)
}

@(thread_local)
executor_tx: Probe_Event

// In the retention control only, writer 3 is the only job that can
// publish before reader 1 starts. Wait outside the measured call.
probe_wait_for_insert :: proc() {
	_, _ = chan.recv(probe_published)
}

// Two participants arrive per wave, outside the timed SQLite calls.
probe_rendezvous :: proc() {
	target := 2 * (executor_tx.trial + 1)
	if probe_two_waves {
		// Writer 2 depends on reader 1, so only writer 3 can join
		// reader 1. The next arrivals are writer 2 and reader 4.
		target = 4 * executor_tx.trial + (executor_tx.job == 1 || executor_tx.job == 3 ? 2 : 4)
	}
	deadline := probe_now() + 5_000_000_000
	sync.atomic_add(&probe_arrivals, 1)
	// A clock syscall on every spin can leave the waiting lane in the
	// kernel for most of the other lane's SQLite call.
	for spins := 0; sync.atomic_load(&probe_arrivals) < target; spins += 1 {
		if spins % 1024 == 1023 do assert(probe_now() < deadline)
		sync.cpu_relax()
	}
}

// Mode 8 reserves two disjoint controls. This channel is otherwise idle in
// that mode. Neither clock interval includes the send or receive.
probe_pair_control :: proc(reader, before: bool) {
	if !probe_pair || executor_tx.trial < 126 do return
	reader_first := executor_tx.trial == 126
	if reader == reader_first && !before do chan.send(probe_published, true)
	if reader != reader_first && before do _, _ = chan.recv(probe_published)
}

probe_snapshot :: proc(store: ^Store) -> (i64, c.int) {
	statement, rc := prepare(store, "SELECT count(*) FROM tasks")
	if rc != sql.OK do return 0, rc
	defer sql.finalize(statement)
	if probe_two_waves || probe_pair || (probe_contended && executor_tx.job == 4) {
		probe_rendezvous()
		// Vary reader start without touching main or delaying a timed call.
		if !probe_two_waves && executor_tx.trial % 16 == 15 {
			// Include a late reader for the disjoint-window control.
			probe_sql_work(store, 1500)
		} else if executor_tx.trial % 2 == 1 {
			n := 1 + (executor_tx.trial * 37) % 256
			probe_sql_work(store, n)
		}
	}
	probe_pair_control(true, true)
	executor_tx.point_start = probe_now()
	rc = sql.step(statement)
	executor_tx.point_stop = probe_now()
	probe_pair_control(true, false)
	if rc != sql.ROW do return 0, rc
	return sql.column_int64(statement, 0), sql.OK
}

probe_sql_work :: proc(store: ^Store, n: int) {
	work := fmt.caprintf("WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<%d) SELECT sum(i) FROM n", n)
	defer delete(work)
	sum, status := scalar(store, work)
	assert(status == sql.OK && sum == i64(n * (n + 1) / 2))
}

probe_command :: proc(store: ^Store, request: ^Request, output: ^Command_Output) -> c.int {
	mode := request.body[0]
	if mode >= 4 {
		if probe_batch do executor_tx.trial = int(request.body[1])
		read := request.opcode == .C_GetTasks
		if !read {
			task := pr.Task {
				id     = request.request_id,
				status = .Todo,
			}
			if rc := put_task(store, request.workspace, &task); rc != sql.OK do return rc
		}
		// Exercise both SQLite VMs inside the transaction, with opposite cost skews.
		query :: "WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<10000) SELECT sum(i) FROM n"
		ids :: `SELECT coalesce(sum(CASE id WHEN x'0000000000000002' THEN 1
		                                   WHEN x'0000000000000003' THEN 2 ELSE 4 END),0)
		        FROM tasks WHERE workspace=x'77'`
		rc: c.int
		if read {
			executor_tx.rows_before, rc = probe_snapshot(store)
		} else {
			executor_tx.rows_before, rc = scalar(store, "SELECT count(*) FROM tasks")
		}
		if rc != sql.OK do return rc
		executor_tx.ids_before, rc = scalar(store, ids)
		if rc != sql.OK do return rc
		executor_tx.sql_start = probe_now()
		if probe_batch {
			if mode == 7 && request.request_id == 1 {
				// Sweep short and long reads so read 4 can reach either side
				// of the first COMMIT without synchronizing the free run.
				probe_sql_work(store, 1 + 16 * ((executor_tx.trial * 37) % 256))
			}
		} else {
			for _ in 0 ..< (read == (mode == 4) ? 32 : 2) {
				sum, status := scalar(store, query)
				if status != sql.OK do return status
				assert(sum == 50005000)
			}
		}
		executor_tx.sql_stop = probe_now()
		executor_tx.rows_after, rc = scalar(store, "SELECT count(*) FROM tasks")
		if rc != sql.OK do return rc
		executor_tx.ids_after, rc = scalar(store, ids)
		return rc
	}
	if _, rc := scalar(store, "SELECT count(*) FROM tasks"); rc != sql.OK do return rc
	if request.request_id == 1 && request.body[0] != 0 {
		for i in 0 ..< 2 {
			frame, rc := command_frame(output, 700, .Requester, u64(i), "")
			if rc != sql.OK do return rc
			frame[0] = byte(i)
		}
	}
	return sql.OK
}

probe_committed_tasks :: proc(store: ^Store) {
	first := probe_pair ? 3 : 2
	rows, rc := scalar(store, "SELECT count(*) FROM tasks")
	assert(rc == sql.OK && rows == i64(4 - first))
	for id in first ..= 3 {
		task, found, status := get_task(store, "w", 0, u64(id))
		assert(status == sql.OK && found && task.id == u64(id))
		destroy_task(&task)
	}
}

// Clear only the tasks table after all transactions return. Keep both lanes
// warm and flush their logs after join.
probe_trials :: proc(p: ^Worker_Port, path: cstring) {
	store, rc := open(path)
	assert(rc == sql.OK)
	defer close(&store)
	keys := [4]u64{1, 1, 2, (u64(1) << 32) | 1}
	trials := probe_pair ? 128 : 256
	for trial in 0 ..< trials {
		body := [2]byte{probe_pair ? 8 : 7, byte(trial)}
		order := [4]int{1, 2, 3, 4}
		if trial % 2 == 1 do order = {1, 2, 4, 3}
		jobs := order[:]
		if probe_pair {
			order = trial % 4 < 2 ? [4]int{1, 3, 0, 0} : [4]int{3, 1, 0, 0}
			jobs = order[:2]
		}
		for id in jobs {
			if !probe_pair && id == 3 && trial % 4 == 3 {
				// Independent SQL work before admission, never inside a timebox.
				_, status := scalar(&store, "WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<1500) SELECT sum(i) FROM n")
				assert(status == sql.OK)
			}
			assert(
				submit(
					p,
					{
						ordering_key = keys[id - 1],
						request_id = u64(id),
						operation = .Command,
						opcode = id == 1 || id == 4 ? .C_GetTasks : .C_ListDMs,
						workspace = "w",
						body = body[:],
					},
				),
			)
		}
		for p.in_flight > 0 {
			job := await_completion(p)
			assert(job.result.status == sql.OK)
			release_completion(p, job)
		}
		assert(len(p.orders) == 0 && p.charged_bytes == 0)
		probe_committed_tasks(&store)
		assert(execute(&store, "DELETE FROM tasks") == sql.OK)
		remaining, status := scalar(&store, "SELECT count(*) FROM tasks")
		assert(status == sql.OK && remaining == 0)
	}
}

@(test)
test_executor_timeboxes :: proc(t: ^testing.T) {
	out := os.get_env_alloc("NRC_EXECUTOR_TRACES", context.allocator)
	defer delete(out)
	for mode in 0 ..< 11 {
		probe_logs = {}
		probe_batch = mode >= 7
		probe_pair = mode == 8
		probe_contended = mode == 9
		probe_two_waves = mode == 10
		probe_arrivals = 0
		probe_gate = mode == 0 || mode == 6
		probe_published, _ = chan.create_buffered(chan.Chan(bool), 5, context.allocator)
		defer chan.destroy(probe_published)
		dir, path := test_database_path(t)
		defer test_remove_database(dir, path)
		paths := [1]cstring{path}
		e, err := start_executor(paths[:], 1, 8, 128 * 1024, 1024, context.allocator, true, probe_command)
		if !testing.expect_value(t, err, .None) do return
		defer destroy_executor(e)
		p := &e.ports[0]
		if probe_batch {
			probe_trials(p, path)
			finish_submissions(p)
			join_executor(e)
			probe_flush(t, out, mode)
			continue
		}
		body := [1]byte{byte(mode)}
		for key, i in ([4]u64{1, 1, 2, (u64(1) << 32) | 1}) {
			writer_first := mode == 2 || mode == 3
			read := i == 3 || (i == 0 && !writer_first) || (i == 1 && writer_first)
			r := Request {
				ordering_key = key,
				request_id   = u64(i + 1),
				operation    = .Command,
				opcode       = read ? .C_GetTasks : .C_ListDMs,
				workspace    = "w",
				body         = body[:],
			}
			assert(!group_commit_eligible(r))
			start := probe_now()
			assert(submit(p, r))
			probe_end(2, {op = "submit", start = start, job = r.request_id, key = r.ordering_key, sequence = p.orders[key].submitted}, p.in_flight)
			// Make both writers wait in the completion queue ahead of the reader.
			if mode == 0 && i == 1 do _, _ = chan.recv(probe_published)
		}
		if mode == 0 {
			for _ in 0 ..< 3 do _, _ = chan.recv(probe_published)
		}
		finish_submissions(p)
		for p.in_flight > 0 {
			job := await_completion(p)
			if mode == 3 && job.result.command.more do assert(linux.ftruncate(job.result.command.spool.fd, 0) == .NONE)
			testing.expect_value(t, job.result.status, job.result.delivery_failed ? sql.IOERR : sql.OK)
			event := probe_begin("release", job)
			release_completion(p, job)
			probe_end(2, event, p.in_flight)
		}
		join_executor(e)
		testing.expect_value(t, p.charged_bytes, 0)
		if mode >= 4 {
			store, rc := open(path)
			assert(rc == sql.OK)
			defer close(&store)
			probe_committed_tasks(&store)
		}
		probe_flush(t, out, mode)
	}
}

probe_flush :: proc(t: ^testing.T, out: string, mode: int) {
	for events, tid in probe_logs {
		log := strings.builder_make()
		defer strings.builder_destroy(&log)
		for event in events {
			data, rc := json.marshal(event)
			assert(rc == nil)
			fmt.sbprintln(&log, string(data))
			delete(data)
		}
		name := fmt.aprintf("%s/%d-%d.ndjson", out, mode, tid)
		defer delete(name)
		testing.expect_value(t, os.write_entire_file(name, transmute([]byte)strings.to_string(log)), nil)
	}
}
