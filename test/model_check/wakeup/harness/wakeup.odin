package workspace_db

import "../spsc"
import sql "../sqlite"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sync/chan"
import "core:sys/linux"
import "core:testing"

wake_mode: int
wake_race: bool
wake_target: ^Wake
wake_go, wake_ack: [2]chan.Chan(bool)

@(thread_local)
wake_actor: int
@(thread_local)
wake_tracking: bool
@(thread_local)
wake_started: bool

wake_event :: proc(op: string, start: i64, id: int, found := false, value: u64 = 0, slots := 0, pending := 0) {
	tid := wake_mode < 5 ? wake_actor - 1 : (wake_tracking ? 0 : 2)
	probe_end(tid, {op = op, start = start, job = u64(id), found = found, counter = value, own_slots = slots, own_bytes = pending})
}

// A concurrent drain can already have consumed this write. Give the kernel
// snapshot its own interval, never extend the measured write to cover it.
wake_fd_sample :: proc() {
	buf: [64]byte
	path := fmt.bprintf(buf[:], "/proc/self/fdinfo/%d", wake_target.fd)
	start := probe_now()
	data, err := os.read_entire_file(path, context.allocator)
	assert(err == nil)
	defer delete(data)
	info := string(data)
	PREFIX :: "eventfd-count:"
	count: u64
	ok: bool
	for line in strings.split_lines_iterator(&info) {
		if !strings.has_prefix(line, PREFIX) do continue
		count, ok = strconv.parse_u64(strings.trim_space(line[len(PREFIX):]), 16)
		break
	}
	assert(ok, "missing eventfd-count")
	wake_event("sample", start, wake_actor, count > 0, count)
}

wake_pushed :: proc(start: i64, ring: ^spsc.Queue(^Completion), head: int, pushed: bool, id: u64) {
	advance := (sync.atomic_load(&ring.head.value) - head + len(ring.data)) % len(ring.data)
	wake_event("publish", start, wake_actor, pushed, id, advance)
}

wake_barrier :: proc(lane: int) {
	chan.send(wake_ack[lane], true)
	_, _ = chan.recv(wake_go[lane])
}

wake_allow :: proc(lane: int) {
	chan.send(wake_go[lane], true)
	_, _ = chan.recv(wake_ack[lane])
}

wake_publisher :: proc(lane: int) {
	wake_actor = lane + 1
	_, _ = chan.recv(wake_go[lane])
}

wake_claim :: proc(start: i64, previous: bool) {
	wake_event("claim", start, wake_actor, previous)
	if wake_race && wake_actor == 1 {
		assert(!previous)
		probe_rendezvous()
	}
	if wake_mode == 2 && wake_actor == 1 do wake_barrier(0)
}

wake_worker_cut :: proc() {
	if wake_mode == 0 do wake_allow(1)
}

wake_idle_begin :: proc() {
	if wake_started do return
	wake_started = true
	wake_tracking = true
	if wake_mode == 5 do wake_barrier(0)
}

wake_drained :: proc(start: i64, value: u64) {
	wake_event("drain", start, 0, value = value)
	if wake_mode == 5 do wake_barrier(0)
}

wake_closed :: proc(start: i64, closed: bool) {
	wake_event("closed", start, 0, closed)
	if wake_mode == 7 do wake_barrier(0)
}

wake_decision :: proc(start: i64, pending: bool) {
	wake_event("decision", start, 0, pending)
	if wake_mode == 6 do wake_barrier(0)
}

wake_poll :: proc(sample: bool) {
	fds := [1]linux.Poll_Fd{{fd = wake_target.fd, events = {.IN}}}
	start := probe_now()
	n, err := linux.poll(fds[:], sample ? 0 : 5000)
	assert(err == .NONE && n == (sample ? 0 : 1))
	wake_event(sample ? "sample" : "poll", start, 0, .IN in fds[0].revents, u64(n))
}

