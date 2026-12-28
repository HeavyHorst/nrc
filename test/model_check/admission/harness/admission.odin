package workspace_db

import pr "../protocol"
import sql "../sqlite"
import "core:c"
import "core:os"
import "core:sync"
import "core:testing"

admission_command :: proc(store: ^Store, request: ^Request, output: ^Command_Output) -> c.int {
	if request.opcode == .C_GetTasks {
		_, rc := scalar(store, "SELECT count(*) FROM tasks")
		return rc
	}
	task := pr.Task {
		id     = request.request_id,
		status = .Todo,
	}
	if probe_contended && request.request_id == 1 {
		probe_rendezvous()
		start := probe_now()
		rc := put_task(store, request.workspace, &task)
		probe_end(0, {op = "write", job = request.request_id, start = start, status = rc})
		return rc
	}
	return put_task(store, request.workspace, &task)
}

admission_stream :: proc(store: ^Store, request: ^Request, output: ^Command_Output) -> c.int {
	if rc := admission_command(store, request, output); rc != sql.OK do return rc
	if request.request_id == 1 {
		for _ in 0 ..< 9 {
			if _, rc := command_frame(output, 128 * 1024); rc != sql.OK do return rc
		}
		assert(output.spool.open)
	}
	return sql.OK
}

admission_sample :: proc(p: ^Worker_Port, event: Probe_Event) {
	e := event
	e.autocommit = sync.atomic_load(&p.closed)
	e.bytes = p.charged_bytes
	e.writers = p.writer_in_flight
	e.writer_bytes = p.writer_charged_bytes
	if order, ok := p.orders[e.key]; ok {
		e.own_slots = order.outstanding
		e.own_writes = order.writes_outstanding
		e.own_bytes = order.charged_bytes
	}
	probe_end(2, e, p.in_flight)
}

Admission_Case :: struct {
	keys:                   []u64,
	writes, extra:          bit_set[1 ..= 11],
	burst, slots, reserved: int,
}

@(thread_local)
admission_charge: int

admission_attempt :: proc(p: ^Worker_Port, scenario: Admission_Case, id: int) {
	key := scenario.keys[id - 1]
	r := Request {
		request_id   = u64(id),
		ordering_key = key,
		workspace    = "w",
		operation    = .Command,
		opcode       = id in scenario.writes ? .C_ListDMs : .C_GetTasks,
	}
	body := [1]byte{1}
	if id in scenario.extra do r.body = body[:]
	assert(!group_commit_eligible(r))
	e := Probe_Event {
		op      = "attempt",
		job     = r.request_id,
		key     = key,
		write   = !read_eligible(r),
		counter = u64(size_of(Completion) + size_of(Order_Stream) + len(r.workspace) + len(r.body) + p.executor.max_result_bytes),
	}
	reason: Admission_Rejection
	admission_charge = 0
	if probe_contended && id == 2 do probe_rendezvous()
	e.start = probe_now()
	e.accepted = submit(p, r, &reason)
	if probe_contended do e.point_stop = probe_now()
	e.charge = admission_charge
	e.status = c.int(reason)
	admission_sample(p, e)
}

Admission_Held :: [12]^Completion

admission_receive :: proc(p: ^Worker_Port, held: ^Admission_Held) {
	start := probe_now()
	job := await_completion(p)
	e := probe_begin("receive", job)
	e.start = start
	e.counter = job.order.received
	e.write = job.lane == 0
	assert(held[e.job] == nil)
	held[e.job] = job
	admission_sample(p, e)
}

admission_release :: proc(p: ^Worker_Port, held: ^Admission_Held, id: int) {
	job := held[id]
	assert(job != nil)
	held[id] = nil
	e := probe_begin("release", job)
	release_completion(p, job)
	admission_sample(p, e)
}

@(test)
test_admission_timeboxes :: proc(t: ^testing.T) {
	out := os.get_env_alloc("NRC_EXECUTOR_TRACES", context.allocator)
	defer delete(out)
	cases := [?]Admission_Case {
		{{1, 1, 1, 2, 3, 4, 4, 5, 6, 6}, {1, 2, 3, 4, 5, 6, 9, 10}, {}, 8, 5, 1},
		{{1, 1, 1, 2, 3, 4, 4, 5, 6, 6}, {1, 2, 3, 4, 5, 6, 9, 10}, {2, 7}, 8, 12, 0},
		{{1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 1}, {1, 6}, {}, 10, 9, 0},
		{{1, 1, 1, 2, 0, 0, 1}, {1, 5}, {2}, 6, 8, 0},
		{{1, 2, 3, 3, 3, 3, 4}, {1, 3, 4, 5, 6, 7}, {}, 3, 2, 1},
		{{1, 2, 3, 4, 5, 1, 1}, {1, 6, 7}, {}, 6, 5, 1},
	}
	MiB :: 1024 * 1024
	for trial in 0 ..< 2 * len(cases) {
		mode := trial % len(cases)
		scenario := cases[mode]
		probe_contended = trial >= len(cases)
		probe_arrivals = 0
		probe_logs = {}
		dir, path := test_database_path(t)
		defer test_remove_database(dir, path)
		store, rc := open(path, true)
		if !testing.expect_value(t, rc, sql.OK) do return
		defer close(&store)
		paths := [1]cstring{path}
		limit := (mode == 3 ? 4 : 1) * MiB - size_of(Completion) - size_of(Order_Stream) - 1
		e, err := start_executor(
			paths[:],
			1,
			scenario.slots,
			mode == 1 ? 5 * MiB + 1 : 16 * MiB,
			limit,
			context.allocator,
			command_handler = mode == 4 ? admission_stream : admission_command,
			read_reserved_requests = scenario.reserved,
			read_reserved_bytes = mode == 1 ? MiB + 1 : 0,
		)
		if !testing.expect_value(t, err, .None) do return
		defer destroy_executor(e)
		p := &e.ports[0]
		held: Admission_Held
		for id in 1 ..= scenario.burst do admission_attempt(p, scenario, id)
		for _ in 0 ..< p.in_flight do admission_receive(p, &held)
		switch mode {
		case 0, 1:
			admission_release(p, &held, 7)
			admission_attempt(p, scenario, 9)
			admission_release(p, &held, 4)
			admission_attempt(p, scenario, 10)
		case 2, 3, 5:
			admission_release(p, &held, mode == 5 ? 2 : 1)
			admission_attempt(p, scenario, scenario.burst + 1)
		case 4:
			admission_release(p, &held, 2)
			admission_release(p, &held, 1)
			admission_attempt(p, scenario, 4)
			admission_receive(p, &held)
			admission_attempt(p, scenario, 5)
			admission_release(p, &held, 1)
			admission_attempt(p, scenario, 6)
		}
		start := probe_now()
		finish_submissions(p)
		admission_sample(p, {op = "close", start = start})
		if mode == 4 do admission_attempt(p, scenario, 7)
		admission_receive(p, &held)
		for job, id in held do if job != nil do admission_release(p, &held, id)
		join_executor(e)
		check := Probe_Event {
			op    = "check",
			start = probe_now(),
		}
		for id in 1 ..= len(scenario.keys) {
			task, found, status := get_task(&store, "w", 0, u64(id))
			assert(status == sql.OK)
			if found do check.counter |= u64(1) << uint(id - 1)
			destroy_task(&task)
		}
		admission_sample(p, check)
		probe_flush(t, out, trial)
	}
}
