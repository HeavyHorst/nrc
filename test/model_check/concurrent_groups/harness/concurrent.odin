package workspace_db

import pr "../protocol"
import sql "../sqlite"
import "core:c"
import "core:os"
import "core:sync"
import "core:sync/chan"
import "core:testing"

concurrent_count :: proc(store: ^Store, op: string, id: u64) {
	start := probe_now()
	count, rc := scalar(store, "SELECT count(*) FROM tasks")
	assert(rc == sql.OK)
	probe_end(1, {op = op, job = id, start = start, counter = u64(count)})
}

concurrent_command :: proc(store: ^Store, request: ^Request, output: ^Command_Output) -> c.int {
	pointer: rawptr
	copy(([^]byte)(&pointer)[:size_of(pointer)], request.body)
	gate := (^Group_Commit_Test_Gate)(pointer)
	id := request.request_id
	if id == 5 do concurrent_count(store, "snapshot", id)
	if id == 5 || id == 2 {
		chan.send(gate.entered, true)
		_, _ = chan.recv(gate.resume)
	}
	if id == 5 {
		// The group has resolved, but this transaction still owns its old snapshot.
		concurrent_count(store, "reread", id)
		return sql.OK
	}
	task := pr.Task {
		id     = id,
		status = .Todo,
	}
	if rc := put_task(store, request.workspace, &task); rc != sql.OK do return rc
	if rc := group_frame(output, 700, id); rc != sql.OK do return rc
	group_stage(store, output, id)
	if id == 3 {
		if gate.mode == 1 do return sql.CONSTRAINT
		if gate.mode >= 2 {
			if rc := group_frame(output, 700, 33); rc != sql.OK do return rc
			assert(output.spool.open)
		}
		if gate.mode == 3 do return execute(store, "INSERT INTO fault_child VALUES(1)")
	}
	return sql.OK
}

concurrent_release :: proc(p: ^Worker_Port, job: ^Completion) {
	event := probe_begin("release", job)
	release_completion(p, job)
	if order, ok := p.orders[event.key]; ok do event.own_writes = order.outstanding
	event.own_slots = sync.atomic_load(&p.lanes[0].returns.head.value)
	probe_end(2, event, p.in_flight)
}

@(test)
test_concurrent_timeboxes :: proc(t: ^testing.T) {
	out := os.get_env_alloc("NRC_EXECUTOR_TRACES", context.allocator)
	defer delete(out)
	release_first := #config(NRC_RELEASE_FIRST, 0)
	for mode in 0 ..< 4 {
		if release_first != 0 && mode != 2 do continue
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
CREATE TABLE fault_child(id INTEGER REFERENCES fault_parent(id) DEFERRABLE INITIALLY DEFERRED);`,
			) ==
			sql.OK,
		)
		gates: [2]Group_Commit_Test_Gate
		for &gate in gates {
			gate.mode = mode
			gate.entered, _ = chan.create_buffered(chan.Chan(bool), 1, context.allocator)
			gate.resume, _ = chan.create_buffered(chan.Chan(bool), 1, context.allocator)
		}
		defer {
			for gate in gates {
				chan.destroy(gate.entered)
				chan.destroy(gate.resume)
			}
		}
		paths := [1]cstring{path}
		e, err := start_executor(paths[:], 1, 12, 256 * 1024, 1024, context.allocator, command_handler = concurrent_command)
		if !testing.expect_value(t, err, .None) do return
		defer destroy_executor(e)
		p := &e.ports[0]
		keys := [7]u64{1, 1, 2, 3, 2, 3, (u64(1) << 32) | 3}
		for id, i in ([7]u64{5, 1, 2, 3, 4, 7, 6}) {
			pointer := rawptr(&gates[id == 5 ? 1 : 0])
			r := Request {
				request_id   = id,
				ordering_key = keys[i],
				workspace    = "w",
				operation    = .Command,
				opcode       = id == 5 ? .C_GetTasks : .C_ApplyTransaction,
				body         = ([^]byte)(&pointer)[:size_of(pointer)],
			}
			if id > 5 do r = {
				request_id   = id,
				ordering_key = keys[i],
				workspace    = "w",
				operation    = .Get_Task,
				task_id      = id - 4,
			}
			start := probe_now()
			assert(submit(p, r))
			probe_end(2, {op = "submit", job = id, key = keys[i], sequence = p.orders[keys[i]].submitted, start = start}, p.in_flight)
			if id == 5 do _, _ = chan.recv(gates[1].entered)
			if id == 2 do _, _ = chan.recv(gates[0].entered)
		}
		finish_submissions(p)
		chan.send(gates[0].resume, true)
		first := await_completion(p)
		assert(first.request.request_id == 2)
		concurrent_release(p, first)
		third := await_completion(p)
		assert(third.request.request_id == 3)
		chan.send(gates[1].resume, true)
		if mode == 2 {
			assert(third.result.command.more && third.result.command.frames[0].scope == 3)
			// The fresh generation passes the blocked same-key read before chunk two.
			for expected in ([2]u64{5, 6}) {
				job := await_completion(p)
				assert(job.request.request_id == expected)
				// Both completions are held here for R6. Return either the
				// spool or the read first, without forcing lane timing.
				if expected == 6 && release_first == 3 {
					concurrent_release(p, third)
					third = nil
				}
				concurrent_release(p, job)
			}
		}
		if third != nil do concurrent_release(p, third)
		for p.in_flight != 0 {
			job := await_completion(p)
			if job.request.request_id == 3 do assert(!job.result.command.more && job.result.command.frames[0].scope == 33)
			concurrent_release(p, job)
		}
		join_executor(e)
		probe_rows(&store, p, "check", 7)
		probe_flush(t, out, mode)
	}
}
