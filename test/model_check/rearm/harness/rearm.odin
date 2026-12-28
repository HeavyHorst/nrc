package workspace_db

import sql "../sqlite"
import "core:os"
import "core:sync"
import "core:sync/chan"
import "core:testing"
import "core:thread"

// At most one outstanding request per lane. IDs 1..12 fit one nibble.
cycle_pending :: proc(port: ^Worker_Port) -> (ids: int) {
	for job := port.head; job != nil; job = job.next {
		assert(ids < 16 && job.request.request_id > 0 && job.request.request_id <= 12)
		ids = 16 * ids + int(job.request.request_id)
	}
	return
}

cycle_hold: bool
@(thread_local)
cycle_first_done: bool

// Only one refill can be outstanding at this gate, regardless of lane order.
cycle_pair :: proc(id: u64) {
	if !probe_contended || id <= 2 do return
	executor_tx.trial = sync.atomic_load(&probe_arrivals) / 2
	probe_rendezvous()
}

cycle_claimed :: proc() {
	if cycle_hold && wake_actor == 1 && !cycle_first_done do wake_barrier(0)
}

cycle_signalled :: proc(lane: int) {
	if !cycle_hold || cycle_first_done do return
	cycle_first_done = true
	chan.send(wake_ack[lane], true)
}

@(thread_local)
cycle_lane: int
@(thread_local)
cycle_id: u64

cycle_submit :: proc(p: ^Worker_Port, id: u64) {
	lane := int((id - 1) % 2) + 1
	r := Request {
		operation    = .Command,
		opcode       = lane == 1 ? .C_ListDMs : .C_GetTasks,
		workspace    = "w",
		ordering_key = u64(lane),
		request_id   = id,
		body         = []byte{0},
	}
	cycle_lane, cycle_id = -1, 0
	start := probe_now()
	assert(submit(p, r))
	if id > 2 do probe_end(2, {op = "refill", start = start, job = u64(cycle_lane + 1), counter = cycle_id}, p.in_flight)
	cycle_pair(id)
}

@(test)
test_rearm_timeboxes :: proc(t: ^testing.T) {
	out := os.get_env_alloc("NRC_EXECUTOR_TRACES", context.allocator)
	defer delete(out)
	for mode in 0 ..< 4 {
		probe_contended = mode >= 2
		probe_arrivals = 0
		probe_logs = {}
		wake_mode = 1
		wake_actor = 3
		cycle_hold = mode == 1
		for i in 0 ..< 2 {
			wake_ack[i], _ = chan.create_buffered(chan.Chan(bool), 1, context.allocator)
		}
		defer for ack in wake_ack do chan.destroy(ack)
		wake_go[0], _ = chan.create_buffered(chan.Chan(bool), 1, context.allocator)
		defer chan.destroy(wake_go[0])
		dir, path := test_database_path(t)
		defer test_remove_database(dir, path)
		paths := [1]cstring{path}
		e, err := start_executor(paths[:], 1, 4, 128 * 1024, 1024, context.allocator, true, probe_command)
		if !testing.expect_value(t, err, .None) do return
		defer destroy_executor(e)
		p := &e.ports[0]
		cycle_submit(p, 1)
		if cycle_hold do _, _ = chan.recv(wake_ack[0])
		cycle_submit(p, 2)
		if cycle_hold do _, _ = chan.recv(wake_ack[1])
		next := [2]u64{1, 2}
		for turn := 0; p.in_flight > 0; turn += 1 {
			assert(turn < 32)
			rearm_completions(p)
			if cycle_hold && turn == 1 do wake_allow(0)
			wake_poll(false)
			job, ok := receive(p)
			start := probe_now()
			if !ok {
				probe_end(2, {op = "deliver", start = start, own_bytes = cycle_pending(p), writers = p.writer_in_flight}, p.in_flight)
				continue
			}
			lane, id := job.lane, job.request.request_id
			assert(id == next[lane] && job.result.status == sql.OK && !job.result.command.more)
			release_completion(p, job)
			probe_end(
				2,
				{op = "deliver", start = start, job = u64(lane + 1), counter = id, own_bytes = cycle_pending(p), writers = p.writer_in_flight},
				p.in_flight,
			)
			next[lane] += 2
			if id <= 10 do cycle_submit(p, id + 2)
		}
		assert(next == [2]u64{13, 14} && p.charged_bytes == 0)
		finish_submissions(p)
		join_at := probe_now()
		join_executor(e)
		joined := 0
		for owner in e.threads {
			if thread.is_done(owner) && .Joined in sync.atomic_load(&owner.flags) do joined += 1
		}
		probe_end(2, {op = "join", start = join_at, own_slots = joined, own_bytes = cycle_pending(p), bytes = p.charged_bytes}, p.in_flight)
		rearm_completions(p)
		wake_poll(true)
		probe_end(2, {op = "check", start = probe_now()}, p.in_flight)
		probe_flush(t, out, mode)
	}
}
