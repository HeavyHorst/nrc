package main

import "core:container/queue"
import "core:encoding/endian"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:os"
import "core:strings"
import "core:testing"
import hgl "hegel"
import pr "protocol"
import sql "sqlite"
import db "workspace_db"

when NRC_SIMULATION {
	// A disconnected rejection produces no frames. Count callback entry by the
	// executor's request ID before forwarding to the registered handler.
	Sim_Commit_Request :: struct {
		id:       u64,
		callback: Worker_DB_Callback,
		calls:    int,
	}

	@(thread_local)
	sim_commit_requests: [2]Sim_Commit_Request

	sim_commit_track :: proc(index: int, id: u64) {
		pending, ok := td.database.pending[id]
		assert(ok)
		sim_commit_requests[index] = {id, pending.callback, 0}
		pending.callback = sim_commit_callback
		td.database.pending[id] = pending
	}

	sim_commit_callback :: proc(c: ^NRC_Connection, correlation: u32, job: ^db.Completion) {
		for &request in sim_commit_requests {
			if request.id != job.request.request_id do continue
			request.calls += 1
			request.callback(c, correlation, job)
			return
		}
		panic("untracked completion request")
	}

	// Observe the worker port and decoded client output, not the expected schedule.
	sim_commit_observe :: proc(trace: ^strings.Builder, sim: ^Sim_Runtime, writer, peer: net.TCP_Socket, action: string) {
		if trace == nil do return
		port := td.database.port
		State :: struct {
			pending, credits, replies, errors, broadcasts: int,
			old_calls, new_calls:                          int,
			charged:                                       bool,
		}
		model_observe(
			trace,
			action,
			State {
				len(td.database.pending),
				port.in_flight,
				nrc_sim_client_opcode_count(sim, writer, .S_TaskCreated),
				nrc_sim_client_opcode_count(sim, writer, .S_TaskListResponse),
				nrc_sim_client_opcode_count(sim, peer, .S_TaskCreated),
				sim_commit_requests[0].calls,
				sim_commit_requests[1].calls,
				port.charged_bytes != 0,
			},
		)
	}

	@(test)
	test_simulation_task_commit_across_socket_reuse :: proc(t: ^testing.T) {
		dir := os.get_env_alloc("NRC_COMPLETION_TRACES", context.allocator)
		defer delete(dir)
		// Capture precedes delivery. Either can fall before EOF, during close or after reuse.
		boundaries := [?][2]int{{0, 0}, {0, 1}, {0, 2}, {1, 1}, {1, 2}, {2, 2}}
		for scenario in 0 ..< 2 * len(boundaries) {
			rejected := scenario >= len(boundaries)
			capture_at, deliver_at := expand_values(boundaries[scenario % len(boundaries)])
			log := strings.builder_make()
			defer strings.builder_destroy(&log)
			trace := dir == "" ? (^strings.Builder)(nil) : &log
			ctx: Sim_Test_Context
			simulation_test_begin(&ctx)
			defer simulation_test_end(&ctx)
			workspace :: "commit-reuse"
			database := simulation_test_start_db(workspace)
			defer simulation_test_stop_db(database)
			writer := simulation_test_install_client(&ctx.sim, 0, workspace, "alice", true)
			peer := simulation_test_install_client(&ctx.sim, 1, workspace, "bob", true)
			ctx.conns[0], ctx.conns[1] = writer, peer
			subscribe_to_conversation(peer, 0)
			testing.expect(t, simulation_test_publish_output(&ctx.sim))
			nrc_sim_clear_inboxes(&ctx.sim)
			baseline := sim_worker_quiescence_baseline()
			old, sock := writer.handle, writer.sock
			if rejected {
				buf: [64]byte
				n := pr.serializeDeleteTaskRequest(0, 99, buf[:], 703)
				process_protocol_payload(writer, buf[:n])
			} else {
				worker_db_test_create_request(writer, 703)
			}
			original_id := td.database.next_request
			sim_commit_requests = {}
			sim_commit_track(0, original_id)
			replacement_id: u64
			sim_commit_observe(trace, &ctx.sim, sock, peer.sock, rejected ? "DeleteMissing" : "Create")

			for phase in 0 ..= 3 {
				if phase == 1 {
					testing.expect(t, nrc_sim_enqueue_receive(&ctx.sim, writer, nil))
					ids := [1]u64{ctx.sim.world.next_event_id}
					testing.expect(t, sim_world_dispatch_callback_wave(&ctx.sim.world, ids[:]))
					sim_commit_observe(trace, &ctx.sim, sock, peer.sock, "EOF")
				}
				if phase == 2 {
					testing.expect(t, nrc_sim_run_next_close_completion(&ctx.sim))
					connection_test_live_count -= 1
					writer = simulation_test_install_client(&ctx.sim, 0, workspace, "alice", true)
					ctx.conns[0] = writer
					testing.expect(t, writer.handle != old && connection_get_by_handle(old) == nil)
					testing.expect_value(t, len(td.database.pending), deliver_at == 2 ? 1 : 0)
					worker_db_test_create_request(writer, 901)
					replacement_id = td.database.next_request
					sim_commit_track(1, replacement_id)
					sim_commit_observe(trace, &ctx.sim, sock, peer.sock, "ReuseAndCreate")
				}
				if phase == capture_at || phase == 3 {
					_ = simulation_test_capture_db(t, &ctx.sim)
					world := &ctx.sim.world
					job := world.events[nrc_sim_db_event_index(world)].payload.(Sim_DB_Completion).job
					testing.expect_value(t, job.request.request_id, phase == 3 ? replacement_id : original_id)
					testing.expect_value(t, job.result.status, sql.OK)
					if rejected && phase != 3 {
						if !testing.expect(t, job.request.opcode == .C_DeleteTask && job.result.command.count == 1) do return
						response, err := pr.parseTaskListResponse(job.result.command.frames[0].payload, nil, nil)
						testing.expect(t, err == nil && !response.success && string(response.error) == "Task not found")
					} else {
						testing.expect(t, job.request.operation == .Create_Task && job.result.task.id == (phase == 3 && !rejected ? 2 : 1))
					}
					probe, rc := db.open(database.path, read_only = true)
					if !testing.expect_value(t, rc, sql.OK) do return
					defer db.close(&probe)
					// After reuse the executor may already have committed both writes.
					if phase == 2 && rejected {
						sqlite_projection_test_assert(t, &probe, "SELECT count(*) BETWEEN 0 AND 1 AND count(*)=(SELECT count(*) FROM history) FROM tasks")
					} else if phase == 2 {
						sqlite_projection_test_assert(t, &probe, "SELECT count(*) BETWEEN 1 AND 2 AND count(*)=(SELECT count(*) FROM history) FROM tasks")
					} else if rejected && phase != 3 {
						sqlite_projection_test_assert(t, &probe, "SELECT (SELECT count(*) FROM tasks)=0 AND (SELECT count(*) FROM history)=0")
					} else if rejected || phase != 3 {
						sqlite_projection_test_assert(t, &probe, "SELECT (SELECT count(*) FROM tasks)=1 AND (SELECT count(*) FROM history)=1")
					} else {
						sqlite_projection_test_assert(t, &probe, "SELECT (SELECT count(*) FROM tasks)=2 AND (SELECT count(*) FROM history)=2")
					}
					sim_commit_observe(trace, &ctx.sim, sock, peer.sock, phase == 3 ? "CommitNew" : (rejected ? "Reject" : "Commit"))
					testing.expect_value(t, nrc_sim_client_frame_count(&ctx.sim, sock), 0)
					testing.expect_value(t, nrc_sim_client_frame_count(&ctx.sim, peer.sock), 0)
				}
				if phase != deliver_at && phase != 3 do continue
				testing.expect(t, sim_world_run_runnable_rank(&ctx.sim.world, 0, .DB_Completion))
				testing.expect_value(t, sim_commit_requests[0].calls, 1)
				testing.expect_value(t, sim_commit_requests[1].calls, phase == 3 ? 1 : 0)
				testing.expect(t, simulation_test_publish_output(&ctx.sim))
				sim_commit_observe(trace, &ctx.sim, sock, peer.sock, phase == 3 ? "DeliverNew" : "DeliverOld")
				sim_check_commit_output(t, &ctx.sim, sock, peer.sock, phase, rejected)
				nrc_sim_clear_inboxes(&ctx.sim)
			}
			testing.expect(t, !sim_world_run_runnable_rank(&ctx.sim.world, 0, .DB_Completion))
			model_save(t, dir, scenario, log)
			testing.expect(t, td.database.port.in_flight == 0 && td.database.port.charged_bytes == 0)
			handles := [2]Connection_Handle{writer.handle, peer.handle}
			testing.expect_value(t, sim_worker_quiescence_reason(handles[:], baseline), "")
		}
	}

	sim_check_commit_output :: proc(t: ^testing.T, sim: ^Sim_Runtime, sock, peer: net.TCP_Socket, phase: int, rejected: bool) {
		for recipient in ([2]net.TCP_Socket{sock, peer}) {
			if recipient == sock && (phase == 1 || phase == 2) || recipient == peer && rejected && phase != 3 {
				testing.expect_value(t, nrc_sim_client_frame_count(sim, recipient), 0)
				continue
			}
			testing.expect_value(t, nrc_sim_client_frame_count(sim, recipient), 1)
			if rejected && phase == 0 {
				testing.expect_value(t, nrc_sim_client_opcode_count(sim, recipient, .S_TaskListResponse), 1)
				payload, found := nrc_sim_client_find_payload_by_opcode(sim, recipient, .S_TaskListResponse)
				if !testing.expect(t, found) do return
				response, err := pr.parseTaskListResponse(payload, nil, nil)
				testing.expect(t, err == nil && !response.success && response.correlation_id == 703 && string(response.error) == "Task not found")
				continue
			}
			testing.expect_value(t, nrc_sim_client_opcode_count(sim, recipient, .S_TaskCreated), 1)
			payload, found := nrc_sim_client_find_payload_by_opcode(sim, recipient, .S_TaskCreated)
			if !testing.expect(t, found) do return
			attachments: [pr.MAX_ATTACHMENTS_PER_TASK]pr.Attachment
			created, err := pr.parseTaskCreated(payload, attachments[:])
			testing.expect_value(t, err, nil)
			correlation := phase == 3 ? u32(901) : u32(703)
			testing.expect_value(t, created.correlation_id, recipient == sock ? correlation : u32(0))
			testing.expect(t, created.task.id == (phase == 3 && !rejected ? 2 : 1) && string(created.task.title) == "created")
		}
	}

	@(test)
	test_hegel_sqlite_commit_interleavings :: proc(t: ^testing.T) {
		if !hgl.can_run() do return
		result, err := hgl.run(prop_sqlite_commit_interleavings, t, {test_cases = 32})
		testing.expectf(t, err == nil, "SQLite commits: err=%v interesting=%v", err, result.interesting_test_cases)
	}

	prop_sqlite_commit_interleavings :: proc(tc: ^hgl.Test_Case, user: rawptr) -> hgl.Body_Result {
		// Draw boundaries in the ordered writer lane, not wall-clock delays.
		count, err := hgl.draw_i64(tc, 1, db.CONNECTION_MAX_REQUESTS)
		if err == .Stop_Test do return hgl.abort()
		if err != nil do return hgl.interesting("draw write count")
		eof, eof_err := hgl.draw_i64(tc, 0, count)
		if eof_err == .Stop_Test do return hgl.abort()
		if eof_err != nil do return hgl.interesting("draw EOF boundary")
		reuse, reuse_err := hgl.draw_i64(tc, eof, count)
		if reuse_err == .Stop_Test do return hgl.abort()
		if reuse_err != nil do return hgl.interesting("draw socket reuse boundary")
		if tc.is_final do fmt.eprintf("SQLite writes=%d EOF after=%d reuse after=%d\n", count, eof, reuse)

		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		workspace :: "commit-interleaving"
		database := simulation_test_start_db(workspace)
		defer simulation_test_stop_db(database)
		sim := &ctx.sim
		writer := simulation_test_install_client(sim, 0, workspace, "alice", true)
		peer := simulation_test_install_client(sim, 1, workspace, "bob", true)
		ctx.conns[0], ctx.conns[1] = writer, peer
		subscribe_to_conversation(peer, 0)
		if !simulation_test_publish_output(sim) do return hgl.interesting("publish subscription")
		nrc_sim_clear_inboxes(sim)
		baseline := sim_worker_quiescence_baseline()
		old := writer.handle
		sock := writer.sock
		for i in 0 ..< count do worker_db_test_create_request(writer, 301 + u32(i))
		if len(td.database.pending) != int(count) do return hgl.interesting("admit original writes")
		for i in 0 ..= count {
			// Hold the next old completion across the chosen transport events.
			if i < count do _ = simulation_test_capture_db((^testing.T)(user), sim)
			if i == eof {
				if !nrc_sim_enqueue_receive(sim, writer, nil) || !sim_world_dispatch_callback_wave(&sim.world, []u64{sim.world.next_event_id}) {
					return hgl.interesting("dispatch writer EOF")
				}
			}
			if i == reuse {
				if !nrc_sim_run_next_close_completion(sim) do return hgl.interesting("complete writer close")
				connection_test_live_count -= 1
				writer = simulation_test_install_client(sim, 0, workspace, "alice", true)
				ctx.conns[0] = writer
				if writer.handle == old || connection_get_by_handle(old) != nil do return hgl.interesting("writer generation survived close")
				worker_db_test_create_request(writer, 901)
			}
			remaining := int(count - i) + (i >= reuse ? 1 : 0)
			if len(td.database.pending) != remaining || worker_db_drain() do return hgl.interesting("write escaped scheduler")
			if i == count do _ = simulation_test_capture_db((^testing.T)(user), sim)
			if !sim_world_run_runnable_rank(&sim.world, 0, .DB_Completion) || !simulation_test_publish_output(sim) {
				return hgl.interesting("publish write")
			}
			if tc.is_final do fmt.eprintf("completion=%d pending=%d\n", i, len(td.database.pending))
			if len(td.database.pending) != remaining - 1 || td.database.port.in_flight != remaining - 1 do return hgl.interesting("write credit imbalance")
			for recipient in ([2]type_of(sock){peer.sock, sock}) {
				want := recipient == peer.sock || i < eof || i == count
				if nrc_sim_client_opcode_count(sim, recipient, .S_TaskCreated) != (want ? 1 : 0) do return hgl.interesting("missing, duplicate or stale creation")
				if !want do continue
				payload, _ := nrc_sim_client_find_payload_by_opcode(sim, recipient, .S_TaskCreated)
				attachments: [pr.MAX_ATTACHMENTS_PER_TASK]pr.Attachment
				created, parse_err := pr.parseTaskCreated(payload, attachments[:])
				correlation := i == count ? u32(901) : 301 + u32(i)
				if parse_err != nil || created.task.id != u64(i + 1) || created.correlation_id != (recipient == sock ? correlation : 0) {
					return hgl.interesting("write reordered or wrong correlation")
				}
			}
			nrc_sim_clear_inboxes(sim)
		}
		if td.database.port.charged_bytes != 0 do return hgl.interesting("write bytes retained")
		if reason := sim_worker_quiescence_reason([]Connection_Handle{writer.handle, peer.handle}, baseline); reason != "" do return hgl.interesting(reason)
		return hgl.valid()
	}

	@(test)
	test_hegel_sqlite_multi_worker_interleavings :: proc(t: ^testing.T) {
		if !hgl.can_run() do return
		result, err := hgl.run(prop_sqlite_multi_worker_interleavings, t, {test_cases = 32})
		testing.expectf(t, err == nil, "SQLite workers: err=%v interesting=%v", err, result.interesting_test_cases)
	}

	prop_sqlite_multi_worker_interleavings :: proc(tc: ^hgl.Test_Case, user: rawptr) -> hgl.Body_Result {
		// Merge two ordered writer queues. Only their heads are eligible.
		lanes := [2][]int{{0, 2, 0}, {1, 1}}
		order: [5]int
		left := [2]int{len(lanes[0]), len(lanes[1])}
		for &owner in order {
			if left[0] > 0 && left[1] > 0 {
				draw, err := hgl.draw_i64(tc, 0, 1)
				if err == .Stop_Test do return hgl.abort()
				if err != nil do return hgl.interesting("draw SQLite owner")
				owner = int(draw)
			} else {
				owner = left[0] == 0 ? 1 : 0
			}
			left[owner] -= 1
		}
		eof, eof_err := hgl.draw_i64(tc, 0, len(order))
		if eof_err == .Stop_Test do return hgl.abort()
		if eof_err != nil do return hgl.interesting("draw disconnect boundary")
		fault, fault_err := hgl.draw_i64(tc, 0, 1)
		if fault_err == .Stop_Test do return hgl.abort()
		if fault_err != nil do return hgl.interesting("draw constraint fault")
		if tc.is_final do fmt.eprintf("SQLite workers=%v EOF before=%d constraint=%d\n", order, eof, fault)

		// Two independent shards on worker 0 and a third on worker 1. Request
		// IDs and task IDs deliberately overlap across the two ports.
		workspaces := [?]string{"multi_worker_alpha", "multi_worker_gamma", "multi_worker_beta"}
		actors := [?]string{"alice", "bob", "carol"}
		dir, dir_err := os.make_directory_temp("", "nrc-sim-workers-", context.allocator)
		assert(dir_err == nil)
		defer delete(dir)
		defer os.remove_all(dir)
		paths: [LOGICAL_SHARD_COUNT]cstring
		shards: [3]int
		defer for shard in shards do delete(paths[shard])
		for workspace, i in workspaces {
			shard := int(shard_for_workspace(transmute([]byte)workspace))
			assert(shard % SIM_MULTI_WORKER_COUNT == i % 2 && paths[shard] == nil)
			shards[i] = shard
			name := fmt.aprintf("%s/%d.db", dir, shard)
			defer delete(name)
			paths[shard] = strings.clone_to_cstring(name)
		}
		executor, start_err := db.start_executor(
			paths[:],
			SIM_MULTI_WORKER_COUNT,
			8,
			mem.Megabyte,
			4096,
			worker_backing_allocator(),
			create_databases = true,
			command_handler = sqlite_execute_command,
		)
		assert(start_err == .None)
		ctx := new(Sim_Multi_Worker_Test_Context)
		defer free(ctx)
		sim_multi_worker_test_begin(ctx, nil)
		sim := &ctx.sim
		socks: [6]net.TCP_Socket
		writers: [3]^NRC_Connection
		baseline: [2]Sim_Quiescence_Baseline
		for worker in 0 ..< SIM_MULTI_WORKER_COUNT {
			sim_multi_worker_move_into_tls(ctx, worker)
			worker_db_attach(&executor.ports[worker])
			append(&sim.world.db_workers, worker)
			for workspace, i in workspaces {
				if i % 2 != worker do continue
				writers[i] = simulation_test_install_client(sim, 2 * i, workspace, actors[i], true)
				peer := simulation_test_install_client(sim, 2 * i + 1, workspace, "observer", true)
				socks[2 * i], socks[2 * i + 1] = writers[i].sock, peer.sock
				subscribe_to_conversation(peer, 0)
			}
			_, ok := worker_finish_callback_wave()
			assert(ok)
			sim_multi_worker_move_out_of_tls(ctx)
		}
		defer {
			for worker in 0 ..< SIM_MULTI_WORKER_COUNT {
				sim_multi_worker_move_into_tls(ctx, worker)
				worker_db_begin_shutdown()
				for len(td.database.pending) > 0 do _ = worker_db_drain()
				worker_db_detach()
				sim_multi_worker_move_out_of_tls(ctx)
			}
			db.join_executor(executor)
			db.destroy_executor(executor)
			sim_multi_worker_test_end(ctx, socks[:])
		}
		nrc_sim_run_all_send_completions(sim)
		nrc_sim_clear_inboxes(sim)
		if fault == 1 {
			store, rc := db.open(paths[shards[2]])
			assert(rc == sql.OK)
			defer db.close(&store)
			rc = sql.exec(store.db, "CREATE TRIGGER reject_task BEFORE INSERT ON tasks BEGIN SELECT RAISE(ABORT,'injected'); END", nil, nil, nil)
			assert(rc == sql.OK)
		}
		for lane, worker in lanes {
			sim_multi_worker_move_into_tls(ctx, worker)
			defer sim_multi_worker_move_out_of_tls(ctx)
			baseline[worker] = sim_worker_quiescence_baseline()
			for i, n in lane do worker_db_test_create_request(writers[i], u32(100 * (worker + 1) + n))
			if len(td.database.pending) != len(lane) do return hgl.interesting("multi-worker admission")
		}

		positions: [2]int
		created: [3]u64
		replaced := -1
		for owner, step in order {
			// Hold the other port's head across as many deliveries as the
			// schedule allows. Never poll a second result from a held port.
			for lane, worker in lanes {
				if positions[worker] == len(lane) do continue
				sim_multi_worker_move_into_tls(ctx, worker)
				defer sim_multi_worker_move_out_of_tls(ctx)
				if nrc_sim_db_event_index(&sim.world) < 0 do _ = simulation_test_capture_db((^testing.T)(user), sim)
				if worker_db_drain() do return hgl.interesting("held completion escaped scheduler")
			}
			if step == int(eof) {
				replaced = owner
				old := writers[owner].handle
				sim_multi_worker_move_into_tls(ctx, owner)
				queued := nrc_sim_enqueue_receive(sim, writers[owner], nil)
				sim_multi_worker_move_out_of_tls(ctx)
				if !queued || !sim_world_dispatch_callback_wave(&sim.world, []u64{sim.world.next_event_id}) || !nrc_sim_run_next_close_completion(sim) {
					return hgl.interesting("multi-worker EOF")
				}
				sim_multi_worker_move_into_tls(ctx, owner)
				defer sim_multi_worker_move_out_of_tls(ctx)
				connection_test_live_count -= 1
				writers[owner] = simulation_test_install_client(sim, 2 * owner, workspaces[owner], actors[owner], true)
				if writers[owner].handle == old || connection_get_by_handle(old) != nil do return hgl.interesting("stale worker generation")
			}
			i := lanes[owner][positions[owner]]
			correlation := u32(100 * (owner + 1) + positions[owner])
			index := sim_multi_worker_owned_event_index(&sim.world, .DB_Completion, owner)
			if index < 0 || !sim_world_dispatch_event(&sim.world, index) do return hgl.interesting("dispatch worker completion")
			nrc_sim_run_all_send_completions(sim)
			positions[owner] += 1
			for lane, worker in lanes {
				remaining := len(lane) - positions[worker]
				state := &ctx.workers[worker].thread.database
				if len(state.pending) != remaining || state.port.in_flight != remaining || (state.port.charged_bytes == 0) != (remaining == 0) {
					return hgl.interesting("wrong worker credits")
				}
			}
			failed := fault == 1 && i == 2
			if !failed do created[i] += 1
			for sock, client in socks {
				writer := client % 2 == 0
				want := client / 2 == i && (writer ? i != replaced : !failed)
				if nrc_sim_client_frame_count(sim, sock) != (want ? 1 : 0) do return hgl.interesting("cross-workspace, missing or stale delivery")
				if !want do continue
				payload, ok := nrc_sim_frame_protocol_payload(nrc_sim_client_frame(sim, sock, 0))
				if !ok do return hgl.interesting("invalid worker frame")
				if failed {
					reply, err := pr.parseTaskListResponse(payload, nil, nil)
					if err != nil || reply.success || reply.correlation_id != correlation do return hgl.interesting("constraint failure misrouted")
				} else {
					attachments: [pr.MAX_ATTACHMENTS_PER_TASK]pr.Attachment
					reply, err := pr.parseTaskCreated(payload, attachments[:])
					if err != nil ||
					   reply.task.id != created[i] ||
					   string(reply.task.created_by) != actors[i] ||
					   reply.correlation_id != (writer ? correlation : 0) {
						return hgl.interesting("wrong worker reply or broadcast")
					}
				}
			}
			nrc_sim_clear_inboxes(sim)
		}

		// Both workers stop with one captured and one uncaptured read each.
		worker_db_test_count = 0
		for worker in 0 ..< SIM_MULTI_WORKER_COUNT {
			sim_multi_worker_move_into_tls(ctx, worker)
			defer sim_multi_worker_move_out_of_tls(ctx)
			for id in 1 ..= 2 {
				get := db.Request {
					operation = .Get_Task,
					shard     = shards[worker],
					task_id   = u64(id),
				}
				if !worker_db_submit(writers[worker], get, u32(10 * worker + id), worker_db_test_callback) do return hgl.interesting("shutdown read refused")
			}
			_ = simulation_test_capture_db((^testing.T)(user), sim)
			worker_db_begin_shutdown()
		}
		for worker in ([2]int{order[0], 1 - order[0]}) {
			sim_multi_worker_move_into_tls(ctx, worker)
			defer sim_multi_worker_move_out_of_tls(ctx)
			before := worker_db_test_count
			for len(td.database.pending) > 0 do _ = worker_db_drain()
			if worker_db_test_count != before + 2 || td.database.port.in_flight != 0 || td.database.port.charged_bytes != 0 do return hgl.interesting("shutdown credits retained")
			for result, n in worker_db_test_results[before:before + 2] {
				if result.handle != {} || result.status != sql.OK || !result.found || result.correlation != u32(10 * worker + n + 1) do return hgl.interesting("shutdown read routing")
			}
			handles: [4]Connection_Handle
			count := 0
			for sock, client in socks {
				if client / 2 % 2 != worker do continue
				handles[count] = connection_get(sock).handle
				count += 1
			}
			if reason := sim_worker_quiescence_reason(handles[:count], baseline[worker]); reason != "" do return hgl.interesting(reason)
		}
		if len(sim.world.events) != 0 do return hgl.interesting("worker events retained")
		return hgl.valid()
	}

	@(test)
	test_hegel_sqlite_authorization_interleavings :: proc(t: ^testing.T) {
		if !hgl.can_run() do return
		result, err := hgl.run(prop_sqlite_authorization_interleavings, t, {test_cases = 16})
		testing.expectf(t, err == nil, "SQLite authorization: err=%v interesting=%v", err, result.interesting_test_cases)
	}

	Sim_Auth_Change :: enum {
		Logout,
		Pending,
		Closing,
		Workspace,
		Username,
		Subject,
		Type,
		Read,
		Service,
		Admin,
		Bot,
		Reconnect,
	}
	Sim_Auth_Changes :: bit_set[Sim_Auth_Change;u16]

	sim_auth_reply :: proc(c: ^NRC_Connection, correlation: u32, job: ^db.Completion) {
		worker_db_test_callback(c, correlation, job)
		worker_db_complete_command(c, correlation, job)
	}

	prop_sqlite_authorization_interleavings :: proc(tc: ^hgl.Test_Case, user: rawptr) -> hgl.Body_Result {
		mask, err := hgl.draw_i64(tc, 0, (1 << (uint(max(Sim_Auth_Change)) + 1)) - 1)
		if err == .Stop_Test do return hgl.abort()
		if err != nil do return hgl.interesting("draw permission changes")
		start, start_err := hgl.draw_i64(tc, 0, 2)
		if start_err == .Stop_Test do return hgl.abort()
		if start_err != nil do return hgl.interesting("draw revocation boundary")
		end, end_err := hgl.draw_i64(tc, start + 1, 3)
		if end_err == .Stop_Test do return hgl.abort()
		if end_err != nil do return hgl.interesting("draw restoration boundary")
		combined := transmute(Sim_Auth_Changes)u16(mask)
		if tc.is_final do fmt.eprintf("SQLite changes=%v revoked=[%d,%d)\n", combined, start, end)

		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		workspace :: "auth-fence"
		database := simulation_test_start_db(workspace)
		defer simulation_test_stop_db(database)
		sim := &ctx.sim
		client := simulation_test_install_client(sim, 0, workspace, "alice", true)
		ctx.conns[0] = client
		baseline := sim_worker_quiescence_baseline()
		// Pin every single guard even when a seed only generates compound changes.
		cases: [int(max(Sim_Auth_Change)) + 3]Sim_Auth_Changes
		for change in Sim_Auth_Change do cases[int(change)] = {change}
		cases[len(cases) - 1] = combined
		for changes in cases {
			service := .Service in changes || .Read in changes
			access := pr.CHRONICLE_ACCESS_READ | (service ? pr.CHRONICLE_ACCESS_SERVICE : u8(0))
			client.verified_subject = "original-subject"
			client.chronicle_access = access
			client.portal_account_admin = true
			client.portal_account_bot = true
			client.user_type = service ? .Bot : .User
			original := client.handle
			worker_db_test_count = 0
			for i in 0 ..< 3 {
				wire: [512]byte
				correlation := u32(701 + i)
				request := db.Request {
					operation = .Command,
					shard     = database.shard,
				}
				if service {
					request.opcode = .C_Chronicle
					n := pr.serializeChronicleRequest({op = "gaps", limit = 1}, correlation, wire[:])
					request.body = wire[2:n]
				} else {
					request.opcode = .C_PortalAccount
					n := copy(wire[:], `{"op":"list"}`)
					endian.put_u32(wire[n:], .Big, correlation)
					request.body = wire[:n + 4]
				}
				if !worker_db_submit(client, request, correlation, sim_auth_reply) do return hgl.interesting("authorization read refused")
			}
			for i in 0 ..< 3 {
				_ = simulation_test_capture_db((^testing.T)(user), sim)
				job := sim.world.events[nrc_sim_db_event_index(&sim.world)].payload.(Sim_DB_Completion).job
				if job.result.status != sql.OK || job.result.command.count != 1 do return hgl.interesting("missing authorized result")
				frame := job.result.command.frames[0].payload
				id, ok := endian.get_u32(frame[2:], .Big)
				if !ok || id != u32(701 + i) || pr.get_opcode(frame) != (service ? pr.Opcode.S_Chronicle : pr.Opcode.S_PortalAccount) || !strings.contains(string(frame[6:]), `"status":"ok"`) do return hgl.interesting("invalid authorized result")
				if i == int(start) && .Reconnect in changes {
					if !nrc_sim_enqueue_receive(sim, client, nil) || !nrc_sim_run_next_receive(sim) || !nrc_sim_run_next_close_completion(sim) do return hgl.interesting("authorization EOF")
					connection_test_live_count -= 1
					client = simulation_test_install_client(sim, 0, workspace, "alice", true)
					ctx.conns[0] = client
					if client.handle == original do return hgl.interesting("reused connection generation")
				}
				active := i >= int(start) && i < int(end)
				current := active ? changes : Sim_Auth_Changes{}
				client.authenticated = .Logout not_in current
				client.state = .Pending in current ? .Pending : (.Closing in current ? .Will_Close : .Idle)
				client.workspace_id = .Workspace in current ? "other" : workspace
				client.verified_username = .Username in current ? "mallory" : "alice"
				client.verified_subject = .Subject in current ? "other-subject" : "original-subject"
				client.user_type = service != (.Type in current) ? .Bot : .User
				client.chronicle_access = access
				if .Read in current do client.chronicle_access &~= pr.CHRONICLE_ACCESS_READ
				if .Service in current do client.chronicle_access &~= pr.CHRONICLE_ACCESS_SERVICE
				client.portal_account_admin = .Admin not_in current
				client.portal_account_bot = .Bot not_in current
				if !sim_world_run_runnable_rank(&sim.world, 0, .DB_Completion) do return hgl.interesting("dispatch authorization read")
				client.authenticated, client.state = true, .Idle
				client.workspace_id, client.verified_username = workspace, "alice"
				if !simulation_test_publish_output(sim) do return hgl.interesting("flush authorization read")
				// Restoring rights can admit later replies, but never revives the old transport.
				allowed := (!active || changes == {}) && !(i >= int(start) && .Reconnect in changes)
				result := worker_db_test_results[i]
				if worker_db_test_count != i + 1 ||
				   result.correlation != u32(701 + i) ||
				   result.handle != (allowed ? original : Connection_Handle{}) ||
				   nrc_sim_client_frame_count(sim, client.sock) != int(allowed) {
					if tc.is_final do fmt.eprintf("changes=%v reply=%d allowed=%v\n", changes, i, allowed)
					return hgl.interesting("SQLite authorization recipient mismatch")
				}
				nrc_sim_clear_inboxes(sim)
			}
			if td.database.port.in_flight != 0 || td.database.port.charged_bytes != 0 do return hgl.interesting("authorization credits retained")
			if reason := sim_worker_quiescence_reason([]Connection_Handle{client.handle}, baseline); reason != "" do return hgl.interesting(reason)
		}
		return hgl.valid()
	}

	@(test)
	test_hegel_sqlite_post_commit_faults :: proc(t: ^testing.T) {
		if !hgl.can_run() do return
		result, err := hgl.run(prop_sqlite_post_commit_faults, t, {test_cases = 32})
		testing.expectf(t, err == nil, "SQLite delivery: err=%v interesting=%v", err, result.interesting_test_cases)
	}

	// The fixture uses the correlation as the one-based chunk to fault.
	sim_sqlite_fault_callback :: proc(c: ^NRC_Connection, correlation: u32, job: ^db.Completion) {
		worker_db_test_count += 1
		if worker_db_test_count != int(correlation) {
			worker_db_complete_command(c, correlation, job)
			return
		}
		fault := Worker_DB_Test_Fault(job.request.task_id)
		if fault == .Snapshot {
			conv := get_conversation(get_workspace(job.request.workspace), 0)
			resize(&conv.subscriber_entries, MAX_ROOM_USERS + 1)
		}
		worker_db_test_deliver_fault(c, correlation, job, fault)
	}

	prop_sqlite_post_commit_faults :: proc(tc: ^hgl.Test_Case, user: rawptr) -> hgl.Body_Result {
		kind, err := hgl.draw_i64(tc, i64(Worker_DB_Test_Fault.Spool), i64(Worker_DB_Test_Fault.Read_Only))
		if err == .Stop_Test do return hgl.abort()
		if err != nil do return hgl.interesting("draw delivery fault")
		fault := Worker_DB_Test_Fault(kind)
		chunk, chunk_err := hgl.draw_i64(tc, 1, 3)
		if chunk_err == .Stop_Test do return hgl.abort()
		if chunk_err != nil do return hgl.interesting("draw fault chunk")
		peers, peer_err := hgl.draw_i64(tc, 1, 4)
		if peer_err == .Stop_Test do return hgl.abort()
		if peer_err != nil do return hgl.interesting("draw subscriber count")
		close_oom, close_err := hgl.draw_i64(tc, 0, 1)
		if close_err == .Stop_Test do return hgl.abort()
		if close_err != nil do return hgl.interesting("draw close queue failure")
		if tc.is_final do fmt.eprintf("SQLite fault=%v chunk=%d subscribers=%d close_oom=%d\n", fault, chunk, peers, close_oom)

		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		workspace :: "delivery-fault"
		database := simulation_test_start_db(workspace, worker_db_test_spool_command)
		defer simulation_test_stop_db(database)
		sim := &ctx.sim
		read := fault == .Read_Only
		// Keep one non-subscriber in the workspace and one subscriber outside it.
		other := int(peers) + 2
		clients := ctx.conns[:other + 1]
		handles: [SIM_TEST_MAX_CLIENTS]Connection_Handle
		for &client, i in clients {
			client = simulation_test_install_client(sim, i, i == other ? "unaffected" : workspace, i == 0 ? "alice" : "bob", true)
			handles[i] = client.handle
			if i != 0 && i != other - 1 do subscribe_to_conversation(client, 0)
		}
		if !simulation_test_publish_output(sim) do return hgl.interesting("publish fault subscriptions")
		nrc_sim_clear_inboxes(sim)
		baseline := sim_worker_quiescence_baseline()
		worker_db_test_count = 0
		request := db.Request {
			operation = .Command,
			shard     = database.shard,
			task_id   = u64(fault),
		}
		if read do request.opcode = .C_QueryTasks
		if !worker_db_submit(clients[0], request, u32(chunk), sim_sqlite_fault_callback) do return hgl.interesting("submit fault command")

		// A truncated spool fails on the next read. OOM fails on this chunk.
		prefix := int(chunk) - (fault == .Spool ? 0 : 1)
		frames := 0
		t := (^testing.T)(user)
		for _ in 0 ..< prefix {
			_ = simulation_test_capture_db(t, sim)
			job := sim.world.events[nrc_sim_db_event_index(&sim.world)].payload.(Sim_DB_Completion).job
			n := job.result.command.count
			if job.result.status != sql.OK || n <= 0 || !job.result.command.more do return hgl.interesting("missing pre-fault chunk")
			if !sim_world_run_runnable_rank(&sim.world, 0, .DB_Completion) || !simulation_test_publish_output(sim) do return hgl.interesting("publish prefix")
			if td.database.port.in_flight != 1 || td.database.port.charged_bytes == 0 do return hgl.interesting("early release of stream credits")
			for client, i in clients {
				want := read || fault == .Requester ? i == 0 : i > 0 && i < other - 1
				if nrc_sim_client_frame_count(sim, client.sock) != (want ? n : 0) do return hgl.interesting("wrong prefix audience")
				if !want do continue
				for j in 0 ..< n {
					body, ok := nrc_sim_frame_protocol_payload(nrc_sim_client_frame(sim, client.sock, j))
					msg, parse_err := pr.parseAssetDeletedMessage(body)
					if !ok || parse_err != nil || msg.asset_id != u64(frames + j + 1) do return hgl.interesting("wrong prefix order")
				}
			}
			frames += n
			nrc_sim_clear_inboxes(sim)
		}
		if close_oom == 1 {
			// Immediate requester detach must not interrupt the workspace sweep.
			queue.destroy(&clients[0].priority_queue)
			queue.init_from_slice(&clients[0].priority_queue, nil)
		}
		simulation_test_drain_db(t, sim)
		if worker_db_test_count != int(chunk) || td.database.port.in_flight != 0 || td.database.port.charged_bytes != 0 do return hgl.interesting("suffix callback or retained credits")
		closed := read ? 1 : other
		for client, i in clients {
			if i == 0 && close_oom == 1 {
				if client.state != .Close_Submitted || nrc_sim_client_frame_count(sim, client.sock) != 0 do return hgl.interesting("close queue failure did not detach requester")
			} else if i < closed {
				if nrc_sim_client_frame_count(sim, client.sock) != 1 || !nrc_sim_client_has_close_frame(sim, client.sock, 1011, "Storage result unavailable; reconnect") do return hgl.interesting("missing resync or visible suffix")
			} else if client.state >= .Will_Close || nrc_sim_client_frame_count(sim, client.sock) != 0 {
				return hgl.interesting("unrelated client affected")
			}
		}
		// Graceful close needs a shutdown completion before it arms the timer.
		_, drained := sim_world_drain_bounded(&sim.world, 4 * len(clients))
		for handle, i in handles[:closed] {
			if connection_get_by_handle(handle) != nil do continue
			clients[i] = nil
			connection_test_live_count -= 1
		}
		if drained != .Reached do return hgl.interesting("resync callbacks stalled")
		baseline.active_connections -= closed
		baseline.retained_connections -= closed
		if reason := sim_worker_quiescence_reason(handles[closed:len(clients)], baseline); reason != "" do return hgl.interesting(reason)

		probe, rc := db.open(database.path, read_only = true)
		if rc != sql.OK do return hgl.interesting("reopen fault database")
		defer db.close(&probe)
		task, found, status := db.get_task(&probe, workspace, 0, 77)
		defer db.destroy_task(&task)
		if status != sql.OK || found == read || (found && string(task.title) != "committed") do return hgl.interesting("wrong durable state after delivery failure")
		return hgl.valid()
	}

	@(test)
	test_hegel_sqlite_stream_interleavings :: proc(t: ^testing.T) {
		if !hgl.can_run() do return
		result, err := hgl.run(prop_sqlite_stream_interleavings, t, {test_cases = 40})
		testing.expectf(t, err == nil, "SQLite streams: err=%v interesting=%v", err, result.interesting_test_cases)
	}

	prop_sqlite_stream_interleavings :: proc(tc: ^hgl.Test_Case, user: rawptr) -> hgl.Body_Result {
		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		workspace :: "stream-interleaving"
		database := simulation_test_start_db(workspace, worker_db_test_spool_command)
		defer simulation_test_stop_db(database)
		sim := &ctx.sim
		c := simulation_test_install_client(sim, 0, workspace, "alice", true)
		ctx.conns[0] = c
		baseline := sim_worker_quiescence_baseline()
		worker_db_test_count = 0
		stream := db.Request {
			operation = .Command,
			shard     = database.shard,
			opcode    = .C_QueryTasks,
		}
		get := db.Request {
			operation = .Get_Task,
			shard     = database.shard,
			task_id   = 7,
		}
		if !worker_db_submit(c, stream, 71, worker_db_complete_command) || !worker_db_submit(c, get, 82, worker_db_test_callback) {
			return hgl.interesting("admit stream and ordered read")
		}
		Action :: enum {
			Deliver,
			Cancel,
			Crash,
			Revoke,
		}
		// Favor delivery so faults can also land late in a stream.
		choices := [?]Action{.Cancel, .Crash, .Revoke, .Deliver, .Deliver, .Deliver, .Deliver}
		suppressed, crashed := false, false
		frames := 0
		for frames < 200 {
			id := simulation_test_capture_db((^testing.T)(user), sim)
			job := sim.world.events[nrc_sim_db_event_index(&sim.world)].payload.(Sim_DB_Completion).job
			n := job.result.command.count
			if job.request.opcode != .C_QueryTasks ||
			   job.result.status != sql.OK ||
			   n <= 0 ||
			   n == 200 ||
			   frames + n > 200 ||
			   job.result.command.more != (frames + n < 200) {
				return hgl.interesting("stream truncated or overtaken")
			}
			action := Action.Deliver
			if !suppressed {
				choice, err := hgl.draw_i64(tc, 0, len(choices) - 1)
				if err == .Stop_Test do return hgl.abort()
				if err != nil do return hgl.interesting("draw chunk action")
				action = choices[choice]
			}
			if tc.is_final do fmt.eprintf("SQLite offset=%d frames=%d action=%v\n", frames, n, action)
			switch action {
			case .Deliver:
			case .Cancel:
				if !sim_world_cancel_event(&sim.world, id) do return hgl.interesting("cancel stream chunk")
			case .Crash:
				sim_world_crash(&sim.world)
				crashed = true
			case .Revoke:
				c.authenticated = false
			}
			suppressed = suppressed || action != .Deliver
			if action != .Cancel && !sim_world_run_runnable_rank(&sim.world, 0, .DB_Completion) do return hgl.interesting("dispatch stream chunk")
			if !simulation_test_publish_output(sim) || nrc_sim_client_frame_count(sim, c.sock) != (suppressed ? 0 : n) {
				return hgl.interesting("missing stream frames or visible discarded suffix")
			}
			for i in 0 ..< nrc_sim_client_frame_count(sim, c.sock) {
				payload, ok := nrc_sim_frame_protocol_payload(nrc_sim_client_frame(sim, c.sock, i))
				if !ok do return hgl.interesting("invalid stream frame")
				msg, err := pr.parseAssetDeletedMessage(payload)
				if err != nil || msg.asset_id != u64(frames + i + 1) do return hgl.interesting("stream frame out of order")
			}
			nrc_sim_clear_inboxes(sim)
			frames += n
			remaining := frames == 200 ? 1 : 2
			if worker_db_test_count != 0 ||
			   len(td.database.pending) != remaining ||
			   td.database.port.in_flight != remaining ||
			   td.database.port.charged_bytes == 0 {
				return hgl.interesting("early read or premature credit release")
			}
		}
		_ = simulation_test_capture_db((^testing.T)(user), sim)
		if !sim_world_run_runnable_rank(&sim.world, 0, .DB_Completion) || worker_db_test_count != (crashed ? 0 : 1) do return hgl.interesting("ordered read delivery")
		if !crashed {
			read := worker_db_test_results[0]
			if read.correlation != 82 || read.status != sql.OK || read.handle != (c.authenticated ? c.handle : Connection_Handle{}) do return hgl.interesting("ordered read routing")
		}
		if td.database.port.in_flight != 0 || td.database.port.charged_bytes != 0 do return hgl.interesting("stream credits retained")
		if reason := sim_worker_quiescence_reason([]Connection_Handle{c.handle}, baseline); reason != "" do return hgl.interesting(reason)
		return hgl.valid()
	}
} else {
	_ :: queue.destroy
	_ :: endian.put_u32
	_ :: mem.Megabyte
	_ :: net.TCP_Socket
	_ :: os.remove_all
	_ :: strings.clone_to_cstring
	_ :: hgl.run
	_ :: fmt.eprintf
	_ :: testing.expect
	_ :: pr.Opcode
	_ :: sql.OK
	_ :: db.open
}
