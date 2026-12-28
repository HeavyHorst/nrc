package main

import "core:os"
import "core:sync"
import "core:sync/chan"
import "core:sys/linux"
import "core:testing"
import "spsc"
import sql "sqlite"
import db "workspace_db"

#assert(WORKER_DB_COMPLETION_BUDGET == 64 && SQLITE_QUEUE_CAPACITY == 64)
budget_clients: [64]^NRC_Connection
budget_target, budget_count: int
budget_used: int
budget_rearmed: db.Probe_Event

budget_queues :: proc(e: ^db.Probe_Event) {
	p := td.database.port
	e.writer_depth = db.budget_depth(&p.lanes[0])
	e.reader_depth = db.budget_depth(&p.lanes[1])
	e.frames = 0
	for job := p.head; job != nil; job = job.next do e.frames += 1
}

budget_rearm :: proc(start: i64) {
	p := td.database.port
	e := db.Probe_Event {
		start   = start,
		counter = u64(budget_used),
	}
	budget_queues(&e)
	e.accepted = sync.atomic_load(&p.wake.pending)
	e.write = spsc.can_pop(p.lanes[0].completions)
	e.more = spsc.can_pop(p.lanes[1].completions)
	fds := [1]linux.Poll_Fd{{fd = worker_db_wake_fd(), events = {.IN}}}
	n, err := linux.poll(fds[:], 0)
	assert(err == .NONE)
	e.found = n == 1 && .IN in fds[0].revents
	budget_rearmed = e
}

budget_wait :: proc(n: int) {
	left := n
	for left > 0 {
		count, ok := chan.recv(db.budget_ready)
		assert(ok && count > 0 && count <= left)
		left -= count
	}
}

budget_submit :: proc(id: int, write: bool, client: int) -> bool {
	r := db.Request {
		operation = .Get_Task,
		task_id   = 999,
	}
	if write do r = {
		operation = .Put_Task,
		task = {id = u64(id), status = .Todo},
	}
	reason: string
	ok := worker_db_submit(budget_clients[client], r, u32(id), budget_callback, &reason)
	assert(ok || reason == "db_worker_overloaded")
	return ok
}

budget_callback :: proc(c: ^NRC_Connection, correlation: u32, job: ^db.Completion) {
	e := db.probe_begin("take", job)
	budget_count += 1
	assert(c == budget_clients[(budget_count - 1) % 63] && int(correlation) == budget_count)
	assert(job.result.status == sql.OK && !job.result.command.more)
	e.write = job.lane == 0
	budget_queues(&e)
	db.probe_end(2, e, td.database.port.in_flight)
	// Only reuse a client whose previous credit has already been released.
	id := int(td.database.next_request) + 1
	if id > budget_target || budget_count == 1 || (budget_target == 65 && id == 65 && budget_count < 64) do return
	budget_replacement(id, "refill")
}

budget_replacement :: proc(id: int, op: string) {
	client := (id - 1) % 63
	p := td.database.port
	writers := p.writer_in_flight
	start := db.probe_now()
	assert(budget_submit(id, client < 48, client))
	db.probe_end(2, {op = op, job = u64(id), start = start, write = p.writer_in_flight > writers}, p.in_flight)
	if db.budget_tick_job(id) do return
	budget_wait(1)
}

budget_run :: proc(drive: proc()) {
	p := td.database.port
	for &c, i in budget_clients {
		c = connection_test_install_fake(
			{sock = connection_test_fake_socket(i + 10), state = .New, workspace_id = "worker-sqlite", authenticated = true, verified_username = "alice"},
		)
		assert(c != nil)
	}
	defer for c in budget_clients do connection_test_uninstall(c)
	start := db.probe_now()
	for i in 0 ..< 48 do assert(budget_submit(i + 1, true, i))
	assert(!budget_submit(49, true, 63))
	for i in 48 ..< 63 do assert(budget_submit(i + 1, false, i))
	assert(!budget_submit(64, false, 63))
	assert(td.database.next_request == 63 && len(td.database.pending) == 63)
	// Both lanes are gated and these fresh rings have never wrapped.
	db.probe_end(
		2,
		{op = "fill", start = start, writers = p.lanes[0].requests.head.value, frames = p.lanes[1].requests.head.value, bytes = p.charged_bytes},
		p.in_flight,
	)
	drive()
	assert(budget_count == budget_target && len(td.database.pending) == 0 && len(p.orders) == 0)
	db.probe_end(2, {op = "check", start = db.probe_now(), bytes = p.charged_bytes, writers = p.writer_in_flight}, p.in_flight)
}

budget_open :: proc() {
	for _ in 0 ..< 2 do chan.send(db.budget_gate, true)
	budget_wait(63)
}

budget_waves :: proc() {
	p := td.database.port
	budget_open()
	for wave in 1 ..= 3 {
		worked, ok := worker_finish_callback_wave()
		assert(ok && worked)
		e := budget_rearmed
		e.op, e.job = "wave", u64(wave)
		db.probe_end(2, e, p.in_flight)
		if !e.found do break
	}
}

@(test)
test_budget_timeboxes :: proc(t: ^testing.T) {
	budget_cases(t, []int{63, 64, 65, 129}, repeats = 2)
}

budget_mode: int

budget_cases :: proc(t: ^testing.T, targets: []int, repeats := 0) {
	out := os.get_env_alloc("NRC_EXECUTOR_TRACES", context.allocator)
	defer delete(out)
	// Keep the original trace indices, then repeat the sweep with contention.
	for trial in 0 ..< 2 * len(targets) + repeats {
		mode := trial >= 2 * len(targets) ? len(targets) - 1 : trial % len(targets)
		db.probe_contended = trial >= len(targets)
		db.probe_arrivals = 0
		budget_mode = mode
		budget_target, budget_count = targets[mode], 0
		db.probe_logs = {}
		db.budget_gate, _ = chan.create_buffered(chan.Chan(bool), 2, context.allocator)
		db.budget_ready, _ = chan.create_buffered(chan.Chan(int), 64, context.allocator)
		defer chan.destroy(db.budget_gate)
		defer chan.destroy(db.budget_ready)
		worker_db_test_fixture(t, false)
		db.probe_flush(t, out, trial)
	}
}
