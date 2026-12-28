package nbio

import io_uring "_io_uring"
import "core:net"
import "core:os"
import "core:sync"
import "core:sys/linux"
import "core:testing"

Recovery_Read :: struct {
	id, bid: int,
	value:   byte,
	handle:  ^Completion,
	done:    bool,
}
recovery_picked: int
recovery_result: string
recovery_peer_id: int
recovery_cancelled: bool
recovery_pending: bool
recovery_sqe: int

recovery_id :: proc(c: ^Completion) -> int {
	if _, ok := c.operation.(Op_Recv_Cancel); ok do return 6
	r := (^Recovery_Read)(c.user_data)
	assert(c == r.handle && !r.done)
	return r.id
}

recovery_cqe :: proc(io: ^IO, c: ^Completion, at: i64) {
	id := recovery_id(c)
	if id == recovery_peer_id {
		duplex_peer.rows[0][2] = at
		duplex_peer.rows[0][4] = i64(c.result)
	}
	op: string
	if id == 6 {
		assert(c.result == 0 || c.result == -i32(linux.Errno.ENOENT))
		op = c.result == 0 ? "ack" : "late"
	} else if c.result == 1 {
		assert(c.flags & io_uring.IORING_CQE_F_BUFFER != 0)
		bid := int(c.flags >> u32(io_uring.IORING_CQE.BUFFER_SHIFT))
		assert(bid < 2)
		(^Recovery_Read)(c.user_data).bid = bid
		op = bid == 0 ? "first" : "second"
	} else {
		assert(c.result == -i32(linux.Errno.ENOBUFS) || c.result == -i32(linux.Errno.ECANCELED))
		assert(c.flags & io_uring.IORING_CQE_F_BUFFER == 0)
		op = c.result == -i32(linux.Errno.ENOBUFS) ? "empty" : "aborted"
	}
	duplex_event(io, 0, op, id, at)
}

recovery_callback :: proc(raw: rawptr, n: int, buf: []byte, _: Maybe(net.Endpoint), err: net.Network_Error) {
	r := (^Recovery_Read)(raw)
	assert(!r.done && r.id == recovery_picked)
	duplex_event(duplex_io, 2, "callback", r.id, duplex_now())
	r.done = true
	if err != nil {
		assert(n == 0 && len(buf) == 0 && r.bid == -1)
		recovery_result = "error"
	} else {
		assert(n == 1 && len(buf) == 1 && buf[0] == r.value)
		assert(raw_data(buf) == raw_data(duplex_io.pbuf_ring.data_buffers[r.bid]))
		if r.id == recovery_peer_id do duplex_peer.rows[0][5] = i64(buf[0])
		recovery_result = "success"
	}
}

recovery_submit :: proc(io: ^IO, pair: [2]linux.Fd, r: ^Recovery_Read, id: int, write := true) {
	at := duplex_now()
	r^ = {
		id    = id,
		bid   = -1,
		value = byte(40 + id),
	}
	if id == recovery_peer_id {
		assert(write)
		io_peer_start(&duplex_peer, pair[1], IO_SEND, r.value)
		duplex_peer.rows[0] = {i64(linux.gettid()), duplex_now(), 0, IO_READ, 0, 0}
	} else if write {
		payload := [1]byte{r.value}
		n, err := linux.write(pair[1], payload[:])
		assert(err == .NONE && n == 1)
	}
	r.handle = recv_provided(io, net.TCP_Socket(pair[0]), r, recovery_callback)
	assert(submit_all_pending(io) == .NONE)
	duplex_event(io, 1, "submit", id, at)
	if id == recovery_peer_id do sync.atomic_store(&duplex_peer.ready, true)
}

recovery_run :: proc(io: ^IO) {
	before := len(duplex_logs[2])
	recovery_picked = 0
	recovery_pending = true
	recovery_sqe = 0
	recovery_result = ""
	run_completed_callbacks(io, 1)
	assert(recovery_picked != 0)
	if recovery_result != "" {
		duplex_event(io, 2, recovery_result, recovery_picked, duplex_now())
	}
	assert(len(duplex_logs[2]) == before + (recovery_result == "" ? 1 : 2))
	last := duplex_logs[2][len(duplex_logs[2]) - 1]
	assert(last.job == recovery_picked && last.op != "callback")
}

recovery_case :: proc(mode: int) {
	io: IO
	assert(init(&io, ring_entries = 16) == .NONE)
	defer destroy(&io)
	assert(pbuf_ring_init(&io, 2) == .NONE)
	duplex_io = &io
	defer duplex_io = nil
	pairs: [4][2]linux.Fd
	for &pair in pairs do assert(linux.socketpair(.UNIX, .STREAM, linux.Protocol(0), &pair) == .NONE)
	defer for pair in pairs do for fd in pair do linux.close(fd)
	reads: [6]Recovery_Read
	// In cancel_error the final receive must consume the exhausted read's
	// original byte, so use the first buffer holder rather than injecting data.
	recovery_peer_id = mode == 1 ? 1 : 5
	if mode != 3 {
		for id in 1 ..= 2 {
			recovery_submit(&io, pairs[id - 1], &reads[id], id)
			duplex_retire(&io)
		}
	}
	recovery_submit(&io, pairs[2], &reads[3], 3, mode != 3)
	if mode != 3 do duplex_retire(&io)
	if mode == 0 || mode == 2 || mode == 4 {
		for attempt in 0 ..< (mode == 4 ? 2 : 1) {
			recovery_run(&io)
			if mode == 4 && attempt == 0 {
				// Occupy the just-returned buffer before the retry can use it.
				recovery_submit(&io, pairs[3], &reads[4], 4)
				duplex_retire(&io)
			}
			recovery_run(&io)
			at := duplex_now()
			assert(submit_all_pending(&io) == .NONE)
			duplex_event(&io, 1, "resubmit", 3, at)
			duplex_retire(&io)
		}
	}
	if mode >= 1 && mode <= 3 {
		recovery_cancelled = false
		at := duplex_now()
		cancel_recv_provided(&io, reads[3].handle)
		assert(submit_all_pending(&io) == .NONE)
		duplex_event(&io, 1, "cancel", 3, at)
		duplex_retire(&io)
	}
	for num_waiting(&io) > 0 do recovery_run(&io)
	// An exhausted read has not consumed its byte. Check it on the same stream.
	recovery_submit(&io, pairs[2], &reads[5], 5, mode != 1)
	if mode == 1 do reads[5].value = reads[3].value
	duplex_retire(&io)
	recovery_run(&io)
	io_peer_finish(&duplex_peer)
	assert(reads[3].done && reads[5].done && num_waiting(&io) == 0)
}

@(test)
test_recovery_timeboxes :: proc(t: ^testing.T) {
	out := os.get_env_alloc("NRC_EXECUTOR_TRACES", context.allocator)
	defer delete(out)
	for mode in 0 ..< 5 {
		duplex_logs = {}
		duplex_peer = {}
		recovery_case(mode)
		duplex_flush(t, out, mode)
	}
}
