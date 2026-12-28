package workspace_db

import pr "../protocol"
import sql "../sqlite"
import "core:c"
import "core:os"
import "core:sync"
import "core:sync/chan"
import "core:sys/linux"
import "core:testing"
import "core:thread"

fair_gate: chan.Chan(bool)
fair_remaining: [2]int
fair_rolling: bool
fair_mode: int
fair_arrivals: int
FAIR_SWEEPS :: 6

// Both lane sweeps and both worker refills finish before the next sweep.
// No measured interval includes this wait. The tail runs without a gate.
fair_barrier :: proc(round: int) {
	deadline := probe_now() + 5_000_000_000
	sync.atomic_add(&fair_arrivals, 1)
	for sync.atomic_load(&fair_arrivals) < 4 * round {
		assert(probe_now() < deadline)
		sync.cpu_relax()
	}
}

@(thread_local)
fair_event: Probe_Event

fair_begin :: proc(port: ^Worker_Lane, lane: int) {
	index := port.owner == &port.owner.executor.ports[0] ? 1 : 2
	fair_event = {
		op    = "visit",
		job   = u64(2 * lane + index),
		start = probe_now(),
	}
}

fair_end :: proc(port: ^Worker_Lane, lane: int) {
	if fair_remaining[lane] == 0 do return
	fair_remaining[lane] -= int(fair_event.counter)
	fair_event.more = port.streaming != 0
	// A visit may drain the SPSC ring into a private list without executing
	// those jobs. Subtract the list from the consumer cursor, modulo the ring.
	q := port.requests
	n := len(q.data)
	consumed := sync.atomic_load(&q.tail.value)
	for job := port.head; job != nil; job = job.next do consumed -= 1
	if fair_rolling {
		// The producer can race us. Its cursor is sampled at enqueue instead.
		fair_event.own_slots = (consumed + n) % n
	} else {
		fair_event.own_slots = (sync.atomic_load(&q.head.value) - consumed + n) % n
	}
	assert(len(probe_logs[lane]) < cap(probe_logs[lane]))
	probe_end(lane, fair_event)
	if fair_mode >= 5 && fair_event.job % 2 == 0 {
		round := len(probe_logs[lane]) / 2
		if round <= FAIR_SWEEPS do fair_barrier(round)
	}
	// The model treats the peer refill as one batch, not three racing submits.
	if fair_event.frames == 2 do _, _ = chan.recv(fair_gate)
}

fair_command :: proc(store: ^Store, request: ^Request, output: ^Command_Output) -> c.int {
	id := request.request_id
	assert(id / 100 == fair_event.job)
	if fair_event.counter == 0 do fair_event.sequence = id
	assert(id == fair_event.sequence + fair_event.counter)
	fair_event.counter += 1
	if request.opcode == .C_GetTasks {
		if fair_rolling {
			// Give both workers time to refill while SQLite processes a read.
			query :: "WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<1500) SELECT sum(i)+(SELECT count(*) FROM tasks) FROM n"
			value, rc := scalar(store, query)
			assert(value >= 1125750 && value <= 1125750 + 2 * FAIR_TOTAL)
			return rc
		}
		_, rc := scalar(store, "SELECT count(*) FROM tasks")
		return rc
	}
	if fair_mode == 6 && fair_event.job == 1 {
		sum, rc := scalar(store, "WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<15000) SELECT sum(i) FROM n")
		assert(rc == sql.OK && sum == 112507500)
	}
	task := pr.Task {
		id     = id,
		status = .Todo,
	}
	if rc := put_task(store, request.workspace, &task); rc != sql.OK do return rc
	if len(request.body) > 0 {
		for _ in 0 ..< 2 {
			if _, rc := command_frame(output, 700, .Subscribers, id); rc != sql.OK do return rc
		}
	}
	return sql.OK
}

fair_return :: proc(port: ^Worker_Port, job: ^Completion) {
	e := probe_begin("return", job)
	release_completion(port, job)
	e.own_slots = sync.atomic_load(&port.lanes[0].returns.head.value)
	probe_end(2, e, port.in_flight)
}

