package main

import "byte_pool"
import "core:bytes"
import "core:mem"
import "core:testing"
import "core:time"
import pr "protocol"
import "storage_io"
import db "workspace_db"

when !NRC_SIMULATION {
	_ :: byte_pool.alloc
	_ :: bytes.equal
	_ :: mem.Allocator_Error
	_ :: testing.expect
	_ :: time.Hour
	_ :: storage_io.make_directory
	_ :: pr.ConversationID
	_ :: db.Worker_Port
}

when NRC_SIMULATION {
	@(test)
	test_subscribe_ready_after_another_device_leaves_dm :: proc(t: ^testing.T) {
		for rejoin in ([2]bool{false, true}) do presence_test_ready_after_leave(t, rejoin)
	}

	presence_test_ready_after_leave :: proc(t: ^testing.T, rejoin: bool) {
		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		workspace :: "ready-after-leave"
		storage := sim_world_storage_context(&ctx.sim.world)
		shard := int(shard_for_workspace(transmute([]byte)string(workspace)))
		testing.expect(t, storage_io.make_directory(storage, "/ready") == nil)
		append(&td.message_stores.stores, Message_Store{})
		store := &td.message_stores.stores[0]
		if !testing.expect(t, init_message_store_with_storage(store, storage, "/ready", shard, time.Hour, 0)) do return
		td.message_stores.enabled = true
		td.message_stores.store_index[shard] = 0
		defer shutdown_message_store_registry(&td.message_stores)
		reader := dm_sim_install(&ctx, 1, workspace, "alice")
		other_device := dm_sim_install(&ctx, 2, workspace, "alice")
		send_queue_init(reader)
		send_queue_init(other_device)
		ws := get_connection_workspace(reader)
		id := pr.make_dm_conversation_id("alice", "bob")
		state := db.DM_State{id = id, user_a = "alice", user_b = "bob", members = 3}
		worker_db_apply_dm_state(ws, state)
		begin_presence_batch_wave()
		process_subscribe_conversations_v2(reader, {conv_ids = {id, 31}, correlation_id = 18})
		if !testing.expect(t, reader.rooms[id] && !reader.rooms[31] && reader.presence_input.cursor != nil) do return
		_ = presence_run_slice()
		state.previous_members, state.members = 3, 2
		job := db.Completion{request = {workspace = workspace, actor = "alice", opcode = .C_LeaveDM}}
		states := [1]db.DM_State{state}
		job.result.command.dm_states = states[:]
		worker_db_complete_dm(other_device, 19, &job)
		if !testing.expect(t, !reader.rooms[id] && !validate_dm_access(reader, id) && reader.state < .Will_Close) do return
		if rejoin {
			gap := test_retained_message(workspace, id, 1, nrc_time_unix_nanos())
			gap.sender_name, gap.sender_principal = "bob", "bob-principal"
			result, seq := append_or_deduplicate_message(store, &gap)
			if !testing.expect(t, result == .Appended && seq == 1) do return
			states[0].previous_members, states[0].members = 2, 3
			job.request.opcode = .C_StartDM
			worker_db_complete_dm(other_device, 20, &job)
			if !testing.expect(t, reader.rooms[id] && validate_dm_access(reader, id)) do return
		}
		_ = presence_run_slice()
		_ = drain_deferred_outbox_pumps()
		nrc_sim_run_all_send_completions(&ctx.sim)
		testing.expect(t, presence_input_wake())
		_ = drain_deferred_outbox_pumps()
		nrc_sim_run_all_send_completions(&ctx.sim)
		if rejoin {
			if !testing.expect(t, simulation_test_commit_messages(&ctx.sim)) do return
			payload, found := dm_sim_find_payload(&ctx, reader, .S_SubscriptionReady)
			if !testing.expect(t, found) do return
			ready, err := pr.parseSubscriptionReady(payload[2:])
			if !testing.expect(t, err == nil && ready.correlation_id == 18 && len(ready.entries) == 2) do return
			testing.expect(t, ready.entries[0].conv_id == id && ready.entries[0].high_water_seq == 1)
			return
		}
		testing.expect_value(t, dm_sim_opcode_count(&ctx, reader, .S_SubscriptionReady), 0)
		if testing.expect(t, reader.state >= .Will_Close) {
			nrc_sim_run_all_close_completions(&ctx.sim)
			ctx.conns[1] = nil
			connection_test_live_count -= 1
		}
	}

	@(test)
	test_presence_cursor_holds_cold_dm_until_resume_or_reset :: proc(t: ^testing.T) {
		for cancel in ([2]bool{false, true}) {
			ctx: Sim_Test_Context
			simulation_test_begin(&ctx)
			defer simulation_test_end(&ctx)
			c := simulation_test_install_client(&ctx.sim, 0, "cold-cursor", "alice", true)
			ctx.conns[0] = c
			ws := get_connection_workspace(c)
			// Supply only the idle-candidate registry. No job is submitted here:
			// the worker has already received the successful DB authorization.
			port: db.Worker_Port
			td.database.port = &port
			td.database.idle_dms = make(map[Worker_DB_DM_Key]bool)
			defer {delete(td.database.idle_dms); td.database = {}}
			id := pr.make_dm_conversation_id("alice", "bob")
			other := pr.make_dm_conversation_id("alice", "carol")
			worker_db_apply_dm_state(ws, {id = id, user_a = "alice", user_b = "bob", members = 3})
			worker_db_apply_dm_state(ws, {id = other, user_a = "alice", user_b = "carol", members = 3})
			begin_presence_batch_wave()
			defer finish_presence_batch_wave()
			process_subscribe_conversations_v2(c, {conv_ids = {31, id}, correlation_id = 18})
			if !testing.expect(t, c.presence_input.cursor != nil && c.rooms[31] && !c.rooms[id]) do return
			_ = worker_db_evict_idle_dms()
			testing.expect(t, get_conversation(ws, other) == nil)
			if !testing.expect(t, validate_dm_access(c, id)) do return
			testing.expect(t, !worker_db_evict_idle_dms(), "a suspended cursor must not busy-poll eviction")
			if cancel {
				presence_input_reset(c)
				_ = worker_db_evict_idle_dms()
				testing.expect(t, get_conversation(ws, id) == nil)
			} else {
				_ = presence_run_slice()
				testing.expect(t, presence_input_wake())
				testing.expect(t, c.rooms[id] && c.state < .Will_Close && c.presence_input.cursor == nil)
			}
		}
	}

	@(test)
	test_presence_input_cursor_preserves_raw_suffix :: proc(t: ^testing.T) {
		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		a := simulation_test_install_client(&ctx.sim, 0, "input", "alice", true)
		b := simulation_test_install_client(&ctx.sim, 1, "input", "bob", true)
		ctx.conns[0], ctx.conns[1] = a, b
		subscribe_to_conversation(a, 17)
		begin_presence_batch_wave()
		broadcast_presence_update_by_id("input", 17, .UserLeft, "before-bob")
		buf: [64]byte
		n := pr.serializeSubscribeConvsV2Request({conv_ids = {17, 18, 18}, correlation_id = 47}, buf[:])
		f := make_test_ws_frame(buf[:n], .opBinary, true); defer delete(f)
		ping := make_test_ws_frame([]byte{11, 37}, .opPing, true); defer delete(ping)
		raw := make([]byte, len(f) + len(ping)); defer delete(raw)
		copy(raw, f); copy(raw[len(f):], ping)
		// The first bytes are accumulated before admission. A complete, already
		// decoded payload must not be replayed through the WebSocket parser.
		receive_websocket_input(b, raw[:3])
		receive_websocket_input(b, raw[3:])
		testing.expect(t, bytes.equal(b.presence_input.frame, buf[:n]))
		testing.expect(t, bytes.equal(b.deferred_input, ping))
		testing.expect_value(t, td.deferred_input_bytes, uint(n + len(ping)))
		testing.expect(t, !presence_waiters_ready() && !presence_input_wake())
		independent := make_test_ws_frame(nil, .opPing, true); defer delete(independent)
		receive_websocket_input(a, independent)
		testing.expect(t, !a.presence_input.queued)
		_ = presence_run_slice()
		testing.expect(t, presence_input_wake())
		if !testing.expect(t, b.presence_input.cursor != nil) do return
		testing.expect_value(t, b.presence_input.cursor.next, 1)
		testing.expect_value(t, b.presence_input.cursor.count, 2)
		testing.expect(t, b.presence_input.cursor.slots[0] == 0 && b.presence_input.cursor.slots[1] != 0)
		_ = presence_run_slice()
		testing.expect(t, presence_input_wake())
		testing.expect_value(t, td.presence_parked.bytes, 0)
		testing.expect(t, b.rooms[17] && b.rooms[18])
		_ = finish_presence_batch_wave()
		testing.expect(t, drain_deferred_input())
		testing.expect_value(t, td.deferred_input_bytes, 0)
		nrc_sim_run_all_send_completions(&ctx.sim)
		frames := nrc_sim_client_frame_count(&ctx.sim, b.sock)
		if testing.expect(t, frames > 0) do testing.expect(t, bytes.equal(nrc_sim_client_frame(&ctx.sim, b.sock, frames - 1), []byte{0x8a, 2, 11, 37}))
		for event in presence_test_events(t, &ctx.sim, b.sock) do testing.expect(t, string(event.username) != "before-bob")
	}

	@(test)
	test_presence_input_independent_chat_at_db_completion :: proc(t: ^testing.T) {
		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		a := simulation_test_install_client(&ctx.sim, 0, "complete", "alice", true)
		b := simulation_test_install_client(&ctx.sim, 1, "complete", "bob", true)
		ctx.conns[0], ctx.conns[1] = a, b
		subscribe_to_conversation(a, 13)
		id := pr.make_dm_conversation_id("alice", "bob")
		worker_db_apply_dm_state(get_connection_workspace(a), {id = id, user_a = "alice", user_b = "bob", members = 1})
		begin_presence_batch_wave()
		defer finish_presence_batch_wave()
		broadcast_presence_update_by_id("complete", 13, .UserLeft, "before-send")
		buf: [128]byte
		n := pr.serializeSendMessageRequest(id, 71, .PlainText, []byte{'a'}, buf[:])
		process_protocol_payload(a, buf[:n], dm_authorized = true)
		r := pr.SendMessageV2Request {
			conv_id        = id,
			correlation_id = 72,
			content        = {'b'},
		}
		r.client_message_id[0] = 1
		n = pr.serializeSendMessageV2Request(r, buf[:])
		process_protocol_payload(b, buf[:n], dm_authorized = true)
		nrc_sim_run_all_send_completions(&ctx.sim)
		testing.expect(t, presence_gate_closed())
		testing.expect_value(t, dm_sim_opcode_count(&ctx, a, .S_AckSendMessage), 1)
		payload, found := dm_sim_find_payload(&ctx, b, .S_ErrorResponse)
		if !testing.expect(t, found) do return
		rejection, err := pr.parseErrorResponseMessage(payload)
		testing.expect(t, err == nil && rejection.correlation_id == 72 && string(rejection.error_msg) == "DM access denied")
		testing.expect(t, !a.rooms[id] && !b.rooms[id] && !a.presence_input.queued && !b.presence_input.queued)
		testing.expect_value(t, td.presence_parked.bytes, 0)
		testing.expect_value(t, td.deferred_input_bytes, 0)
	}

	@(test)
	test_presence_input_no_partial_subscription_on_capacity :: proc(t: ^testing.T) {
		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		c := simulation_test_install_client(&ctx.sim, 0, "input", "alice", true)
		ctx.conns[0] = c
		held := make([dynamic]u32); defer delete(held)
		for td.presence.live + 1 < PRESENCE_CAP {
			slot := presence_reserve(); if !testing.expect(t, slot != 0) do return
			append(&held, slot)
		}
		defer {for slot in held do presence_release(slot)}
		presence_start_cursor(c, .C_SubscribeConvsV2, []pr.ConversationID{11, 11, 12}, 7)
		testing.expect(t, !c.rooms[11] && !c.rooms[12])
		testing.expect_value(t, td.presence.live, u32(len(held)))
		testing.expect_value(t, td.presence_parked.bytes, 0)
	}

	@(test)
	test_presence_close_mid_cursor_releases_unused_slots :: proc(t: ^testing.T) {
		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		workspace :: "cursor-close"
		observer := simulation_test_install_client(&ctx.sim, 0, workspace, "observer", true)
		joiner := simulation_test_install_client(&ctx.sim, 1, workspace, "joiner", true)
		ctx.conns[0], ctx.conns[1] = observer, joiner
		for id in pr.ConversationID(21) ..= 24 do subscribe_to_conversation(observer, id)
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		nrc_sim_clear_inboxes(&ctx.sim)
		base_live := td.presence.live
		begin_input_turn()
		begin_presence_batch_wave()
		process_subscribe_conversations_v2(joiner, {conv_ids = {21, 22, 23, 24}, correlation_id = 88})
		if !testing.expect(t, joiner.presence_input.cursor != nil && joiner.presence_input.cursor.next == 1) do return
		testing.expect_value(t, td.presence.live, base_live + 4)
		// Logical close mid-cursor must immediately free the 3 unused reservations
		// and leave only the 1 applied membership to emit UserLeft.
		send_websocket_close_frame_and_close(joiner, 1000, "bye")
		testing.expect(t, joiner.presence_input.cursor == nil && !joiner.presence_input.queued)
		testing.expect_value(t, td.presence_parked.bytes, 0)
		testing.expect_value(t, td.presence.live, base_live + 1)
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		nrc_sim_run_all_shutdown_sends(&ctx.sim)
		nrc_sim_run_all_timers(&ctx.sim)
		nrc_sim_run_all_close_completions(&ctx.sim)
		ctx.conns[1] = nil; connection_test_live_count -= 1
		testing.expect_value(t, td.presence.live, base_live)
		events := presence_test_events(t, &ctx.sim, observer.sock)
		if !testing.expect_value(t, len(events), 2) do return
		testing.expect(t, events[0].conv_id == 21 && events[0].event_type == .UserJoined && string(events[0].username) == "joiner")
		testing.expect(t, events[1].conv_id == 21 && events[1].event_type == .UserLeft && string(events[1].username) == "joiner")
		testing.expect(t, events[1].sequence > events[0].sequence)
	}

	@(test)
	test_presence_gate_orders_unsubscribe_sync_rename_and_fair_round_robin :: proc(t: ^testing.T) {
		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		workspace :: "fair-order"
		obs := simulation_test_install_client(&ctx.sim, 0, workspace, "observer", true)
		departing := simulation_test_install_client(&ctx.sim, 1, workspace, "departing", true)
		multi := simulation_test_install_client(&ctx.sim, 2, workspace, "multi", true)
		single := simulation_test_install_client(&ctx.sim, 3, workspace, "single", true)
		probe := simulation_test_install_client(&ctx.sim, 4, "other", "probe", true)
		ctx.conns[0], ctx.conns[1], ctx.conns[2], ctx.conns[3], ctx.conns[4] = obs, departing, multi, single, probe
		for id in pr.ConversationID(31) ..= 34 {
			subscribe_to_conversation(obs, id)
			subscribe_to_conversation(departing, id)
		}
		subscribe_to_conversation(single, 31)
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		nrc_sim_clear_inboxes(&ctx.sim)
		td.presence.sim_units = 1
		connection_close(departing, false)
		nrc_sim_run_all_close_completions(&ctx.sim)
		ctx.conns[1] = nil; connection_test_live_count -= 1
		// Park multi (4-room subscribe) ahead of single (1-room unsubscribe + re-subscribe).
		buf: [128]byte
		n := pr.serializeSubscribeConvsV2Request({conv_ids = {31, 32, 33, 34}, correlation_id = 101}, buf[:])
		process_protocol_payload(multi, buf[:n])
		n = pr.serializeUnsubscribeConvsRequest({31}, buf[:], 102)
		process_protocol_payload(single, buf[:n])
		testing.expect(t, multi.presence_input.queued && single.presence_input.queued)
		// Independent Ping succeeds while the gate is still closed.
		n = pr.serializePingRequest(55, buf[:])
		ping := make_test_ws_frame(buf[:n], .opBinary, true); defer delete(ping)
		receive_websocket_input(probe, ping)
		nrc_sim_run_all_send_completions(&ctx.sim)
		testing.expect(t, presence_gate_closed())
		testing.expect_value(t, nrc_sim_client_opcode_count(&ctx.sim, probe.sock, .S_Pong), 1)
		// Drain the 4 departure slices (1 room per round).
		for _ in 0 ..< 4 {
			begin_input_turn()
			_, ok := worker_finish_callback_wave(); testing.expect(t, ok)
		}
		testing.expect(t, !presence_gate_closed())
		// Next turn wakes multi for room 31, rotates multi behind single, and closes gate.
		begin_input_turn()
		_, ok := worker_finish_callback_wave(); testing.expect(t, ok)
		testing.expect(t, multi.rooms[31] && !multi.rooms[32] && single.rooms[31])
		// Following turn must wake single BEFORE multi gets room 32 (round-robin fairness).
		begin_input_turn()
		_, ok = worker_finish_callback_wave(); testing.expect(t, ok)
		testing.expect(t, !single.rooms[31], "round-robin wake must advance single ahead of multi's second room")
		testing.expect(t, !multi.rooms[32])
		// Finish remaining cursor rooms and also emit a UserRenamed event afterward.
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		testing.expect(t, multi.rooms[31] && multi.rooms[32] && multi.rooms[33] && multi.rooms[34])
		begin_input_turn()
		begin_presence_batch_wave()
		broadcast_presence_update_by_id(workspace, 31, .UserRenamed, "multi-new", "multi")
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		// Verify strict per-room sequence ordering for room 31:
		// departing UserLeft -> multi UserJoined -> single UserLeft -> multi UserRenamed.
		r31 := make([dynamic]pr.RoomPresenceUpdate, 0, 8, context.temp_allocator)
		for e in presence_test_events(t, &ctx.sim, obs.sock) {
			if e.conv_id == 31 do append(&r31, e)
		}
		if !testing.expect_value(t, len(r31), 4) do return
		testing.expect(t, r31[0].event_type == .UserLeft && string(r31[0].username) == "departing")
		testing.expect(t, r31[1].event_type == .UserJoined && string(r31[1].username) == "multi")
		testing.expect(t, r31[2].event_type == .UserLeft && string(r31[2].username) == "single")
		testing.expect(t, r31[3].event_type == .UserRenamed && string(r31[3].username) == "multi-new" && string(r31[3].old_username) == "multi")
		for e, i in r31 do if i > 0 do testing.expect(t, e.sequence > r31[i - 1].sequence)
	}

	@(test)
	test_presence_terminal_ack_allocation_failure_closes_requester :: proc(t: ^testing.T) {
		for scenario in ([4]struct {op: pr.Opcode, resumed: bool}{
			{.C_SubscribeConvsV2, false}, {.C_UnsubscribeConvs, false},
			{.C_SubscribeConvsV2, true}, {.C_UnsubscribeConvs, true},
		}) {
			op := scenario.op
			ctx: Sim_Test_Context
			simulation_test_begin(&ctx)
			defer simulation_test_end(&ctx)
			c := dm_sim_install(&ctx, 1, "ack-oom", "alice")
			handle := c.handle
			peer := dm_sim_install(&ctx, 2, "ack-oom", "bob")
			length := pr.getSizeSubscriptionReady({})
			if op == .C_UnsubscribeConvs {
				subscribe_to_conversation(c, 51)
				length = pr.getSizeAckUnsubscribeConvs({})
			}
			if scenario.resumed {
				if op == .C_UnsubscribeConvs {
					subscribe_to_conversation(c, 52)
					subscribe_to_conversation(peer, 51) // The first leave must publish presence.
				}
				nrc_sim_run_all_send_completions(&ctx.sim)
				begin_presence_batch_wave()
				presence_start_cursor(c, op, {51, 52}, 72)
				joining := op == .C_SubscribeConvsV2
				if !testing.expect(t, c.presence_input.queued && c.rooms[51] == joining && c.rooms[52] != joining) do continue
				if !testing.expect(t, !presence_input_wake()) do continue
				_ = presence_run_slice()
			}
			{
				context.logger = {} // The frame allocator logs the injected failure.
				backing := td.spool.backing_allocator
				fail := HTTP_Upgrade_Fail_Size_Allocator{backing, size_of(byte_pool.Alloc_Header) + get_ws_header_size(length) + length}
				td.spool.backing_allocator = {procedure = http_upgrade_fail_size_allocator_proc, data = &fail}
				defer td.spool.backing_allocator = backing
				if scenario.resumed {
					testing.expect(t, presence_input_wake())
				} else {
					presence_start_cursor(c, op, {51}, 72)
				}
			}
			if !testing.expect(t, c.state >= .Will_Close) do continue
			nrc_sim_run_all_send_completions(&ctx.sim)
			nrc_sim_run_all_close_completions(&ctx.sim)
			if testing.expect(t, connection_get_by_handle(handle) == nil) {
				ctx.conns[1] = nil
				connection_test_live_count -= 1
			}
			testing.expect(t, peer.state < .Will_Close)
		}
	}

	@(test)
	test_presence_cursor_overflow_close_on_final_ready_send :: proc(t: ^testing.T) {
		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		workspace :: "cursor-ready-overflow"
		joiner := simulation_test_install_client(&ctx.sim, 0, workspace, "joiner", true)
		ctx.conns[0] = joiner
		// Fill the send queue to Max_Queue_Size - 1 while a send is in flight:
		// subscribe_to_conversation's UserListSync takes the final slot, and the
		// terminal send_subscription_ready overflows and synchronously closes joiner
		// (freeing cursor inside connection_run_logical_cleanup).
		joiner.is_sending = true
		for _ in 0 ..< Max_Queue_Size - 1 {
			b, err := byte_pool.alloc(td.spool, 2)
			if !testing.expect_value(t, err, mem.Allocator_Error.None) do return
			b[0], b[1] = 0x8a, 0
			testing.expect(t, send_pooled_buffer(joiner, b))
		}
		begin_input_turn()
		begin_presence_batch_wave()
		process_subscribe_conversations_v2(joiner, {conv_ids = {501}, correlation_id = 77})
		testing.expect(t, joiner.state >= .Will_Close, "overflow on final SubscriptionReady must close connection")
		testing.expect(t, joiner.presence_input.cursor == nil && !joiner.presence_input.queued)
		testing.expect_value(t, td.presence_parked.bytes, 0)
		joiner.is_sending = false
		pump_outbox(joiner)
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		nrc_sim_run_all_shutdown_sends(&ctx.sim)
		nrc_sim_run_all_timers(&ctx.sim)
		nrc_sim_run_all_close_completions(&ctx.sim)
		ctx.conns[0] = nil; connection_test_live_count -= 1
		testing.expect_value(t, td.presence.live, u32(0))
		testing.expect_value(t, td.spool.used, u64(0))
	}

	@(test)
	test_presence_parked_input_makes_progress_under_saturated_input_budget :: proc(t: ^testing.T) {
		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		workspace :: "fair-saturated"
		obs := simulation_test_install_client(&ctx.sim, 0, workspace, "obs", true)
		departing := simulation_test_install_client(&ctx.sim, 1, workspace, "departing", true)
		parked := simulation_test_install_client(&ctx.sim, 2, workspace, "parked", true)
		noisy := simulation_test_install_client(&ctx.sim, 3, "other", "noisy", true)
		ctx.conns[0], ctx.conns[1], ctx.conns[2], ctx.conns[3] = obs, departing, parked, noisy
		subscribe_to_conversation(obs, 40)
		subscribe_to_conversation(departing, 40)
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		nrc_sim_clear_inboxes(&ctx.sim)
		// Close departing so the gate closes, then park parked's SubscribeConvs frame.
		connection_close(departing, false)
		nrc_sim_run_all_close_completions(&ctx.sim)
		ctx.conns[1] = nil; connection_test_live_count -= 1
		sub_buf: [64]byte
		sub_n := pr.serializeSubscribeConvsRequest({41}, sub_buf[:])
		sub_ws := make_test_ws_frame(sub_buf[:sub_n], .opBinary, true); defer delete(sub_ws)
		receive_websocket_input(parked, sub_ws)
		testing.expect(t, parked.presence_input.queued && !parked.rooms[41])
		// Drain the departure slice so the gate opens, leaving parked ready to wake.
		begin_input_turn()
		begin_presence_batch_wave()
		_, ok := worker_finish_callback_wave(); testing.expect(t, ok)
		testing.expect(t, !presence_gate_closed() && presence_waiters_ready())
		// Build a burst of INPUT_FRAME_BUDGET pings on noisy so I/O saturates all
		// non-reserved input budget in the next turn.
		ping_buf: [32]byte
		ping_n := pr.serializePingRequest(9, ping_buf[:])
		ping_ws := make_test_ws_frame(ping_buf[:ping_n], .opBinary, true); defer delete(ping_ws)
		burst := make([]byte, len(ping_ws) * INPUT_FRAME_BUDGET); defer delete(burst)
		for i in 0 ..< INPUT_FRAME_BUDGET do copy(burst[i * len(ping_ws):], ping_ws)
		begin_input_turn()
		begin_presence_batch_wave()
		receive_websocket_input(noisy, burst)
		testing.expect(t, input_budget_exhausted(), "noisy burst must exhaust non-reserved input budget")
		testing.expect(t, td.presence_parked.reserved_budget > 0, "ready parked waiter must hold reserved share")
		_, ok = worker_finish_callback_wave(); testing.expect(t, ok)
		testing.expect(t, parked.rooms[41], "parked waiter must wake and progress despite saturated input budget")
		testing.expect(t, !parked.presence_input.queued)
		// Verify total frames executed in that turn did not exceed INPUT_FRAME_BUDGET.
		nrc_sim_run_all_send_completions(&ctx.sim)
		testing.expect(t, nrc_sim_client_opcode_count(&ctx.sim, noisy.sock, .S_Pong) < INPUT_FRAME_BUDGET)
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
	}

	@(test)
	test_presence_parked_waiter_not_starved_by_fresh_membership_churn :: proc(t: ^testing.T) {
		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		workspace :: "fair-membership-churn"
		obs := simulation_test_install_client(&ctx.sim, 0, workspace, "obs", true)
		departing := simulation_test_install_client(&ctx.sim, 1, workspace, "departing", true)
		waiter := simulation_test_install_client(&ctx.sim, 2, workspace, "waiter", true)
		churner1 := simulation_test_install_client(&ctx.sim, 3, workspace, "churner1", true)
		churner2 := simulation_test_install_client(&ctx.sim, 4, workspace, "churner2", true)
		ctx.conns[0], ctx.conns[1], ctx.conns[2], ctx.conns[3], ctx.conns[4] = obs, departing, waiter, churner1, churner2
		subscribe_to_conversation(obs, 60)
		subscribe_to_conversation(departing, 60)
		subscribe_to_conversation(obs, 62)
		subscribe_to_conversation(obs, 63)
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		nrc_sim_clear_inboxes(&ctx.sim)

		// Close departing so gate closes, then park waiter's SubscribeConvs({61}).
		connection_close(departing, false)
		nrc_sim_run_all_close_completions(&ctx.sim)
		ctx.conns[1] = nil; connection_test_live_count -= 1
		buf: [64]byte
		n := pr.serializeSubscribeConvsRequest({61}, buf[:])
		waiter_ws := make_test_ws_frame(buf[:n], .opBinary, true); defer delete(waiter_ws)
		receive_websocket_input(waiter, waiter_ws)
		testing.expect(t, waiter.presence_input.queued && !waiter.rooms[61])

		// Drain departing's leave so gate opens while waiter is ready to wake.
		begin_input_turn()
		begin_presence_batch_wave()
		_, ok := worker_finish_callback_wave(); testing.expect(t, ok)
		testing.expect(t, !presence_gate_closed() && presence_waiters_ready())

		// Next turn: fresh SubscribeConvs from churner1 and churner2 arrive during
		// the I/O phase BEFORE presence_input_wake_wave(). They must yield and park
		// behind waiter instead of executing and re-closing the gate.
		n = pr.serializeSubscribeConvsRequest({62}, buf[:])
		c1_ws := make_test_ws_frame(buf[:n], .opBinary, true); defer delete(c1_ws)
		n = pr.serializeSubscribeConvsRequest({63}, buf[:])
		c2_ws := make_test_ws_frame(buf[:n], .opBinary, true); defer delete(c2_ws)
		begin_input_turn()
		begin_presence_batch_wave()
		receive_websocket_input(churner1, c1_ws)
		receive_websocket_input(churner2, c2_ws)
		testing.expect(t, churner1.presence_input.queued && !churner1.rooms[62], "fresh churner1 must yield behind older ready waiter")
		testing.expect(t, churner2.presence_input.queued && !churner2.rooms[63], "fresh churner2 must yield behind older ready waiter")
		testing.expect(t, !presence_gate_closed(), "yielding fresh churners must not re-close gate before waiter wakes")

		// Now presence_input_wake_wave() runs and waiter completes without starvation.
		_, ok = worker_finish_callback_wave(); testing.expect(t, ok)
		testing.expect(t, waiter.rooms[61] && !waiter.presence_input.queued, "older waiter must complete ahead of fresh churners")

		// Finish draining churner1 and churner2 cleanly.
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		testing.expect(t, churner1.rooms[62] && churner2.rooms[63])
		testing.expect(t, !presence_gate_closed() && !presence_waiters_ready())
	}
}
