package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import pr "protocol"
import db "workspace_db"

when NRC_SIMULATION {
	// Drive the worker side of a committed SQLite completion. The ordinary
	// executor tests cover durable ordering and stale request handle lookup.
	sqlite_dm_presence_case :: proc(t: ^testing.T, op: pr.Opcode, capacity: bool, snapshot_oom := false) {
		failure := Receive_Growth_OOM_Allocator {
			backing = context.allocator,
		}
		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		workspace :: "dm-presence-completion"
		a := dm_sim_install(&ctx, 1, workspace, "alice")
		sibling := dm_sim_install(&ctx, 2, workspace, "alice")
		b := dm_sim_install(&ctx, 3, workspace, "bob")
		observer := dm_sim_install(&ctx, 4, workspace, "observer")
		ws := get_connection_workspace(a)
		id := pr.make_dm_conversation_id("alice", "bob")
		states := [2]db.DM_State {
			{id = id, user_a = "alice", user_b = "bob", members = 3},
			{id = pr.make_dm_conversation_id("alice", "carol"), user_a = "alice", user_b = "carol", members = 3},
		}
		job := db.Completion {
			request = {workspace = workspace, actor = "alice", opcode = op},
		}
		job.result.command.dm_states = states[:1]
		if op == .C_ListDMs {job.result.command.dm_states = states[:]}
		worker_db_apply_dm_state(ws, states[0])
		subscribe_to_dm_internal(sibling, id)
		if op == .C_LeaveDM {
			states[0].members = 2
			subscribe_to_dm_internal(b, id)
			subscribe_to_dm_internal(dm_sim_install(&ctx, 5, workspace, "alice"), id)
		}
		subscribe_to_conversation(observer, 37)
		nrc_sim_run_all_send_completions(&ctx.sim)
		nrc_sim_clear_inboxes(&ctx.sim)
		slots: [dynamic]u32
		defer {for slot in slots do presence_release(slot); delete(slots)}
		if capacity {
			// Exactly one free credit: two additions must not partially succeed.
			for {
				slot := presence_reserve(); if slot == 0 do break
				if _, err := append(&slots, slot); err != nil {presence_release(slot); testing.expect(t, false, "fixture allocation failed"); return}
			}
			presence_release(pop(&slots))
		} else if !snapshot_oom {
			begin_presence_batch_wave()
			broadcast_presence_update_by_id(workspace, 37, .UserLeft, "departed")
			testing.expect(t, presence_gate_closed())
		}
		live_before := td.presence.live
		if snapshot_oom {
			// Authorization is already cached. For Leave its update only deletes;
			// the first allocation is the participant generation snapshot.
			context.allocator = {
				procedure = receive_growth_oom_allocator_proc,
				data      = &failure,
			}
			worker_db_complete_dm(a, 97, &job)
			context.allocator = failure.backing
			testing.expect_value(t, failure.failure_count, 1)
		} else {
			worker_db_complete_dm(a, 97, &job)
		}
		if capacity do testing.expect_value(t, td.presence.live, live_before)
		expected_closed := [5]bool{op != .C_LeaveDM, op == .C_LeaveDM, op == .C_StartDM, false, op == .C_LeaveDM}
		count: u64
		for closed, i in expected_closed {
			conn := ctx.conns[i + 1]
			if conn == nil do continue
			testing.expect_value(t, conn.state >= .Will_Close, closed)
			if closed {
				count += 1
				testing.expect(t, conn.logical_cleanup_done)
			}
		}
		testing.expect_value(t, td.presence.dm_conflict_closes, count)
		testing.expect_value(t, is_user_in_dm(ws, "alice", id), op != .C_LeaveDM)
		testing.expect(t, is_user_in_dm(ws, "bob", id))
		testing.expect_value(t, sqlite_dm_subscribed(ws, sibling, id), op != .C_LeaveDM)
		if op == .C_LeaveDM {
			testing.expect(t, !validate_dm_access(a, id))
			testing.expect_value(t, subscriber_count(get_conversation(ws, id)), 1)
			testing.expect(t, sqlite_dm_subscribed(ws, b, id))
			// A surviving, previously unsubscribed device must not regain access.
			subscribe_to_conversation(a, id)
			testing.expect(t, !sqlite_dm_subscribed(ws, a, id))
			nrc_sim_run_all_send_completions(&ctx.sim)
			process_send_message(a, {conv_id = id, client_req_id = 98, content_type = .PlainText, content = []byte{'a'}})
			process_send_message(b, {conv_id = id, client_req_id = 99, content_type = .PlainText, content = []byte{'b'}})
			nrc_sim_run_all_send_completions(&ctx.sim)
			testing.expect_value(t, dm_sim_opcode_count(&ctx, a, .S_ErrorResponse), 1)
			testing.expect_value(t, dm_sim_opcode_count(&ctx, b, .S_AckSendMessage), 1)
			for device in ([4]^NRC_Connection{a, sibling, ctx.conns[5], b}) do testing.expect_value(t, dm_sim_opcode_count(&ctx, device, .S_NewMessage), 0)
		} else if op == .C_ListDMs {
			testing.expect(t, is_user_in_dm(ws, "alice", states[1].id))
		}
		for presence_gate_closed() {if !presence_run_slice() do break}
		nrc_sim_run_all_send_completions(&ctx.sim)
		nrc_sim_run_all_shutdown_sends(&ctx.sim)
		for closed, i in expected_closed {
			if !closed do continue
			conn := ctx.conns[i + 1]
			testing.expect(t, nrc_sim_client_has_close_frame(&ctx.sim, conn.sock, 1013, "Server too busy"))
			testing.expect_value(t, dm_sim_opcode_count(&ctx, conn, .S_DMStarted), 0)
			testing.expect_value(t, dm_sim_opcode_count(&ctx, conn, .S_DMLeft), 0)
			testing.expect_value(t, dm_sim_opcode_count(&ctx, conn, .S_DMList), 0)
		}
		nrc_sim_run_all_timers(&ctx.sim)
		nrc_sim_run_all_close_completions(&ctx.sim)
		for closed, i in expected_closed {
			if closed {ctx.conns[i + 1] = nil; connection_test_live_count -= 1}
		}
	}

	@(test)
	test_sqlite_dm_presence_completion_conflicts :: proc(t: ^testing.T) {
		for op in ([3]pr.Opcode{.C_ListDMs, .C_StartDM, .C_LeaveDM}) {
			sqlite_dm_presence_case(t, op, false)
			if op != .C_LeaveDM do sqlite_dm_presence_case(t, op, true)
		}
		sqlite_dm_presence_case(t, .C_LeaveDM, false, snapshot_oom = true)
	}

	@(test)
	test_sqlite_dm_status_pool_full_commit_1013_and_reload :: proc(t: ^testing.T) {
		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		workspace :: "dm-pool-full-contract"

		dir, dir_err := os.make_directory_temp("", "nrc-dm-pool-", context.allocator)
		if !testing.expect_value(t, dir_err, nil) do return
		defer {
			_ = os.remove_all(dir)
			delete(dir)
		}
		path_str := fmt.aprintf("%s/shard.db", dir); defer delete(path_str)
		path := strings.clone_to_cstring(path_str); defer delete(path)
		paths: [LOGICAL_SHARD_COUNT]cstring
		paths[shard_for_workspace(transmute([]byte)string(workspace))] = path
		executor, start_err := db.start_executor(
			paths[:],
			1,
			8,
			mem.Megabyte,
			4096,
			ctx.backing,
			create_databases = true,
			command_handler = sqlite_execute_task_command,
		)
		if !testing.expect_value(t, start_err, .None) do return
		defer db.destroy_executor(executor)
		worker_db_attach(&executor.ports[0])
		defer {
			worker_db_begin_shutdown()
			for len(td.database.pending) > 0 do _ = worker_db_drain()
			db.join_executor(executor)
			worker_db_detach()
		}

		drain_db :: proc(t: ^testing.T, sim: ^Sim_Runtime) {
			deadline := time.time_add(time.now(), 5 * time.Second)
			for len(td.database.pending) > 0 {
				begin_input_turn()
				begin_presence_batch_wave()
				_, ok := worker_finish_callback_wave(); testing.expect(t, ok)
				if len(td.database.pending) > 0 do time.sleep(time.Millisecond)
				if time.diff(time.now(), deadline) <= 0 do testing.fail_now(t, "timed out waiting for SQLite completion")
			}
			testing.expect(t, simulation_test_publish_output(sim))
		}

		alice := dm_sim_install(&ctx, 1, workspace, "alice")
		bob := dm_sim_install(&ctx, 2, workspace, "bob")
		bystander := dm_sim_install(&ctx, 3, workspace, "bystander")
		ws := get_or_create_connection_workspace(alice)
		on_user_connect(ws, intern_username("alice"), true); track_user_connection(alice)
		on_user_connect(ws, intern_username("bob"), true); track_user_connection(bob)
		on_user_connect(ws, intern_username("bystander"), true); track_user_connection(bystander)
		nrc_sim_clear_inboxes(&ctx.sim)

		// Exhaust the bounded DM-status pool leaving exactly 1 free slot
		// (C_StartDM("bob") needs 2 slots for both "alice" and "bob").
		held := make([dynamic]u32, 0, PRESENCE_DM_CAP)
		defer {
			for id in held do presence_dm_release_slot(id)
			delete(held)
		}
		for {
			id := presence_dm_reserve()
			if id == 0 do break
			append(&held, id)
		}
		presence_dm_release_slot(pop(&held))
		testing.expect_value(t, td.presence.dm_live, u32(PRESENCE_DM_CAP - 1))

		// 1) Real C_StartDM commits durably in SQLite, then pool exhaustion closes
		// ONLY alice and bob with 1013 Server too busy; bystander stays unaffected.
		dm_id := pr.make_dm_conversation_id("alice", "bob")
		buf: [128]byte
		n := pr.serializeStartDMRequest("bob", 401, buf[:])
		start_ws := make_test_ws_frame(buf[:n], .opBinary, true); defer delete(start_ws)
		begin_input_turn()
		begin_presence_batch_wave()
		receive_websocket_input(alice, start_ws)
		td.collect_presence_updates = false
		drain_db(t, &ctx.sim)
		nrc_sim_run_all_shutdown_sends(&ctx.sim)

		testing.expect(t, alice.state >= .Will_Close && bob.state >= .Will_Close)
		testing.expect(t, bystander.state == .Idle, "unrelated bystander must stay connected")
		testing.expect(t, nrc_sim_client_has_close_frame(&ctx.sim, alice.sock, 1013, "Server too busy"))
		testing.expect(t, nrc_sim_client_has_close_frame(&ctx.sim, bob.sock, 1013, "Server too busy"))
		testing.expect(t, !nrc_sim_client_has_close_frame(&ctx.sim, bystander.sock, 1013, "Server too busy"))
		testing.expect_value(t, dm_sim_opcode_count(&ctx, alice, .S_DMStarted), 0)
		testing.expect_value(t, dm_sim_opcode_count(&ctx, bob, .S_DMStarted), 0)
		testing.expect(t, "alice" not_in ws.user_dms && "bob" not_in ws.user_dms, "failed DM pool admission must not partially populate ws.user_dms")

		// Verify bystander still processes traffic normally.
		n = pr.serializePingRequest(55, buf[:])
		ping_ws := make_test_ws_frame(buf[:n], .opBinary, true); defer delete(ping_ws)
		begin_input_turn()
		begin_presence_batch_wave()
		receive_websocket_input(bystander, ping_ws)
		td.collect_presence_updates = false
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		testing.expect_value(t, dm_sim_opcode_count(&ctx, bystander, .S_Pong), 1)

		nrc_sim_run_all_timers(&ctx.sim)
		nrc_sim_run_all_close_completions(&ctx.sim)
		ctx.conns[1], ctx.conns[2] = nil, nil; connection_test_live_count -= 2

		// 2) While pool is still full (1 free slot < 2 needed), C_ListDMs and
		// C_SubscribeConvs(dm_id) on cold DB authorization both close ONLY the requester with 1013.
		alice_list := dm_sim_install(&ctx, 4, workspace, "alice")
		on_user_connect(ws, intern_username("alice"), true); track_user_connection(alice_list)
		n = pr.serializeListDMsRequest(402, buf[:])
		list_ws := make_test_ws_frame(buf[:n], .opBinary, true); defer delete(list_ws)
		begin_input_turn()
		begin_presence_batch_wave()
		receive_websocket_input(alice_list, list_ws)
		td.collect_presence_updates = false
		drain_db(t, &ctx.sim)
		nrc_sim_run_all_shutdown_sends(&ctx.sim)
		testing.expect(t, alice_list.state >= .Will_Close && bystander.state == .Idle)
		testing.expect(t, nrc_sim_client_has_close_frame(&ctx.sim, alice_list.sock, 1013, "Server too busy"))
		testing.expect_value(t, dm_sim_opcode_count(&ctx, alice_list, .S_DMList), 0)
		nrc_sim_run_all_timers(&ctx.sim)
		nrc_sim_run_all_close_completions(&ctx.sim)
		ctx.conns[4] = nil; connection_test_live_count -= 1

		alice_sub := dm_sim_install(&ctx, 5, workspace, "alice")
		on_user_connect(ws, intern_username("alice"), true); track_user_connection(alice_sub)
		n = pr.serializeSubscribeConvsRequest({dm_id}, buf[:])
		sub_ws := make_test_ws_frame(buf[:n], .opBinary, true); defer delete(sub_ws)
		begin_input_turn()
		begin_presence_batch_wave()
		receive_websocket_input(alice_sub, sub_ws)
		td.collect_presence_updates = false
		drain_db(t, &ctx.sim)
		nrc_sim_run_all_shutdown_sends(&ctx.sim)
		testing.expect(t, alice_sub.state >= .Will_Close && bystander.state == .Idle)
		testing.expect(t, nrc_sim_client_has_close_frame(&ctx.sim, alice_sub.sock, 1013, "Server too busy"))
		nrc_sim_run_all_timers(&ctx.sim)
		nrc_sim_run_all_close_completions(&ctx.sim)
		ctx.conns[5] = nil; connection_test_live_count -= 1

		// 3) Free DM-status pool capacity, reconnect alice and bob, and verify the
		// durably committed DM reloads cleanly via C_ListDMs + C_SubscribeConvs and
		// delivers DM partner status afterward.
		for len(held) > 0 do presence_dm_release_slot(pop(&held))
		testing.expect_value(t, td.presence.dm_live, u32(0))

		alice2 := dm_sim_install(&ctx, 6, workspace, "alice")
		bob2 := dm_sim_install(&ctx, 7, workspace, "bob")
		on_user_connect(ws, intern_username("alice"), true); track_user_connection(alice2)
		on_user_connect(ws, intern_username("bob"), true); track_user_connection(bob2)
		nrc_sim_clear_inboxes(&ctx.sim)

		n = pr.serializeListDMsRequest(403, buf[:])
		list2_ws := make_test_ws_frame(buf[:n], .opBinary, true); defer delete(list2_ws)
		begin_input_turn()
		begin_presence_batch_wave()
		receive_websocket_input(alice2, list2_ws)
		td.collect_presence_updates = false
		drain_db(t, &ctx.sim)

		list_payload, has_list := dm_sim_find_payload(&ctx, alice2, .S_DMList)
		if !testing.expect(t, has_list, "reconnected alice2 must receive S_DMList after pool release") do return
		dm_entries: [4]pr.DMEntry
		parsed, parse_err := pr.parseDMListMessage(list_payload, dm_entries[:])
		testing.expect_value(t, parse_err, pr.ProtocolParseError(nil))
		testing.expect_value(t, parsed.correlation_id, u32(403))
		if testing.expect_value(t, len(parsed.entries), 1) {
			testing.expect_value(t, parsed.entries[0].conv_id, dm_id)
			testing.expect_value(t, parsed.entries[0].username, "bob")
			testing.expect(t, parsed.entries[0].online)
		}
		testing.expect(t, sqlite_dm_subscribed(ws, alice2, dm_id))
		testing.expect(t, "alice" in ws.user_dms && "bob" in ws.user_dms)

		// bob2 subscribes to the reloaded DM and observes alice2's disconnect status.
		n = pr.serializeSubscribeConvsRequest({dm_id}, buf[:])
		sub2_ws := make_test_ws_frame(buf[:n], .opBinary, true); defer delete(sub2_ws)
		begin_input_turn()
		begin_presence_batch_wave()
		receive_websocket_input(bob2, sub2_ws)
		td.collect_presence_updates = false
		drain_db(t, &ctx.sim)
		testing.expect(t, sqlite_dm_subscribed(ws, bob2, dm_id))
		nrc_sim_clear_inboxes(&ctx.sim)

		connection_close(alice2, false)
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		nrc_sim_run_all_timers(&ctx.sim)
		nrc_sim_run_all_close_completions(&ctx.sim)
		ctx.conns[6] = nil; connection_test_live_count -= 1

		status_payload, has_status := dm_sim_find_payload(&ctx, bob2, .S_DMPartnerStatus)
		if testing.expect(t, has_status, "bob2 must receive offline S_DMPartnerStatus after reload") {
			status_msg, status_err := pr.parseDMPartnerStatusMessage(status_payload)
			testing.expect_value(t, status_err, pr.ProtocolParseError(nil))
			testing.expect_value(t, status_msg.conv_id, dm_id)
			testing.expect_value(t, status_msg.username, "alice")
			testing.expect(t, !status_msg.online)
		}
		testing.expect(t, bystander.state == .Idle, "bystander must remain healthy throughout")
	}
} else {
	_ :: fmt.aprintf
	_ :: mem.Megabyte
	_ :: os.make_directory_temp
	_ :: strings.clone_to_cstring
	_ :: testing.expect
	_ :: time.Second
	_ :: pr.Opcode
	_ :: db.Completion
}
