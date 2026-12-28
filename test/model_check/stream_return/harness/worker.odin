package main

import "core:c"
import "core:os"
import "core:sync"
import "core:sync/chan"
import "core:testing"
import "core:time"
import pr "protocol"
import sql "sqlite"
import ws "websocket"
import db "workspace_db"

stream_testing: bool
stream_mode: int
stream_peer: ^NRC_Connection
STREAM_DROP_FIRST :: #config(NRC_DROP_FIRST, 0)

stream_command :: proc(store: ^db.Store, request: ^db.Request, output: ^db.Command_Output) -> c.int {
	task := pr.Task {
		id     = request.request_id,
		status = .Todo,
	}
	if rc := db.put_task(store, request.workspace, &task); rc != sql.OK do return rc
	if request.request_id == 1 {
		for i in 1 ..= 3 {
			for audience in ([2]db.Command_Audience{.Subscribers, .Requester}) {
				body, rc := db.command_frame(output, audience == .Subscribers ? 2500 : 16, audience)
				if rc != sql.OK do return rc
				marker := byte(audience == .Subscribers ? 32 : 16) + byte(i)
				for &b in body do b = marker
			}
		}
	}
	return sql.OK
}

stream_callback :: proc(c: ^NRC_Connection, correlation: u32, job: ^db.Completion) {
	e := db.probe_begin("callback", job)
	assert(u64(correlation) == 40 + e.job)
	e.found = c != nil
	if c != nil do assert(transmute(u64)c.handle == e.key)
	requests := c != nil ? send_queue_len(c) : 0
	events := stream_peer != nil ? send_queue_len(stream_peer) : 0
	worker_db_complete_command(c, correlation, job)
	if c != nil do e.own_slots = send_queue_len(c) - requests
	if stream_peer != nil do e.writers = send_queue_len(stream_peer) - events
	e.accepted = e.job in td.database.pending
	e.write = td.database.stopping
	if e.job == 1 {
		worker_db_test_count += 1
		e.counter = u64(job.result.command.frames[0].payload[0])
	}
	db.probe_end(2, e, td.database.port.in_flight)
}

stream_drop :: proc(client: ^^NRC_Connection, id: u64) {
	if client^ == nil do return
	e := db.Probe_Event {
		op    = "disconnect",
		job   = id,
		start = db.probe_now(),
	}
	for send_queue_len(client^) > 0 {
		item := send_queue_pop(client^)
		defer frame_lease_dispose(&item.lease)
		frame := frame_lease_data(item.lease)
		e.counter += 1
		e.bytes += len(frame)
		header, offset, err := ws.readFrameHeader(frame)
		size := id == 1 ? 16 : 2500
		if err != .None || header != (ws.header{fin = true, opcode = .opBinary, payloadLength = u64(size)}) || len(frame) != offset + size {
			e.failed = true
		}
		if err != .None || offset >= len(frame) do continue
		// Preserve the observed marker order even for misrouted frames.
		e.sequence = 256 * e.sequence + u64(frame[offset])
		for b in frame[offset:] {
			if b != byte(16 * id + e.counter) do e.failed = true
		}
	}
	if id == 2 do unsubscribe_from_conversation(client^, 0)
	handle := client^.handle
	connection_test_uninstall(client^)
	e.found = connection_get_by_handle(handle) != nil
	client^ = nil
	db.probe_end(2, e, td.database.port.in_flight)
}

stream_run :: proc(t: ^testing.T, client: ^^NRC_Connection) {
	send_queue_init(client^)
	client^.is_sending = true
	stream_peer = connection_test_install_fake(
		{
			sock = connection_test_fake_socket(5),
			state = .New,
			workspace_id = "worker-sqlite",
			verified_username = "bob",
			authenticated = true,
			init_send_queue = true,
			track_active_socket = true,
		},
	)
	stream_peer.is_sending = true
	subscribe_to_conversation(stream_peer, 0)
	for c, i in ([2]^NRC_Connection{client^, stream_peer}) {
		if i == 1 && stream_mode == 5 do break
		e := db.Probe_Event {
			op    = "submit",
			job   = u64(i + 1),
			start = db.probe_now(),
		}
		assert(worker_db_submit(c, {operation = .Command, opcode = .C_ListDMs}, u32(i + 41), stream_callback))
		e.job = td.database.next_request
		pending, ok := td.database.pending[e.job]
		e.found = ok && pending.handle == c.handle && pending.correlation == u32(i + 41)
		e.own_slots = sync.atomic_load(&td.database.port.lanes[0].requests.head.value)
		db.probe_end(2, e, td.database.port.in_flight)
	}
	if STREAM_DROP_FIRST != 0 {
		worker_db_begin_shutdown()
		// Leave the other handle live through all three callbacks. Shutdown
		// suppresses requester replies, but not a live subscriber's events.
		if STREAM_DROP_FIRST == 2 do stream_drop(&stream_peer, 2)
		if STREAM_DROP_FIRST == 1 do stream_drop(client, 1)
	}
	if stream_mode == 2 || stream_mode == 4 {
		for worker_db_test_count == 0 {
			assert(worker_wait_io(100 * time.Millisecond) == .NONE)
			_ = worker_db_drain()
		}
		assert(worker_db_test_count == 1)
	}
	if stream_mode == 1 || stream_mode == 2 || stream_mode == 4 do stream_drop(client, 1)
	if stream_mode == 3 do worker_db_begin_shutdown()
	if stream_mode == 2 || stream_mode == 4 do chan.send(db.stream_gate, true)
	if stream_mode != 4 do worker_db_test_pump(t)
	stream_drop(client, 1)
	stream_drop(&stream_peer, 2)
	_server_thread_shutdown(nil)
	assert(td.database.port == nil)
	if stream_mode == 5 do chan.send(db.stream_gate, true)
}

stream_join :: proc(executor: ^db.Executor, path: cstring) {
	e := db.Probe_Event {
		op    = "join",
		start = db.probe_now(),
	}
	p := &executor.ports[0]
	e.own_slots = p.lanes[0].streaming
	e.bytes = p.charged_bytes
	e.found = td.database.port != nil
	assert(p.charged_bytes == 0 && p.lanes[0].streaming == 0 && len(p.orders) == 0)
	store, rc := db.open(path)
	assert(rc == sql.OK)
	defer db.close(&store)
	for id in 1 ..= 2 {
		task, found, status := db.get_task(&store, "worker-sqlite", 0, u64(id))
		assert(status == sql.OK)
		if found do e.counter += u64(id)
		db.destroy_task(&task)
	}
	db.probe_end(2, e, p.in_flight)
}

@(test)
test_stream_timeboxes :: proc(t: ^testing.T) {
	out := os.get_env_alloc("NRC_EXECUTOR_TRACES", context.allocator)
	defer delete(out)
	stream_testing = true
	defer stream_testing = false
	pauses := [6]int{0, 0, 1, 0, 1, 3}
	for mode, trial in ([?]int{0, 1, 2, 3, 4, 5, 0, 1, 3, 0, 0}) {
		if STREAM_DROP_FIRST != 0 && trial != 5 do continue
		stream_mode = mode
		db.probe_contended = trial >= len(pauses)
		db.probe_arrivals = 0
		db.executor_tx.trial = 0
		db.probe_logs = {}
		db.stream_pause_at = pauses[mode]
		db.stream_gate, _ = chan.create_buffered(chan.Chan(bool), 1, context.allocator)
		defer chan.destroy(db.stream_gate)
		worker_db_test_fixture(t, false, fault = .Spool)
		db.probe_flush(t, out, trial)
	}
}
