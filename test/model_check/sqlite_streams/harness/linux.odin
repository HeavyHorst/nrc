package main

import "core:c"
import "core:encoding/endian"
import "core:testing"
import pr "protocol"
import sql "sqlite"
import ws "websocket"
import db "workspace_db"

stream_clients: [2]^NRC_Connection
stream_offsets: [2]int

// Batch real, small dependent pages into the model's 4096-byte spool.
stream_pages :: proc(store: ^db.Store, request: ^db.Request, output: ^db.Command_Output) -> c.int {
	page := request^
	correlation: u32 = request.scope == 0 ? 71 : 93
	for i in 1 ..= 200 {
		buf: [64]byte
		n := pr.serializeListTaskDependentsRequest({task_id = request.scope + u64(i), limit = 1, correlation_id = correlation}, buf[:])
		assert(n > 0)
		page.body = buf[2:n] // Executor requests carry the opcode separately.
		if rc := sqlite_list_task_dependents(store, &page, output); rc != sql.OK do return rc
	}
	return sql.OK
}

stream_submit :: proc(index: int) {
	request := db.Request {
		operation = .Command,
		opcode    = .C_ListTaskDependents,
		scope     = u64(index * 1000),
	}
	assert(worker_db_submit(stream_clients[index], request, index == 0 ? 71 : 93, worker_db_complete_command))
}

stream_sample :: proc(name: string, index, consumed: int) {
	assert(send_queue_len(stream_clients[1 - index]) == 0)
	c := stream_clients[index]
	visible := send_queue_len(c)
	for i in 0 ..< visible {
		item := send_queue_pop(c)
		defer frame_lease_dispose(&item.lease)
		frame := frame_lease_data(item.lease)
		_, offset, err := ws.readFrameHeader(frame)
		assert(err == nil)
		body := frame[offset:]
		assert(len(body) == 36 && pr.get_opcode(body) == .S_TaskDependentsPage && body[18] == 1)
		parent, _ := endian.get_u64(body[10:], .Big)
		assert(parent == u64(index * 1000 + stream_offsets[index] + i + 1))
		correlation, _ := endian.get_u32(body[32:], .Big)
		assert(correlation == (index == 0 ? 71 : 93))
	}
	stream_offsets[index] += consumed
	State :: struct {
		pending, credits, frames, reads, consumed: int,
		charged:                                   bool,
	}
	p := td.database.port
	linux_sample(name, State{len(td.database.pending), p.in_flight, visible, worker_db_test_count, consumed, p.charged_bytes != 0})
}

stream_returned :: proc(correlation: u32, consumed: int) {
	switch correlation {
	case 71:
		stream_sample("ChunkA", 0, consumed)
		if stream_offsets[0] == 64 {
			stream_submit(1)
			stream_sample("SubmitB", 1, 0)
		}
	case 93:
		stream_sample("ChunkB", 1, consumed)
	case 82:
		read := worker_db_test_results[0]
		assert(read.correlation == 82 && read.handle == stream_clients[0].handle && read.found)
		assert(string(read.title[:]) == "task-007")
		stream_sample("Read", 0, consumed)
	case:
		assert(false)
	}
}

stream_run :: proc(t: ^testing.T, path: cstring, a: ^NRC_Connection) {
	store, rc := db.open(path)
	assert(rc == sql.OK && db.begin(&store) == sql.OK)
	for base in ([2]u64{0, 1000}) {
		for i in 1 ..= 200 {
			task := pr.Task {
				id = base + u64(i),
			}
			if task.id == 7 do task.title = transmute([]byte)string("task-007")
			assert(db.put_task(&store, a.workspace_id, &task) == sql.OK)
		}
	}
	assert(db.commit(&store) == sql.OK && db.close(&store) == sql.OK)
	send_queue_init(a)
	b := connection_test_install_fake(
		{
			sock = connection_test_fake_socket(5),
			state = .New,
			workspace_id = a.workspace_id,
			verified_username = "bob",
			authenticated = true,
			init_send_queue = true,
		},
	)
	defer connection_test_uninstall(b)
	a.is_sending, b.is_sending = true, true
	stream_clients = {a, b}
	stream_submit(0)
	assert(worker_db_submit(a, {operation = .Get_Task, task_id = 7}, 82, worker_db_test_callback))
	worker_db_test_pump(t)
	assert(stream_offsets == [2]int{200, 200} && worker_db_test_count == 1)
}

@(test)
test_linux_model :: proc(t: ^testing.T) {
	worker_db_test_fixture(t, true)
}
