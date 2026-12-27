package nbio

import "../clock"
import "core:container/queue"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:testing"
import "core:time"

Duplex_Event :: struct {
	op:                   string,
	start, stop:          i64,
	job, credits, rx, tx: int,
	kernel:               u64,
	queued, retries:      u64,
	last_rx:              bool,
	tail:                 u16,
	produced, consumed:   u64,
}
Duplex_Receive :: struct {
	busy:  bool,
	value: byte,
	bid:   int,
}
duplex_logs: [3][dynamic; 512]Duplex_Event
duplex_io: ^IO
duplex_enqueued, duplex_sent: int
duplex_peer: IO_Peer

duplex_now :: io_interval_now

duplex_event :: proc(io: ^IO, tid: int, op: string, job: int, start: i64) {
	e := Duplex_Event {
		op       = op,
		job      = job,
		start    = start,
		credits  = num_waiting(io),
		kernel   = io.ios_in_kernel,
		queued   = io.ios_queued,
		retries  = io.pbuf_ring.enobufs,
		rx       = queue.len(io.buffered_recvs),
		tx       = queue.len(io.completed),
		last_rx  = io.last_callback_was_buffered_recv,
		tail     = io.pbuf_ring.br.tail,
		produced = io.pbuf_ring.produced,
		consumed = io.pbuf_ring.consumed,
	}
	e.stop = duplex_now()
	append(&duplex_logs[tid], e)
}

duplex_selected :: proc(io: ^IO, c: ^Completion, bid: int, at: i64) {
	slot := (^Duplex_Receive)(c.user_data)
	assert(slot.busy && slot.bid == -1 && bid >= 0 && bid < 2)
	slot.bid = bid
	duplex_event(io, 0, "select", bid, at)
}

duplex_queued :: proc(c: ^Completion) {
	order := (^int)(c.user_data)
	assert(order^ == 0)
	duplex_enqueued += 1
	order^ = duplex_enqueued
	if duplex_enqueued == 1 {
		duplex_peer.rows[0][2] = duplex_now()
		duplex_peer.rows[0][4] = i64(c.result)
	}
}

duplex_receive :: proc(raw: rawptr, n: int, buf: []byte, _: Maybe(net.Endpoint), err: net.Network_Error) {
	at := duplex_now()
	slot := (^Duplex_Receive)(raw)
	assert(slot.busy && err == nil && n == 1 && len(buf) == 1 && buf[0] == slot.value)
	assert(raw_data(buf) == raw_data(duplex_io.pbuf_ring.data_buffers[slot.bid]))
	duplex_event(duplex_io, 2, "rx", slot.bid, at)
	slot.busy = false
}

duplex_send :: proc(raw: rawptr, n: int, err: net.Network_Error) {
	at := duplex_now()
	duplex_sent += 1
	assert(err == nil && n == 1 && (^int)(raw)^ == duplex_sent)
	// A run of ordinary callbacks has no intervening buffer transitions.
	last := &duplex_logs[2][len(duplex_logs[2]) - 1]
	if last.op == "tx" {
		last.job += 1
		last.tx = queue.len(duplex_io.completed)
		last.stop = duplex_now()
	} else {
		duplex_event(duplex_io, 2, "tx", 1, at)
	}
}

duplex_retire :: proc(io: ^IO, outstanding: u64 = 0) {
	assert(submit_all_pending(io) == .NONE)
	start := clock.now_monotonic()
	for io.ios_in_kernel > outstanding {
		assert(time.diff(start, clock.now_monotonic()) < time.Second)
		assert(flush_completions(io, 0) == .NONE)
	}
	assert(io.ios_in_kernel == outstanding)
}