// Exercise a second full batch while the other port holds its terminal chunk.
fair_refill :: proc(peer: ^Worker_Port, queue: int) {
	base := u64(100 * queue)
	start := probe_now()
	for i in 4 ..= 6 {
		assert(submit(peer, {workspace = "w", operation = .Command, opcode = .C_ListDMs, request_id = base + u64(i)}))
	}
	q := peer.lanes[0].requests
	depth := sync.atomic_load(&q.head.value) - sync.atomic_load(&q.tail.value)
	probe_end(2, {op = "refill", job = u64(queue), start = start, own_slots = depth}, peer.in_flight)
	chan.send(fair_gate, true)
	for i in 4 ..= 6 {
		job := await_completion(peer)
		assert(job.request.request_id == base + u64(i) && job.result.status == sql.OK)
		release_completion(peer, job)
	}
}

Fair_Producer :: struct {
	port:         ^Worker_Port,
	index, count: int,
	requests:     [40]Request,
}

fair_enqueue :: proc(producer: ^Fair_Producer, r: Request) {
	start := probe_now()
	assert(submit(producer.port, r))
	lane := read_eligible(r) ? 1 : 0
	head := sync.atomic_load(&producer.port.lanes[lane].requests.head.value)
	stop := probe_now()
	append(
		&probe_logs[2 + producer.index],
		Probe_Event {
			op = "enqueue",
			job = r.request_id / 100,
			sequence = r.request_id,
			start = start,
			stop = stop,
			credits = producer.port.in_flight,
			own_slots = head,
		},
	)
}

fair_submit :: proc(producer: ^Fair_Producer) {
	for r, i in producer.requests[:producer.count] {
		// Both ports have at least three writes or reads plus two more jobs.
		if i < 5 {
			executor_tx.trial = i
			probe_rendezvous()
		}
		fair_enqueue(producer, r)
	}
}

FAIR_WINDOW :: 3
FAIR_TOTAL :: 24

fair_total :: proc(index: int) -> int {
	if fair_mode == 4 do return FAIR_TOTAL
	if fair_mode == 6 && index == 0 do return 15
	return FAIR_SWEEPS + FAIR_WINDOW
}

fair_refuse :: proc(producer: ^Fair_Producer, request: Request, expected: Admission_Rejection) {
	reason: Admission_Rejection
	start := probe_now()
	accepted := submit(producer.port, request, &reason)
	stop := probe_now()
	assert(!accepted && reason == expected)
	append(
		&probe_logs[2 + producer.index],
		Probe_Event {
			op = "refuse",
			job = request.request_id / 100,
			sequence = request.request_id,
			start = start,
			stop = stop,
			credits = producer.port.in_flight,
			status = c.int(reason),
		},
	)
}

@(thread_local)
fair_received: Probe_Event