wake_completions :: proc(p: ^Worker_Port) {
	writer := Request {
		operation    = .Command,
		opcode       = .C_ListDMs,
		request_id   = 1,
		ordering_key = 1,
		workspace    = "w",
		body         = []byte{0},
	}
	reader := Request {
		operation    = .Get_Task,
		task_id      = 1,
		request_id   = 2,
		ordering_key = 2,
		workspace    = "w",
	}
	if wake_mode == 4 do reader.ordering_key = 1
	assert(submit(p, reader) && submit(p, writer))
	wake_actor = 3
	if wake_race && wake_mode == 0 {
		chan.send(wake_go[0], true)
		probe_rendezvous()
	} else if wake_mode == 0 || wake_mode >= 3 {
		wake_allow(0)
	}
	if wake_mode == 3 do wake_allow(1)
	if wake_mode >= 3 {
		start := probe_now()
		job, ok := receive(p)
		assert(ok == (wake_mode == 3) && p.head != nil)
		queued := int(spsc.can_pop(p.lanes[0].completions)) + 2 * int(spsc.can_pop(p.lanes[1].completions))
		wake_event("partial", start, int(p.head.request.request_id), ok, ok ? job.request.request_id : 0, queued, probe_pending(p))
		if ok {
			assert(job.request.request_id == 1 && job.result.status == sql.OK && !job.result.command.more)
			release_completion(p, job)
		}
	}
	rearm_completions(p)
	switch wake_mode {
	case 1:
		if wake_race {
			chan.send(wake_go[0], true)
			probe_rendezvous()
		} else {
			for gate in wake_go do chan.send(gate, true)
		}
	case 2:
		wake_allow(0) // The writer has claimed pending but has not written yet.
		wake_allow(1)
		wake_poll(true)
		wake_allow(0)
	case 4:
		wake_poll(true)
		wake_allow(1)
	}
	wake_poll(false)
	if wake_race && wake_mode == 1 do wake_allow(1)
	finish_submissions(p)
}

@(test)
test_wakeup_timeboxes :: proc(t: ^testing.T) {
	out := os.get_env_alloc("NRC_EXECUTOR_TRACES", context.allocator)
	defer delete(out)
	for trial in 0 ..< 24 {
		wake_race = trial >= 8
		probe_contended = wake_race
		probe_arrivals = 0
		executor_tx.trial = 0
		mode := wake_race ? trial % 2 : trial
		wake_mode = mode
		probe_logs = {}
		wake_tracking = false
		for i in 0 ..< 2 {
			wake_go[i], _ = chan.create_buffered(chan.Chan(bool), 1, context.allocator)
			wake_ack[i], _ = chan.create_buffered(chan.Chan(bool), 1, context.allocator)
		}
		defer for i in 0 ..< 2 {
			chan.destroy(wake_go[i])
			chan.destroy(wake_ack[i])
		}
		dir, path := test_database_path(t)
		defer test_remove_database(dir, path)
		paths := [1]cstring{path}
		e, err := start_executor(paths[:], 1, 4, 128 * 1024, 1024, context.allocator, true, probe_command)
		if !testing.expect_value(t, err, .None) do return
		defer destroy_executor(e)
		p := &e.ports[0]
		if mode < 5 {
			wake_completions(p)
		} else {
			_, _ = chan.recv(wake_ack[0])
			assert(submit(p, {operation = .Command, opcode = .C_ListDMs, request_id = 1, workspace = "w", body = []byte{0}}))
			if mode == 5 do wake_allow(0)
			finish_submissions(p)
			chan.send(wake_go[0], true)
		}
		join_executor(e)
		check := Probe_Event {
			op    = "check",
			start = probe_now(),
		}
		for p.in_flight > 0 {
			job, ok := receive(p)
			assert(ok && job.result.status == sql.OK && !job.result.command.more)
			check.counter += job.request.request_id
			release_completion(p, job)
		}
		probe_end(2, check, p.in_flight)
		probe_flush(t, out, trial)
	}
}