duplex_case :: proc(limit: int) {
	io: IO
	assert(init(&io, ring_entries = 16) == .NONE)
	defer destroy(&io)
	assert(pbuf_ring_init(&io, 2) == .NONE)
	duplex_io = &io
	defer duplex_io = nil
	duplex_enqueued, duplex_sent = 0, 0
	pairs: [2][2]linux.Fd
	for &pair in pairs do assert(linux.socketpair(.UNIX, .STREAM, linux.Protocol(0), &pair) == .NONE)
	defer for pair in pairs do for fd in pair do linux.close(fd)
	slots: [2]Duplex_Receive
	orders: [16 * 1024]int
	data := [1]byte{42}
	for turn in 1 ..= 20 {
		if turn <= 16 {
			start := duplex_now()
			// Leave the receives in the kernel while sends complete on the same stream.
			pending: u64
			for &slot, i in slots {
				if slot.busy do continue
				slot = {
					busy  = true,
					value = byte(turn * 3 + i),
					bid   = -1,
				}
				recv_provided(&io, net.TCP_Socket(pairs[i][0]), &slot, duplex_receive)
				pending += 1
			}
			duplex_retire(&io, pending)
			count := max(2, limit) - queue.len(io.completed)
			left := count
			if turn == 1 {
				// Isolate the first send so its CQE identifies the peer's byte.
				io_peer_start(&duplex_peer, pairs[0][1], IO_READ)
				duplex_peer.rows[0] = {i64(linux.gettid()), duplex_now(), 0, IO_SEND, 0, i64(data[0])}
				send_all_tcp(&io, net.TCP_Socket(pairs[0][0]), data[:], &orders[0], duplex_send)
				duplex_retire(&io, pending)
				io_peer_finish(&duplex_peer)
				assert(duplex_peer.rows[1][4] == 1 && duplex_peer.rows[1][5] == i64(data[0]))
				left -= 1
			}
			for left > 0 {
				batch := min(left, 16)
				for i in 0 ..< batch do send_all_tcp(&io, net.TCP_Socket(pairs[0][0]), data[:], &orders[duplex_enqueued + i], duplex_send)
				duplex_retire(&io, pending)
				buf: [16]byte
				for offset := 0; offset < batch; {
					n, err := linux.read(pairs[0][1], buf[offset:batch])
					assert(err == .NONE && n > 0)
					offset += int(n)
				}
				for b in buf[:batch] do assert(b == data[0])
				left -= batch
			}
			duplex_event(&io, 1, "supply", count, start)
			for slot, i in slots {
				if slot.bid != -1 do continue
				payload := [1]byte{slot.value}
				n, err := linux.write(pairs[i][1], payload[:])
				assert(err == .NONE && n == 1)
			}
			duplex_retire(&io)
		}
		duplex_event(&io, 2, "begin", turn, duplex_now())
		assert(tick(&io, 0, yield_after_callbacks = true, callback_limit = limit) == .NONE)
		duplex_event(&io, 2, "end", turn, duplex_now())
		if turn >= 16 && num_waiting(&io) == 0 do break
	}
	assert(num_waiting(&io) == 0 && duplex_sent == duplex_enqueued && io.pbuf_ring.enobufs == 0)
}

@(test)
test_duplex_timeboxes :: proc(t: ^testing.T) {
	out := os.get_env_alloc("NRC_EXECUTOR_TRACES", context.allocator)
	defer delete(out)
	for limit, mode in ([3]int{1, 3, 1024}) {
		duplex_logs = {}
		duplex_peer = {}
		duplex_case(limit)
		duplex_flush(t, out, mode)
	}
}

duplex_flush :: proc(t: ^testing.T, out: string, mode: int) {
	io_peer_flush(&duplex_peer, out, mode)
	for events, tid in duplex_logs {
		log := strings.builder_make()
		defer strings.builder_destroy(&log)
		for event in events {
			data, rc := json.marshal(event)
			assert(rc == nil)
			fmt.sbprintln(&log, string(data))
			delete(data)
		}
		name := fmt.aprintf("%s/%d-%d.ndjson", out, mode, tid)
		defer delete(name)
		testing.expect_value(t, os.write_entire_file(name, transmute([]byte)strings.to_string(log)), nil)
	}
}