// One worker owns this port from first submission through closure. Never wait
// for the peer while owning a credit that the peer needs to make progress.
fair_run_port :: proc(producer: ^Fair_Producer) {
	// A spin rendezvous cannot align microsecond releases when both owners
	// time-share a CPU. Pin only this cohort, outside the measured intervals.
	allowed, selected: [128]u8
	if fair_mode == 4 {
		_, err := linux.sched_getaffinity(0, size_of(allowed), &allowed)
		assert(err == .NONE)
		index := 0
		for cpu in 0 ..< 8 * len(allowed) {
			bit := u8(1) << uint(cpu % 8)
			if allowed[cpu / 8] & bit == 0 do continue
			if index == producer.index do selected[cpu / 8] = bit
			index += 1
		}
		assert(index >= 2, "rolling fairness needs two available CPUs")
		_, err = linux.sched_setaffinity(0, size_of(selected), &selected)
		assert(err == .NONE)
	}
	defer if fair_mode == 4 {
		_, err := linux.sched_setaffinity(0, size_of(allowed), &allowed)
		assert(err == .NONE)
	}
	p := producer.port
	tid := 2 + producer.index
	total := fair_total(producer.index)
	window := fair_mode == 6 && producer.index == 1 ? 2 : FAIR_WINDOW
	requests: [2]Request
	for &r, lane in requests {
		r = {
			workspace    = "w",
			request_id   = u64(100 * (1 + producer.index + 2 * lane)),
			operation    = .Command,
			ordering_key = u64(lane),
			opcode       = lane == 0 ? .C_ListDMs : .C_GetTasks,
		}
		for _ in 0 ..< window {
			r.request_id += 1
			fair_enqueue(producer, r)
		}
	}
	executor_tx.trial = 0
	probe_rendezvous()
	if producer.index == 0 {
		start := probe_now()
		for _ in 0 ..< 2 do chan.send(fair_gate, true)
		probe_end(tid, {op = "start", start = start})
	}
	seen: [2]int
	for n in 0 ..< 2 * total {
		job := await_completion(p)
		lane := job.lane
		queue := u64(1 + producer.index + 2 * lane)
		seen[lane] += 1
		assert(job.request.request_id == queue * 100 + u64(seen[lane]))
		assert(job.result.status == sql.OK && !job.result.delivery_failed && !job.result.command.more)
		fair_received.job = queue
		fair_received.sequence = job.request.request_id
		fair_received.counter = job.order.received
		fair_received.credits = p.in_flight
		append(&probe_logs[tid], fair_received)
		// Run freely on either side of a burst of paired releases.
		if fair_mode == 4 && n >= 8 && n < 20 {
			executor_tx.trial += 1
			probe_rendezvous()
		}
		refill := seen[lane] <= total - window
		if refill {
			requests[lane].request_id += 1
			if fair_mode == 7 do fair_refuse(producer, requests[lane], .Worker_Limit)
		}
		start := probe_now()
		release_completion(p, job)
		outstanding := 0
		if order, ok := p.orders[u64(lane)]; ok do outstanding = order.outstanding
		stop := probe_now()
		append(
			&probe_logs[tid],
			Probe_Event {
				op = "release",
				job = queue,
				sequence = fair_received.sequence,
				start = start,
				stop = stop,
				credits = p.in_flight,
				own_slots = outstanding,
			},
		)
		if refill do fair_enqueue(producer, requests[lane])
		if fair_mode >= 5 && n % 2 == 1 && n < 2 * FAIR_SWEEPS {
			round := (n + 1) / 2
			assert(seen == [2]int{round, round})
			if fair_mode == 8 && round == FAIR_SWEEPS {
				before := probe_now()
				finish_submissions(p)
				probe_end(tid, {op = "close", job = u64(producer.index + 1), start = before, found = sync.atomic_load(&p.closed)}, p.in_flight)
				requests[0].request_id += 1
				fair_refuse(producer, requests[0], .Unavailable)
			}
			fair_barrier(round)
		}
	}
	assert(seen == [2]int{total, total})
	assert(p.in_flight == 0 && p.charged_bytes == 0 && len(p.orders) == 0)
	if fair_mode != 8 do finish_submissions(p)
}

