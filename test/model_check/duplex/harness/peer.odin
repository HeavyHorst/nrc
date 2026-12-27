package nbio

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:sys/linux"
import "core:thread"

// Linux TID, invocation, response, operation, count, byte. A read of zero
// bytes means EOF. Only the peer touches the second row before join.
IO_SEND :: 1
IO_READ :: 2
IO_DETACH :: 3
IO_Peer :: struct {
	rows:   [2][6]i64,
	fd:     linux.Fd,
	ready:  bool,
	worker: ^thread.Thread,
}

io_interval_now :: proc() -> i64 {
	ts, err := linux.clock_gettime(.MONOTONIC_RAW)
	assert(err == .NONE)
	return i64(ts.time_sec) * 1e9 + i64(ts.time_nsec)
}

io_peer_run :: proc(p: ^IO_Peer) {
	r := &p.rows[1]
	r[0] = i64(linux.gettid())
	buf := [1]byte{byte(r[5])}
	if r[3] == IO_SEND {
		deadline := io_interval_now() + 2_000_000_000
		for !sync.atomic_load(&p.ready) do assert(io_interval_now() < deadline)
		r[1] = io_interval_now()
		n, err := linux.write(p.fd, buf[:])
		r[2] = io_interval_now()
		assert(err == .NONE && n == 1)
		r[4] = i64(n)
		return
	}
	r[1] = io_interval_now()
	for {
		n, err := linux.recv(p.fd, buf[:], {.DONTWAIT})
		if err == .EAGAIN {
			// Require an actual pending read, not just thread creation.
			sync.atomic_store(&p.ready, true)
			assert(io_interval_now() - r[1] < 2_000_000_000)
			continue
		}
		r[2] = io_interval_now()
		assert(err == .NONE)
		r[4], r[5] = i64(n), i64(buf[0])
		return
	}
}

io_peer_start :: proc(p: ^IO_Peer, fd: linux.Fd, op: int, value: byte = 0) {
	p.fd = fd
	p.rows[1][3], p.rows[1][5] = i64(op), i64(value)
	p.worker = thread.create_and_start_with_poly_data(p, io_peer_run)
	if op == IO_READ {
		deadline := io_interval_now() + 2_000_000_000
		for !sync.atomic_load(&p.ready) do assert(io_interval_now() < deadline)
	}
}

io_peer_finish :: proc(p: ^IO_Peer) {
	thread.join(p.worker)
	thread.destroy(p.worker)
	assert(p.rows[0][0] != p.rows[1][0])
}

io_peer_flush :: proc(p: ^IO_Peer, out: string, mode: int) {
	name := fmt.aprintf("%s/%d-io.json", out, mode)
	defer delete(name)
	data, rc := json.marshal(p.rows)
	assert(rc == nil)
	defer delete(data)
	assert(os.write_entire_file(name, data) == nil)
}
