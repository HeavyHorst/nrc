package main

import "core:net"
import "core:sys/linux"
import "core:testing"
import "core:time"
import "nbio"
import sql "sqlite"
import db "workspace_db"

commit_writer, commit_peer: ^NRC_Connection
commit_remote, commit_source: net.TCP_Socket
commit_path: cstring
commit_ids: [2]u64
commit_calls: [2]int
commit_eof: bool

commit_client :: proc(sock: net.TCP_Socket, user: string) -> ^NRC_Connection {
	c := connection_test_install_fake(
		{
			sock = sock,
			state = .Idle,
			workspace_id = "worker-sqlite",
			verified_username = user,
			authenticated = true,
			init_send_queue = true,
			track_active_socket = true,
		},
	)
	c.is_sending = true // Inspect the actual WebSocket outbox before transport.
	return c
}

commit_sample :: proc(t: ^testing.T, name: string) {
	State :: struct {
		pending, credits:                                  int,
		charged:                                           bool,
		old_calls, new_calls, replies, errors, broadcasts: int,
	}
	p := td.database.port
	s := State {
		pending   = len(td.database.pending),
		credits   = p.in_flight,
		charged   = p.charged_bytes != 0,
		old_calls = commit_calls[0],
		new_calls = commit_calls[1],
	}
	if commit_writer != nil {
		for send_queue_len(commit_writer) > 0 {
			worker_db_test_created_response(t, commit_writer, 901, 2, 1)
			s.replies += 1
		}
	}
	for send_queue_len(commit_peer) > 0 {
		worker_db_test_created_response(t, commit_peer, 0, u64(commit_calls[0] + commit_calls[1]), u16(commit_calls[1]))
		s.broadcasts += 1
	}
	linux_sample(name, s)
}

commit_submit :: proc(index: int, correlation: u32) {
	worker_db_test_create_request(commit_writer, correlation)
	commit_ids[index] = td.database.next_request
	pending, ok := td.database.pending[commit_ids[index]]
	assert(ok && pending.correlation == correlation && pending.handle == commit_writer.handle)
}

commit_capture :: proc(t: ^testing.T, job: ^db.Completion) {
	index := job.request.request_id == commit_ids[0] ? 0 : 1
	assert(job.request.request_id == commit_ids[index] && job.request.operation == .Create_Task)
	assert(job.result.status == sql.OK && job.result.task.id == u64(index + 1))
	store, rc := db.open(commit_path, read_only = true)
	assert(rc == sql.OK)
	defer db.close(&store)
	task, found, status := db.get_task(&store, "worker-sqlite", 0, job.result.task.id)
	assert(status == sql.OK && found && string(task.title) == "created")
	defer db.destroy_task(&task)
	commit_sample(t, index == 0 ? "Commit" : "CommitNew")
	if index != 0 do return
	// Hold the dequeued job on the worker stack across a real receive EOF.
	old, sock := commit_writer.handle, commit_writer.sock
	schedule_next_recv(commit_writer)
	net.shutdown(commit_remote, .Send)
	for connection_get_by_handle(old) != nil do assert(nbio.tick(&td.io, time.Millisecond) == .NONE)
	assert(commit_eof && connection_get(sock) == nil)
	connection_test_mark_removed(sock)
	commit_writer = nil
	commit_sample(t, "EOF")
	fd, err := linux.fcntl_dupfd_cloexec(linux.Fd(commit_source), linux.F_DUPFD_CLOEXEC, linux.Fd(sock))
	assert(err == .NONE && net.TCP_Socket(fd) == sock)
	commit_writer = commit_client(sock, "alice")
	assert(commit_writer.handle != old)
	commit_submit(1, 901)
	commit_sample(t, "ReuseAndCreate")
}

commit_test: ^testing.T

commit_run :: proc(t: ^testing.T, path: cstring) {
	commit_test, commit_path = t, path
	assert(nbio.pbuf_ring_init(&td.io, 2, allocator = worker_backing_allocator()) == .NONE)
	listener, remote, server, ok := fast_ack_test_accept_loopback_pair(t, &td.io)
	assert(ok)
	defer net.close(listener)
	defer net.close(remote)
	other, peer, source, ready := fast_ack_test_accept_loopback_pair(t, &td.io)
	assert(ready)
	defer net.close(other)
	defer net.close(peer)
	defer net.close(source)
	commit_remote, commit_source = remote, source
	fd, err := linux.fcntl_dupfd_cloexec(linux.Fd(server), linux.F_DUPFD_CLOEXEC, 768)
	assert(err == .NONE)
	net.close(server)
	commit_writer = commit_client(net.TCP_Socket(fd), "alice")
	commit_peer = commit_client(peer, "bob")
	defer connection_test_uninstall(commit_peer)
	subscribe_to_conversation(commit_peer, 0)
	defer unsubscribe_from_conversation(commit_peer, 0)
	commit_submit(0, 703)
	commit_sample(t, "Create")
	worker_db_test_pump(t)
	connection_test_uninstall(commit_writer)
	net.close(net.TCP_Socket(fd))
}

@(test)
test_linux_model :: proc(t: ^testing.T) {
	worker_db_test_fixture(t, false)
}