@(test)
test_fairness_timeboxes :: proc(t: ^testing.T) {
	out := os.get_env_alloc("NRC_EXECUTOR_TRACES", context.allocator)
	defer delete(out)
	for trial in 0 ..< 13 {
		mode := trial >= 9 ? trial - 9 : trial
		fair_mode = mode
		fair_arrivals = 0
		fair_rolling = mode >= 4
		probe_contended = trial >= 4
		probe_arrivals = 0
		probe_logs = {}
		fair_gate, _ = chan.create_buffered(chan.Chan(bool), 2, context.allocator)
		defer chan.destroy(fair_gate)
		dir, path := test_database_path(t)
		defer test_remove_database(dir, path)
		store, rc := open(path, true)
		if !testing.expect_value(t, rc, sql.OK) do return
		defer close(&store)
		paths := [1]cstring{path}
		hot := mode % 2
		stream := mode == 2 || mode == 3
		counts := [4]int{3, 3, 2, 2}
		counts[hot] = stream ? 2 : 33
		counts[hot + 2] = 4
		if fair_rolling do counts = {fair_total(0), fair_total(1), fair_total(0), fair_total(1)}
		fair_remaining = {counts[0] + counts[1], counts[2] + counts[3]}
		if stream do fair_remaining[0] += 3
		capacity := mode == 7 ? 2 * FAIR_WINDOW : 40
		e, err := start_executor(paths[:], 2, capacity, 1024 * 1024, 1024, context.allocator, command_handler = fair_command)
		if !testing.expect_value(t, err, .None) do return
		defer destroy_executor(e)
		body := [1]byte{1}
		producers := [2]Fair_Producer{{port = &e.ports[0]}, {port = &e.ports[1], index = 1}}
		if fair_rolling {
			peer := thread.create_and_start_with_poly_data(&producers[1], fair_run_port)
			fair_run_port(&producers[0])
			thread.join(peer)
			thread.destroy(peer)
		} else {
			for count, q in counts {
				for i in 1 ..= count {
					r := Request {
						workspace    = "w",
						request_id   = u64(100 * (q + 1) + i),
						operation    = .Command,
						ordering_key = q >= 2 ? 1 : 0,
						opcode       = q >= 2 ? .C_GetTasks : .C_ListDMs,
					}
					if q == hot && !stream do r.opcode = .C_ApplyTransaction
					if q == hot && stream && i == 1 do r.body = body[:]
					// Only the port-wide spool hold can stall this independent writer.
					if q == hot && stream && i == 2 do r.ordering_key = 2
					producer := &producers[q % 2]
					if probe_contended {
						producer.requests[producer.count] = r
						producer.count += 1
					} else {
						assert(submit(producer.port, r))
					}
				}
			}
			if probe_contended {
				peer := thread.create_and_start_with_poly_data(&producers[1], fair_submit)
				fair_submit(&producers[0])
				thread.join(peer)
				thread.destroy(peer)
			}
			start := probe_now()
			for _ in 0 ..< 2 do chan.send(fair_gate, true)
			probe_end(2, {op = "start", start = start})
			seen: [4]int
			for index in ([2]int{1 - hot, hot}) {
				p := &e.ports[index]
				first: ^Completion
				for p.in_flight > 0 {
					job := await_completion(p)
					assert(job.result.status == sql.OK && !job.result.delivery_failed)
					q := 2 * job.lane + index
					assert(job.request.request_id == u64(100 * (q + 1) + seen[q] + 1))
					if job.result.command.more {
						assert(first == nil && stream && q == hot)
						first = job
					} else {
						seen[q] += 1
						if job.result.command.spool.open {
							fair_refill(&e.ports[1 - hot], 2 - hot)
							seen[1 - hot] += 3
							counts[1 - hot] += 3
							fair_return(p, job)
						} else {
							release_completion(p, job)
						}
					}
					if first != nil && seen[hot + 2] == counts[hot + 2] {
						fair_return(p, first)
						first = nil
					}
				}
			}
			for &port in e.ports do finish_submissions(&port)
			assert(seen == counts)
		}
		join_executor(e)
		if mode == 8 {
			assert(close(&store) == sql.OK)
			store, rc = open(path, false)
			assert(rc == sql.OK)
			rows, status := scalar(&store, "SELECT count(*) FROM tasks")
			assert(status == sql.OK && rows == i64(counts[0] + counts[1]))
		}
		check := Probe_Event {
			op    = "check",
			start = probe_now(),
		}
		for q in 0 ..< 2 {
			for i in 1 ..= counts[q] {
				task, found, status := get_task(&store, "w", 0, u64(100 * (q + 1) + i))
				assert(status == sql.OK && found)
				destroy_task(&task)
				check.counter += 1
			}
		}
		probe_end(2, check, e.ports[0].in_flight + e.ports[1].in_flight)
		probe_flush(t, out, trial)
	}
}
