package workspace_db

import sql "../sqlite"
import "core:c"
import "core:os"
import "core:sync/chan"
import "core:testing"

// Only the writer calls commit with a positive group size in this fixture.
@(thread_local)
probe_first: u64

@(thread_local)
probe_stage_start: i64

@(thread_local)
probe_stage_job: ^Completion

group_members :: proc(jobs: []^Completion) -> (ids: int) {
	for job in jobs do ids = 10 * ids + int(job.request.request_id)
	return
}

group_frame :: proc(output: ^Command_Output, size: int, id: u64) -> c.int {
	body, rc := command_frame(output, size, .Subscribers, id)
	if rc == sql.OK {
		for &b in body do b = byte(160 + id)
	}
	return rc
}

// Copy observations before ownership passes to the next thread. A nonuniform
// payload is never a valid sentinel, even if the first byte survived a spill.
group_sample :: proc(event: ^Probe_Event, output: ^Command_Output) {
	if output.count != 1 do return
	frame := output.frames[0]
	event.scope = frame.scope
	event.audience = int(frame.audience)
	event.size = len(frame.payload)
	if len(frame.payload) == 0 do return
	for b in frame.payload {
		if b != frame.payload[0] do return
	}
	event.payload = int(frame.payload[0])
}

group_stage :: proc(store: ^Store, output: ^Command_Output, id: u64) {
	assert(output == &probe_stage_job.result.command && id == probe_stage_job.request.request_id)
	event := probe_begin("stage", probe_stage_job)
	event.start = probe_stage_start
	event.writers = int(sql.txn_state(store.db, "main"))
	event.counter = probe_mask(store)
	event.autocommit = sql.get_autocommit(store.db) != 0
	probe_end(0, event)
}

probe_mask :: proc(store: ^Store) -> (mask: u64) {
	for id in 1 ..= 4 {
		task, found, rc := get_task(store, "w", 0, u64(id))
		assert(rc == sql.OK)
		if found do mask |= u64(1) << uint(id - 1)
		destroy_task(&task)
	}
	return
}

probe_rows :: proc(store: ^Store, p: ^Worker_Port, op: string, job: u64) {
	event := Probe_Event {
		op    = op,
		job   = job,
		start = probe_now(),
	}
	event.counter = probe_mask(store)
	probe_end(2, event, p.in_flight)
}

// One statement sees one snapshot, even if COMMIT races the scan.
group_snapshot :: proc(store: ^Store, p: ^Worker_Port, racing: bool, op := "snapshot", job: u64 = 1) {
	stmt, status := prepare(
		store,
		`SELECT coalesce(sum(CASE id WHEN x'0000000000000001' THEN 1
	                         WHEN x'0000000000000002' THEN 2 WHEN x'0000000000000003' THEN 4 ELSE 8 END),0), count(*) FROM tasks`,
	)
	assert(status == sql.OK)
	if racing do probe_rendezvous()
	start := probe_now()
	assert(sql.step(stmt) == sql.ROW)
	stop := probe_now()
	append(
		&probe_logs[2],
		Probe_Event {
			op = op,
			job = job,
			start = start,
			stop = stop,
			counter = u64(sql.column_int64(stmt, 0)),
			rows_after = sql.column_int64(stmt, 1),
			writers = int(sql.txn_state(store.db, "main")),
			credits = p.in_flight,
		},
	)
	assert(sql.finalize(stmt) == sql.OK)
}

@(test)
test_group_timeboxes :: proc(t: ^testing.T) {
	out := os.get_env_alloc("NRC_EXECUTOR_TRACES", context.allocator)
	defer delete(out)
	observe_after := #config(NRC_OBSERVE_AFTER, 4)
	for mode, trial in ([?]int{0, 1, 2, 3, 4, 5, 6, 0, 1, 2, 6}) {
		if observe_after != 4 && trial != 1 do continue
		probe_contended = trial >= 7
		probe_arrivals = 0
		probe_logs = {}
		dir, path := test_database_path(t)
		defer test_remove_database(dir, path)
		store, rc := open(path, true)
		if !testing.expect_value(t, rc, sql.OK) do return
		defer close(&store)
		assert(
			execute(
				&store,
				`CREATE TABLE fault_parent(id INTEGER PRIMARY KEY);
CREATE TABLE fault_child(id INTEGER REFERENCES fault_parent(id) DEFERRABLE INITIALLY DEFERRED);
CREATE TABLE fault_rollback(id INTEGER);
CREATE TRIGGER force_rollback BEFORE INSERT ON fault_rollback BEGIN SELECT RAISE(ROLLBACK,'fixture'); END;`,
			) ==
			sql.OK,
		)
		gate := Group_Commit_Test_Gate {
			mode = mode,
		}
		gate.entered, _ = chan.create_buffered(chan.Chan(bool), 1, context.allocator)
		gate.resume, _ = chan.create_buffered(chan.Chan(bool), 1, context.allocator)
		defer chan.destroy(gate.entered)
		defer chan.destroy(gate.resume)
		pointer := rawptr(&gate)
		paths := [1]cstring{path}
		e, err := start_executor(paths[:], 1, 8, 128 * 1024, 1024, context.allocator, command_handler = group_commit_test_command)
		if !testing.expect_value(t, err, .None) do return
		defer destroy_executor(e)
		p := &e.ports[0]
		for id in 1 ..= 4 {
			r := Request {
				request_id = u64(id),
				operation  = .Command,
				opcode     = .C_ApplyTransaction,
				workspace  = "w",
				body       = ([^]byte)(&pointer)[:size_of(pointer)],
			}
			if id == 4 do r = {
				request_id = 4,
				operation  = .Get_Task,
				workspace  = "w",
				task_id    = 1,
			}
			start := probe_now()
			assert(submit(p, r))
			probe_end(2, {op = "submit", job = r.request_id, sequence = p.orders[0].submitted, start = start}, p.in_flight)
			if id == 1 do _, _ = chan.recv(gate.entered)
			if id == 4 do finish_submissions(p)
			if id == observe_after {
				chan.send(gate.resume, true)
				_, _ = chan.recv(gate.entered)
				group_snapshot(&store, p, false, "observe", 2)
				_, early := receive(p)
				assert(!early)
			}
		}
		chan.send(gate.resume, true)
		if probe_contended do group_snapshot(&store, p, true)
		for _ in 0 ..< 4 {
			job := await_completion(p)
			event := probe_begin("release", job)
			release_completion(p, job)
			if order, ok := p.orders[event.key]; ok do event.own_writes = order.outstanding
			probe_end(2, event, p.in_flight)
		}
		join_executor(e)
		if probe_contended do group_snapshot(&store, p, false)
		probe_rows(&store, p, "check", 4)
		probe_flush(t, out, trial)
	}
}
