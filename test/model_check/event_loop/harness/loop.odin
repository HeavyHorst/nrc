package main

import "clock"
import "core:container/queue"
import "core:net"
import "core:sync"
import "core:sys/linux"
import "core:testing"
import "core:time"
import "nbio"
import db "workspace_db"

#assert(WORKER_CALLBACK_BUDGET == 1024)
loop_pair: [2]linux.Fd
loop_seen: [WORKER_CALLBACK_BUDGET]bool
loop_sent, loop_received, loop_round: int
loop_poll_start: i64
loop_dispatch_job: int

loop_readable :: proc(fd: linux.Fd, timeout: i32 = 0) -> bool {
	fds := [1]linux.Poll_Fd{{fd = fd, events = {.IN}}}
	n, err := linux.poll(fds[:], timeout)
	assert(err == .NONE)
	return n == 1 && .IN in fds[0].revents
}

loop_boundary :: proc(op: string) {
	e := budget_rearmed
	e.op, e.job = op, u64(loop_round)
	e.pending_ready = loop_readable(td.my_pending_queue.wake_fd)
	db.probe_end(2, e, td.database.port.in_flight)
}

loop_byte :: proc() {
	data := [1]byte{73}
	n, err := linux.write(loop_pair[1], data[:])
	assert(err == .NONE && n == 1)
	assert(loop_readable(td.io.ring.fd, 1000))
}

loop_retire :: proc() {
	assert(nbio.submit_all_pending(&td.io) == .NONE)
	start := clock.now_monotonic()
	for td.io.ios_in_kernel > 0 {
		assert(time.diff(start, clock.now_monotonic()) < time.Second)
		assert(nbio.loop_retire_cqes(&td.io) == .NONE)
	}
}

loop_backlog :: proc(flags: []bool) {
	// Keep the small test ring and peer socket drained, without running callbacks.
	@(static) data := [1]byte{42}
	for &seen, i in flags {
		nbio.send_all_tcp(&td.io, net.TCP_Socket(loop_pair[0]), data[:], &seen, proc(raw: rawptr, sent: int, err: net.Network_Error) {
			flag := (^bool)(raw)
			assert(!flag^ && err == nil && sent == 1)
			flag^ = true
			loop_sent += 1
			if loop_dispatch_job != 0 {
				sync.atomic_store(&db.budget_dispatch, loop_dispatch_job)
				loop_dispatch_job = 0
			}
		})
		if i % 16 == 15 {
			loop_retire()
			buf: [16]byte
			for offset := 0; offset < len(buf); {
				n, err := linux.read(loop_pair[1], buf[offset:])
				assert(err == .NONE && n > 0)
				offset += int(n)
			}
			for b in buf do assert(b == 42)
		}
	}
}

loop_receive :: proc(ready: bool) {
	nbio.recv_provided(&td.io, net.TCP_Socket(loop_pair[0]), nil, proc(_: rawptr, n: int, buf: []byte, _: Maybe(net.Endpoint), err: net.Network_Error) {
		assert(err == nil && n == 1 && len(buf) == 1 && buf[0] == 73)
		assert(loop_received == 0 && loop_sent == 0)
		loop_received += 1
	})
	if ready {
		assert(nbio.submit_all_pending(&td.io) == .NONE)
		loop_byte()
		loop_retire()
	}
}

loop_after_pre :: proc() {
	if budget_mode == 1 do pending_queue_signal(td.my_pending_queue)
	loop_boundary("pre")
	if loop_round > 1 do return
	if budget_mode == 0 || budget_mode == 1 || budget_mode == 4 do budget_open()
	if budget_mode == 4 do loop_backlog(loop_seen[:])
	if budget_mode == 1 || budget_mode == 2 || budget_mode == 4 {
		loop_receive(budget_mode == 4)
	}
}

loop_tick_event :: proc(old: []bool = nil, start: i64 = 0, stop: i64 = 0) {
	e := db.Probe_Event {
		op          = "tick",
		job         = u64(loop_round),
		start       = db.probe_now(),
		point_start = start,
		point_stop  = stop,
		counter     = u64(loop_sent),
		frames      = loop_received,
	}
	e.found = loop_readable(worker_db_wake_fd())
	e.more = loop_readable(td.my_pending_queue.wake_fd)
	e.own_slots = nbio.num_waiting(&td.io)
	e.batch = nbio.loop_batch
	e.tx = queue.len(td.io.completed)
	e.rx = queue.len(td.io.buffered_recvs)
	for seen in old do if !seen do e.own_writes += 1
	db.probe_end(2, e, td.database.port.in_flight)
}

loop_after_tick :: proc() {
	loop_tick_event()
	if budget_mode == 2 do budget_open()
}

loop_drive :: proc() {
	loop_sent, loop_received = 0, 0
	loop_seen = {}
	worker_fast_tick_budget = 0
	assert(linux.socketpair(.UNIX, .STREAM, linux.Protocol(0), &loop_pair) == .NONE)
	defer for fd in loop_pair do linux.close(fd)
	assert(nbio.pbuf_ring_init(&td.io, 2, allocator = worker_backing_allocator()) == .NONE)
	nbio.loop_before_poll = proc() {
		if loop_poll_start == 0 {
			if budget_mode == 1 || budget_mode == 2 do loop_byte()
		}
		loop_poll_start = db.probe_now()
	}
	nbio.loop_polled = proc(fds: []linux.Poll_Fd) {
		assert(len(fds) == 3 && fds[0].fd == td.io.ring.fd && fds[1].fd == td.my_pending_queue.wake_fd && fds[2].fd == worker_db_wake_fd())
		db.probe_end(
			2,
			{
				op = "poll",
				job = u64(loop_round),
				start = loop_poll_start,
				write = .IN in fds[0].revents,
				more = .IN in fds[1].revents,
				found = .IN in fds[2].revents,
				pending_ready = loop_readable(fds[1].fd),
				db_ready = loop_readable(fds[2].fd),
			},
			td.database.port.in_flight,
		)
	}
	defer {nbio.loop_before_poll = nil; nbio.loop_polled = nil}
	loop_poll_start = 0
	if budget_mode == 3 do budget_open()
	for turn in 1 ..= (budget_mode == 4 ? 2 : 1) {
		loop_round = turn
		loop_turn()
	}
	assert(nbio.num_waiting(&td.io) == 0)
}

@(test)
test_loop_timeboxes :: proc(t: ^testing.T) {
	budget_cases(t, []int{63, 63, 63, 65, 129}, repeats = 2)
}
