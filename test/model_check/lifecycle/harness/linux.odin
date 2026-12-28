package main

import "core:net"
import "core:testing"
import "core:time"
import "nbio"

life_old: Connection_IO_Context
life_ctx: ^Connection_Close_Barrier_Context
life_errors, life_received: int

life_sample :: proc(name: string) {
	old := connection_from_io_context(life_old)
	State :: struct {
		pins, sends, receives, closes, callbacks, errors: int,
		retained, mapped:                                 bool,
	}
	linux_sample(
		name,
		State {
			old != nil ? int(old.pending_io) : 0,
			1 - life_ctx.terminal_callbacks,
			1 - life_received,
			old != nil && old.state == .Close_Submitted ? 1 : 0,
			life_ctx.terminal_callbacks,
			life_errors,
			old != nil,
			connection_get(life_old.sock) != nil,
		},
	)
}

life_start :: proc(c: ^NRC_Connection, ctx: ^Connection_Close_Barrier_Context) {
	life_old = connection_io_context_make(c)
	life_ctx = ctx
	assert(nbio.pbuf_ring_init(&td.io, 2, allocator = worker_backing_allocator()) == .NONE)
	schedule_next_recv(c)
	assert(c.recv_completion != nil)
	// The barrier fixture just inspected a positive short send CQE. Dispatch
	// that CQE with the peer still withholding reads, then interrupt the retry.
	assert(nbio.tick(&td.io, time.Millisecond) == .NONE)
	assert(c.pending_io == 2 && ctx.terminal_callbacks == 0 && life_received == 0)
	life_sample("PartialError")
	connection_close(c, false)
	life_sample("Start_Close")
}

life_reuse :: proc(sock: net.TCP_Socket) -> ^NRC_Connection {
	assert(sock == life_old.sock && life_errors == 1)
	next := connection_test_install(sock, .Idle)
	assert(next.handle != life_old.handle)
	life_sample("Install_Replacement")
	return next
}

@(test)
test_linux_model :: proc(t: ^testing.T) {
	connection_close_barrier_run(t, .Partial_Send)
}
