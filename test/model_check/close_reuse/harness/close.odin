package main

import "clock"
import "core:container/queue"
import "core:net"
import "core:os"
import "core:sys/linux"
import "core:testing"
import "core:time"
import "nbio"
import db "workspace_db"

reuse_enabled: bool
reuse_mode, reuse_parsed: int
reuse_old: Connection_IO_Context
reuse_result: string
reuse_peer: nbio.IO_Peer

reuse_received :: proc(ctx: Connection_IO_Context, n: int, buf: []byte, err: net.Network_Error) {
	assert(ctx == reuse_old && reuse_result == "")
	if err == nil {
		assert(n == 1 && buf[0] == 73)
		reuse_result = "data"
	} else {
		assert(n == 0)
		reuse_result = "error"
	}
}

reuse_sample :: proc(stream: int, op: string, start: i64) {
	old := connection_from_io_context(reuse_old)
	active := connection_get(reuse_old.sock)
	_, err := linux.fcntl_getfd(linux.Fd(reuse_old.sock), linux.F_GETFD)
	assert(err == .NONE || err == .EBADF)
	e := db.Probe_Event {
		op          = op,
		start       = start,
		found       = old != nil,
		accepted    = err == .NONE,
		more        = active != nil,
		write       = active != nil && active.handle != reuse_old.handle,
		writers     = td.connection_count,
		own_slots   = td.retained_connection_count,
		rows_before = i64(queue.len(td.io.buffered_recvs)),
		rows_after  = i64(queue.len(td.io.completed)),
		counter     = td.io.pbuf_ring.consumed,
		sequence    = td.io.pbuf_ring.produced,
		frames      = int(td.io.ios_queued),
		own_bytes   = int(td.io.ios_in_kernel),
	}
	if old != nil {
		e.bytes = old.receive_accumulator.used
		e.job = u64(old.pending_io)
		e.failed = old.state == .Closing
		e.autocommit = old.state == .Close_Submitted
		e.own_writes = old.recv_completion != nil ? 1 : 0
		e.writer_bytes = old.logical_cleanup_done ? 1 : 0
	}
	if active != nil && active != old {
		e.bytes += active.receive_accumulator.used
		e.ids_after = i64(active.pending_io)
	}
	assert(reuse_parsed == 0)
	db.probe_end(stream, e, nbio.num_waiting(&td.io))
}

reuse_collect :: proc(op: string) {
	at := db.probe_now()
	assert(nbio.submit_all_pending(&td.io) == .NONE)
	start := clock.now_monotonic()
	for td.io.ios_in_kernel > 0 {
		assert(time.diff(start, clock.now_monotonic()) < 2 * time.Second)
		assert(nbio.reuse_harvest(&td.io) == .NONE)
	}
	reuse_sample(1, op, at)
}

reuse_step :: proc() {
	at := db.probe_now()
	before := reuse_result
	nbio.reuse_callback = ""
	nbio.reuse_dispatch(&td.io)
	op := before != reuse_result ? reuse_result : nbio.reuse_callback
	assert(op != "")
	reuse_sample(2, op, at)
}

reuse_case :: proc(t: ^testing.T, c: ^NRC_Connection, peer, source, next_peer: net.TCP_Socket) {
	assert(nbio.pbuf_ring_init(&td.io, 2, allocator = worker_backing_allocator()) == .NONE)
	reuse_result, reuse_parsed = "", 0
	reuse_old = connection_io_context_make(c)
	reuse_old.pinned = true
	at := db.probe_now()
	if reuse_mode == 2 do assert(connection_io_pin(c))
	schedule_next_recv(c)
	assert(nbio.submit_all_pending(&td.io) == .NONE)
	reuse_sample(0, "arm", at)
	if reuse_mode != 1 {
		n, err := net.send_tcp(peer, []byte{73})
		assert(err == nil && n == 1)
		reuse_collect("ready")
	}
	nbio.io_peer_start(&reuse_peer, linux.Fd(peer), nbio.IO_READ)
	at = db.probe_now()
	connection_close(c, reuse_mode == 3)
	stop := db.probe_now()
	assert(c.state == .Closing && connection_get(reuse_old.sock) == nil)
	reuse_peer.rows[0] = {i64(linux.gettid()), at, stop, nbio.IO_DETACH, i64(c.pending_io), 0}
	connection_test_mark_removed(reuse_old.sock)
	reuse_sample(0, "detach", at)
	nbio.io_peer_finish(&reuse_peer)
	assert(reuse_peer.rows[1][4] == 0)
	reuse_collect("collect")
	reuse_step()
	// Leave the cancel acknowledgement queued in the early-reuse cases.
	if reuse_mode == 1 || reuse_mode == 2 do reuse_step()
	if reuse_mode == 2 {
		at = db.probe_now()
		connection_io_unpin(reuse_old)
		reuse_sample(0, "unpin", at)
	}
	reuse_collect("physical")
	if reuse_mode == 2 do reuse_step()
	at = db.probe_now()
	fd, dup_err := linux.fcntl_dupfd_cloexec(linux.Fd(source), linux.F_DUPFD_CLOEXEC, linux.Fd(reuse_old.sock))
	assert(dup_err == .NONE && net.TCP_Socket(fd) == reuse_old.sock)
	defer linux.close(fd)
	next := connection_test_install_fake({sock = reuse_old.sock, state = .Idle, init_send_queue = true, track_active_socket = true})
	assert(next != nil && next.handle != reuse_old.handle)
	defer connection_test_uninstall(next)
	reuse_sample(0, "reuse", at)
	for _ in 0 ..< 2 {
		if nbio.num_waiting(&td.io) == 0 do break
		reuse_step()
	}
	at = db.probe_now()
	assert(connection_get(next.sock) == next && next.state == .Idle && next.pending_io == 0)
	assert(next.sock in td.active_sockets && connection_from_io_context(reuse_old) == nil)
	for sock, i in ([2]net.TCP_Socket{next.sock, next_peer}) {
		value := byte(91 + i)
		n, err := net.send_tcp(sock, []byte{value})
		assert(err == nil && n == 1)
		got: [1]byte
		other := i == 0 ? next_peer : next.sock
		assert(fast_ack_test_recv_until(t, other, got[:], 1, time.Second) == 1 && got[0] == value)
	}
	reuse_sample(0, "check", at)
}

@(test)
test_reuse_timeboxes :: proc(t: ^testing.T) {
	out := os.get_env_alloc("NRC_EXECUTOR_TRACES", context.allocator)
	defer delete(out)
	reuse_enabled = true
	defer reuse_enabled = false
	// Select the shared probe's CLOCK_MONOTONIC_RAW path for both clocks.
	db.probe_contended = true
	defer db.probe_contended = false
	for mode in 0 ..< 4 {
		reuse_mode = mode
		reuse_peer = {}
		db.probe_logs = {}
		connection_close_barrier_run(t, .Send)
		nbio.io_peer_flush(&reuse_peer, out, mode)
		db.probe_flush(t, out, mode)
	}
}
