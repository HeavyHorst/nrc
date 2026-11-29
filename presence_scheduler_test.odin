package main

import "byte_pool"
import "core:fmt"
import "core:mem"
import "core:testing"
import "core:time"
import pr "protocol"

when NRC_SIMULATION {
	@(test)
	test_presence_slots_recover_after_failed_admission :: proc(t: ^testing.T) {
		original := context.allocator
		tracker: mem.Tracking_Allocator
		mem.tracking_allocator_init(&tracker, original, original)
		defer mem.tracking_allocator_destroy(&tracker)
		context.allocator = mem.Allocator {
			procedure = json_metadata_failing_allocator,
		}
		refused := presence_reserve()
		context.allocator = mem.tracking_allocator(&tracker)
		testing.expect_value(t, refused, u32(0))
		for i in 0 ..< PRESENCE_CAP {
			if !testing.expect_value(t, presence_reserve(), u32(i + 1)) do return
		}
		testing.expect_value(t, presence_reserve(), u32(0))
		presence_release(257)
		testing.expect_value(t, presence_reserve(), u32(257))
		fmt.printf(
			"Presence peak: %d reserved, %d allocator bytes for slabs, %d accounted bytes including index and input limits\n",
			td.presence.high_water,
			tracker.peak_memory_allocated,
			PRESENCE_ACCOUNTED_BYTES,
		)
		testing.expect_value(t, int(tracker.peak_memory_allocated), PRESENCE_CAP * size_of(Presence_Slot))
		presence_discard()
		testing.expect_value(t, tracker.current_memory_allocated, 0)
	}

	@(test)
	test_presence_backlog_reconnect_after_one_room_slices :: proc(t: ^testing.T) {
		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		workspace :: "presence-continuation"
		a := dm_sim_install(&ctx, 1, workspace, "alice")
		b := dm_sim_install(&ctx, 2, workspace, "reader")
		for i in 1 ..= 19 {
			subscribe_to_conversation(a, pr.ConversationID(i))
			subscribe_to_conversation(b, pr.ConversationID(i))
		}
		assert(simulation_test_publish_output(&ctx.sim))
		nrc_sim_clear_inboxes(&ctx.sim)
		// Fill the rest of the table before closing; no spare credit may be
		// necessary to preserve a departure, even when the socket is reused.
		credits: [dynamic]u32
		defer {for id in credits do presence_release(id); delete(credits)}
		for td.presence.live < PRESENCE_CAP {
			id := presence_reserve()
			if !testing.expect(t, id != 0) do return
			append(&credits, id)
		}
		td.presence.sim_units = 1
		connection_close(a, false)
		nrc_sim_run_all_close_completions(&ctx.sim)
		ctx.conns[1] = nil; connection_test_live_count -= 1
		// Same fd and nickname, new handle generation, while earlier leaves are queued.
		replacement := dm_sim_install(&ctx, 1, workspace, "alice")
		buf: [64]byte
		n := pr.serializeSubscribeConvsV2Request({conv_ids = {3, 9}, correlation_id = 73}, buf[:])
		process_protocol_payload(replacement, buf[:n])
		for i in 0 ..< 19 {
			testing.expect(t, !replacement.rooms[3] && !replacement.rooms[9])
			testing.expect_value(t, worker_tick_timeout(), 0)
			_, ok := worker_finish_callback_wave(); testing.expect(t, ok)
			testing.expect_value(t, presence_gate_closed(), i < 18)
		}
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		testing.expect(t, replacement.rooms[3] && replacement.rooms[9])
		seen: [19]bool
		for e in presence_test_events(t, &ctx.sim, b.sock) {
			if e.event_type != .UserLeft do continue
			if !testing.expect(t, e.conv_id >= 1 && e.conv_id <= 19 && string(e.username) == "alice") do return
			testing.expect(t, !seen[e.conv_id - 1]); seen[e.conv_id - 1] = true
		}
		for received in seen do testing.expect(t, received)
		for e in presence_test_events(t, &ctx.sim, replacement.sock) do testing.expect(t, e.event_type != .UserLeft)
	}

	@(test)
	test_presence_slice_oom_backoff_and_shutdown_cleanup :: proc(t: ^testing.T) {
		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		workspace :: "presence-oom"
		a := dm_sim_install(&ctx, 1, workspace, "alice")
		b := dm_sim_install(&ctx, 2, workspace, "bob")
		c := dm_sim_install(&ctx, 3, workspace, "carol")
		subscribe_to_conversation(a, 10)
		subscribe_to_conversation(b, 10)
		subscribe_to_conversation(b, 11)
		subscribe_to_conversation(b, 12)
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		nrc_sim_clear_inboxes(&ctx.sim)
		// Close a to enqueue a reserved UserLeft into fifo_head.
		connection_close(a, false)
		nrc_sim_run_all_close_completions(&ctx.sim)
		ctx.conns[1] = nil; connection_test_live_count -= 1
		testing.expect(t, presence_gate_closed())
		// Fail all byte_pool allocations during presence_run_slice: must back off
		// without spinning at timeout=0 or dropping the reserved departure.
		failing := Receive_Growth_OOM_Allocator {
			backing = td.spool.backing_allocator,
		}
		saved_backing := td.spool.backing_allocator
		td.spool.backing_allocator = {
			procedure = receive_growth_oom_allocator_proc,
			data      = &failing,
		}
		saved_logger := context.logger
		context.logger = {}
		begin_input_turn()
		begin_presence_batch_wave()
		ran := presence_run_slice()
		context.logger = saved_logger
		td.spool.backing_allocator = saved_backing
		testing.expect(t, !ran)
		testing.expect(t, failing.failure_count > 0)
		testing.expect(t, presence_gate_closed() && td.presence.retry_at != {})
		testing.expect(t, worker_tick_timeout() > 0, "OOM backoff must not busy-spin at timeout=0")
		// Advance virtual time past retry_at and verify lossless recovery.
		ctx.sim.world.now += time.Millisecond + time.Microsecond
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		events := presence_test_events(t, &ctx.sim, b.sock)
		if !testing.expect_value(t, len(events), 1) do return
		testing.expect(t, events[0].event_type == .UserLeft && string(events[0].username) == "alice")
		testing.expect_value(t, td.presence.live, u32(3))
		// Keep room 10 alive across b's close so batch, FIFO slot, and parked cursor
		// are all active simultaneously when presence_discard runs at shutdown.
		subscribe_to_conversation(c, 10)
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		begin_presence_batch_wave()
		broadcast_presence_update_by_id(workspace, 10, .UserJoined, "staged")
		buf: [64]byte
		n := pr.serializeSubscribeConvsV2Request({conv_ids = {11, 12}, correlation_id = 51}, buf[:])
		f := make_test_ws_frame(buf[:n], .opBinary, true); defer delete(f)
		ping := make_test_ws_frame([]byte{1, 2}, .opPing, true); defer delete(ping)
		raw := make([]byte, len(f) + len(ping)); defer delete(raw)
		copy(raw, f); copy(raw[len(f):], ping)
		receive_websocket_input(c, raw)
		testing.expect(t, c.presence_input.queued && td.presence_parked.bytes > 0)
		connection_close(b, false)
		nrc_sim_run_all_close_completions(&ctx.sim)
		ctx.conns[2] = nil; connection_test_live_count -= 1
		testing.expect(t, td.presence.fifo_head != 0 && td.presence_batch_count == 1)
		presence_discard()
		testing.expect_value(t, td.presence.live, u32(0))
		testing.expect_value(t, td.presence_batch_count, 0)
		testing.expect_value(t, td.presence_parked.count, 0)
		testing.expect_value(t, td.presence_parked.bytes, 0)
		testing.expect_value(t, td.deferred_input_bytes, uint(0))
		testing.expect_value(t, td.spool.used, u64(0))
	}

	@(test)
	test_presence_empty_room_fifo_yields_and_preexhausted_budget_defers_fanout :: proc(t: ^testing.T) {
		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		workspace :: "empty-fifo-budget"
		a := dm_sim_install(&ctx, 1, workspace, "alice")
		b := dm_sim_install(&ctx, 2, workspace, "bob")
		c := dm_sim_install(&ctx, 3, workspace, "carol")
		d := dm_sim_install(&ctx, 4, workspace, "dave")
		// Subscribe a and b to 100 rooms so closing a queues 100 FIFO leaves, then
		// closing b leaves all 100 rooms empty before presence_run_slice runs.
		// Close d AFTER a so room 200 is deterministically at the FIFO tail after
		// all 100 empty-room entries regardless of map iteration order.
		for room in pr.ConversationID(100) ..< 200 {
			subscribe_to_conversation(a, room)
			subscribe_to_conversation(b, room)
		}
		subscribe_to_conversation(d, 200)
		subscribe_to_conversation(c, 200)
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		nrc_sim_clear_inboxes(&ctx.sim)
		connection_close(a, false)
		connection_close(b, false)
		connection_close(d, false)
		nrc_sim_run_all_close_completions(&ctx.sim)
		ctx.conns[1], ctx.conns[2], ctx.conns[4] = nil, nil, nil; connection_test_live_count -= 3
		// Part A: with sim_units=1, empty-room cleanup must yield in bounded 32-slot
		// chunks rather than draining all 100 empty rooms in one turn.
		td.presence.sim_units = 1
		begin_input_turn()
		begin_presence_batch_wave()
		testing.expect(t, presence_run_slice())
		td.collect_presence_updates = false
		testing.expect(t, td.presence.fifo_head != 0, "empty-room FIFO chain must yield instead of draining in one turn")
		testing.expect(t, td.presence.live > 1 && td.presence.live <= 70)
		// Drain 2 more chunks (total 96 of 100 empty rooms), leaving empty rooms +
		// live room 200 queued, then verify Part B: an already-exhausted turn budget
		// must NOT start a room fanout.
		for _ in 0 ..< 2 {
			begin_input_turn()
			begin_presence_batch_wave()
			_ = presence_run_slice()
			td.collect_presence_updates = false
		}
		testing.expect(t, td.presence.fifo_head != 0)
		nrc_sim_clear_inboxes(&ctx.sim)
		begin_input_turn()
		td.presence.turn_active_time = PRESENCE_TURN_BUDGET
		begin_presence_batch_wave()
		testing.expect(t, !presence_run_slice(), "pre-exhausted turn budget must defer first fanout")
		td.collect_presence_updates = false
		testing.expect(t, presence_gate_closed())
		testing.expect_value(t, len(presence_test_events(t, &ctx.sim, c.sock)), 0)
		// Next turn resets turn_active_time and delivers room 200 cleanly.
		begin_input_turn()
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		events := presence_test_events(t, &ctx.sim, c.sock)
		if !testing.expect_value(t, len(events), 1) do return
		testing.expect(t, events[0].conv_id == 200 && events[0].event_type == .UserLeft && string(events[0].username) == "dave")
		testing.expect_value(t, td.presence.live, u32(1))
	}

	@(test)
	test_presence_nested_dm_status_pauses_across_rooms_and_delivers_all :: proc(t: ^testing.T) {
		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		workspace :: "nested-dm-status"
		alice := simulation_test_install_client(&ctx.sim, 1, workspace, "alice", true)
		bob := simulation_test_install_client(&ctx.sim, 2, workspace, "bob", true)
		carol := simulation_test_install_client(&ctx.sim, 3, workspace, "carol", true)
		ctx.conns[1], ctx.conns[2], ctx.conns[3] = alice, bob, carol
		ws := get_or_create_connection_workspace(alice)
		on_user_connect(ws, intern_username("alice"), true); track_user_connection(alice)
		on_user_connect(ws, intern_username("bob"), true); track_user_connection(bob)
		on_user_connect(ws, intern_username("carol"), true); track_user_connection(carol)
		// Install 4 DM conversations between alice and bob.
		dm_ids := [4]pr.ConversationID{pr.DM_CONV_FLAG | 1, pr.DM_CONV_FLAG | 2, pr.DM_CONV_FLAG | 3, pr.DM_CONV_FLAG | 4}
		for dm_id in dm_ids {
			conv := get_or_create_conversation(ws, dm_id)
			conv.dm_participants = new(DM_Participants)
			conv.dm_participants.user_a = intern_username("alice")
			conv.dm_participants.user_b = intern_username("bob")
			add_user_dm(ws, "alice", dm_id)
			add_user_dm(ws, "bob", dm_id)
			subscribe_to_dm_internal(alice, dm_id)
			subscribe_to_dm_internal(bob, dm_id)
		}
		// Put alice and carol in public room 70; saturate alice's send queue so a
		// presence broadcast in room 70 synchronously closes alice and triggers nested
		// offline DM partner notifications across all 4 DMs.
		subscribe_to_conversation(alice, 70)
		subscribe_to_conversation(carol, 70)
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		nrc_sim_clear_inboxes(&ctx.sim)
		alice.is_sending = true
		for _ in 0 ..< Max_Queue_Size {
			b, err := byte_pool.alloc(td.spool, 2)
			if !testing.expect_value(t, err, mem.Allocator_Error.None) do return
			b[0], b[1] = 0x8a, 0
			testing.expect(t, send_pooled_buffer(alice, b))
		}
		begin_input_turn()
		begin_presence_batch_wave()
		broadcast_presence_update_by_id(workspace, 70, .UserJoined, "trigger")
		// Flush room 70 directly -> overflows and synchronously closes alice.
		testing.expect(t, flush_presence_batch(get_conversation(ws, 70)))
		td.collect_presence_updates = false
		testing.expect(t, alice.state >= .Will_Close, "overflow during room 70 fanout must close alice")
		testing.expect_value(t, td.presence.dm_fifo_count, u32(1))
		// Nested offline DM status must NOT have fanned out synchronously during room 70 flush.
		nrc_sim_run_all_send_completions(&ctx.sim)
		testing.expect_value(t, nrc_sim_client_opcode_count(&ctx.sim, bob.sock, .S_DMPartnerStatus), 0)
		// Finish draining alice's UserLeft FIFO slots first (with sim_units = 1), then
		// verify DM status broadcasts pause cleanly across every single DM room boundary.
		td.presence.sim_units = 1
		for td.presence.fifo_head != 0 || td.presence_batch_count != 0 {
			begin_input_turn()
			begin_presence_batch_wave()
			_, ok := worker_finish_callback_wave(); testing.expect(t, ok)
			nrc_sim_run_all_send_completions(&ctx.sim)
		}
		testing.expect_value(t, td.presence.dm_fifo_count, u32(1))
		testing.expect_value(t, nrc_sim_client_opcode_count(&ctx.sim, bob.sock, .S_DMPartnerStatus), 0)
		for step in 1 ..= 4 {
			begin_input_turn()
			begin_presence_batch_wave()
			did_work, ok := worker_finish_callback_wave()
			testing.expect(t, did_work && ok)
			nrc_sim_run_all_send_completions(&ctx.sim)
			testing.expect_value(t, nrc_sim_client_opcode_count(&ctx.sim, bob.sock, .S_DMPartnerStatus), step)
			testing.expect_value(t, td.presence.dm_fifo_count, u32(step < 4 ? 1 : 0))
		}
		testing.expect(t, !presence_gate_closed())
		alice.is_sending = false
		pump_outbox(alice)
		nrc_sim_run_all_shutdown_sends(&ctx.sim)
		nrc_sim_run_all_timers(&ctx.sim)
		nrc_sim_run_all_close_completions(&ctx.sim)
		ctx.conns[1] = nil; connection_test_live_count -= 1
	}

	@(test)
	test_presence_dm_status_fifo_fairness_under_continuous_refill_and_oom :: proc(t: ^testing.T) {
		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		workspace :: "dm-fifo-refill"
		bob := simulation_test_install_client(&ctx.sim, 0, workspace, "bob", true)
		alice := simulation_test_install_client(&ctx.sim, 1, workspace, "alice", true)
		older := simulation_test_install_client(&ctx.sim, 2, workspace, "older", true)
		ctx.conns[0], ctx.conns[1], ctx.conns[2] = bob, alice, older
		ws := get_or_create_workspace(workspace)
		// Also populate a second workspace with many unrelated DM users to confirm
		// DM status delivery never scans other workspaces.
		other_ws := get_or_create_workspace("dm-unrelated-ws")
		other_buf: [32]byte
		for i in 0 ..< 256 {
			u := fmt.bprintf(other_buf[:], "other-%d", i)
			testing.expect(t, add_user_dm(other_ws, u, pr.ConversationID(pr.DM_CONV_FLAG | u64(9000 + i))))
		}

		alice_dms: [3]pr.ConversationID
		for i in 0 ..< 3 {
			dm_id := pr.ConversationID(pr.DM_CONV_FLAG | u64(200 + i))
			alice_dms[i] = dm_id
			conv := get_or_create_conversation(ws, dm_id)
			conv.dm_participants = new(DM_Participants)
			conv.dm_participants.user_a = intern_username("alice")
			conv.dm_participants.user_b = intern_username("bob")
			testing.expect(t, add_user_dm(ws, "alice", dm_id))
			testing.expect(t, add_user_dm(ws, "bob", dm_id))
			subscribe_to_dm_internal(alice, dm_id)
			subscribe_to_dm_internal(bob, dm_id)
		}
		older_dms: [2]pr.ConversationID
		for i in 0 ..< 2 {
			dm_id := pr.ConversationID(pr.DM_CONV_FLAG | u64(300 + i))
			older_dms[i] = dm_id
			conv := get_or_create_conversation(ws, dm_id)
			conv.dm_participants = new(DM_Participants)
			conv.dm_participants.user_a = intern_username("bob")
			conv.dm_participants.user_b = intern_username("older")
			testing.expect(t, add_user_dm(ws, "older", dm_id))
			testing.expect(t, add_user_dm(ws, "bob", dm_id))
			subscribe_to_dm_internal(older, dm_id)
			subscribe_to_dm_internal(bob, dm_id)
		}
		CHURN_COUNT :: 16
		churn_names: [CHURN_COUNT]string
		churn_name_buf: [32]byte
		for i in 0 ..< CHURN_COUNT {
			name := intern_username(fmt.bprintf(churn_name_buf[:], "churn-%02d", i))
			churn_names[i] = name
			dm_id := pr.ConversationID(pr.DM_CONV_FLAG | u64(500 + i))
			conv := get_or_create_conversation(ws, dm_id)
			conv.dm_participants = new(DM_Participants)
			conv.dm_participants.user_a = intern_username("bob")
			conv.dm_participants.user_b = name
			testing.expect(t, add_user_dm(ws, name, dm_id))
			testing.expect(t, add_user_dm(ws, "bob", dm_id))
			subscribe_to_dm_internal(bob, dm_id)
		}
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		nrc_sim_clear_inboxes(&ctx.sim)

		// Install a total-OOM allocator on context.allocator around ALL status
		// enqueues and slice steps: bounded pre-reserved slots require zero heap allocs.
		saved_alloc := context.allocator
		oom_alloc := mem.Allocator {
			procedure = json_metadata_failing_allocator,
		}
		defer {context.allocator = saved_alloc}

		td.presence.sim_units = 1
		// Step 1: Enqueue alice offline and deliver 1 of her 3 DMs (has_last_conv == true).
		context.allocator = oom_alloc
		notify_dm_partners_status(ws, "alice", false, 100)
		notify_dm_partners_status(ws, "older", false, 101)
		context.allocator = saved_alloc
		testing.expect_value(t, td.presence.dm_fifo_count, u32(2))
		begin_input_turn()
		begin_presence_batch_wave()
		bob.is_sending = true
		context.allocator = oom_alloc
		ran := presence_run_slice()
		context.allocator = saved_alloc
		td.collect_presence_updates = false
		bob.is_sending = false
		pump_outbox(bob)
		testing.expect(t, ran)
		_ = drain_deferred_outbox_pumps()
		nrc_sim_run_all_send_completions(&ctx.sim)
		testing.expect_value(t, nrc_sim_client_opcode_count(&ctx.sim, bob.sock, .S_DMPartnerStatus), 1)

		// Reconnect alice while her started offline cursor is at FIFO head AND
		// refill fresh churn users every single turn while draining.
		context.allocator = oom_alloc
		notify_dm_partners_status(ws, "alice", true, 200)
		context.allocator = saved_alloc
		testing.expect_value(t, td.presence.dm_fifo_count, u32(2))

		next_churn := 0
		for turn := 0; turn < 64 && presence_gate_closed(); turn += 1 {
			if next_churn < CHURN_COUNT {
				context.allocator = oom_alloc
				notify_dm_partners_status(ws, churn_names[next_churn], false, u64(300 + next_churn))
				context.allocator = saved_alloc
				next_churn += 1
			}
			before_count := nrc_sim_client_opcode_count(&ctx.sim, bob.sock, .S_DMPartnerStatus)
			begin_input_turn()
			begin_presence_batch_wave()
			bob.is_sending = true
			context.allocator = oom_alloc
			step_work := presence_run_slice()
			context.allocator = saved_alloc
			td.collect_presence_updates = false
			bob.is_sending = false
			pump_outbox(bob)
			testing.expect(t, step_work)
			_ = drain_deferred_outbox_pumps()
			nrc_sim_run_all_send_completions(&ctx.sim)
			after_count := nrc_sim_client_opcode_count(&ctx.sim, bob.sock, .S_DMPartnerStatus)
			testing.expect_value(t, after_count - before_count, 1)
		}
		testing.expect(t, !presence_gate_closed())
		testing.expect_value(t, next_churn, CHURN_COUNT)

		// Decode exact delivery order received by bob:
		// 1) alice's 3 online frames end with online == true (overwriting her partial offline)
		// 2) older starts on the very first turn after alice's step (strictly before
		//    any churn-* user) and completes both DMs promptly under round-robin despite
		//    continuous refill of all 16 churn-* users.
		alice_final: [3]int
		older_seen := 0
		first_older_index := -1
		last_older_index := -1
		first_churn_index := -1
		churn_seen := 0
		msg_idx := 0
		for i in 0 ..< nrc_sim_client_frame_count(&ctx.sim, bob.sock) {
			payload, frame_ok := nrc_sim_frame_protocol_payload(nrc_sim_client_frame(&ctx.sim, bob.sock, i))
			if !frame_ok || len(payload) < 2 || pr.get_opcode(payload) != .S_DMPartnerStatus do continue
			msg, err := pr.parseDMPartnerStatusMessage(payload)
			if !testing.expect_value(t, err, pr.ProtocolParseError(nil)) do continue
			if msg.username == "alice" {
				for dm_id, j in alice_dms {
					if msg.conv_id == dm_id do alice_final[j] = msg.online ? 2 : 1
				}
			} else if msg.username == "older" {
				if first_older_index == -1 do first_older_index = msg_idx
				older_seen += 1
				last_older_index = msg_idx
			} else {
				if first_churn_index == -1 do first_churn_index = msg_idx
				churn_seen += 1
			}
			msg_idx += 1
		}
		for j in 0 ..< 3 do testing.expect_value(t, alice_final[j], 2)
		testing.expect_value(t, older_seen, 2)
		testing.expect_value(t, churn_seen, CHURN_COUNT)
		testing.expect(
			t,
			first_older_index >= 0 && first_older_index < first_churn_index,
			"older DM status entry must advance before any newly refilled churn entry",
		)
		testing.expect(
			t,
			last_older_index >= 0 && last_older_index < 6,
			"older DM status entry must complete in bounded round-robin turns under continuous refill",
		)
	}

	@(test)
	test_presence_dm_status_flapping_head_cannot_starve_waiting_user :: proc(t: ^testing.T) {
		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		workspace :: "dm-flapping-head"
		bob := simulation_test_install_client(&ctx.sim, 0, workspace, "bob", true)
		alice := simulation_test_install_client(&ctx.sim, 1, workspace, "alice", true)
		waiting := simulation_test_install_client(&ctx.sim, 2, workspace, "waiting", true)
		ctx.conns[0], ctx.conns[1], ctx.conns[2] = bob, alice, waiting
		ws := get_or_create_workspace(workspace)

		alice_dms: [3]pr.ConversationID
		for i in 0 ..< 3 {
			dm_id := pr.ConversationID(pr.DM_CONV_FLAG | u64(600 + i))
			alice_dms[i] = dm_id
			conv := get_or_create_conversation(ws, dm_id)
			conv.dm_participants = new(DM_Participants)
			conv.dm_participants.user_a = intern_username("alice")
			conv.dm_participants.user_b = intern_username("bob")
			testing.expect(t, add_user_dm(ws, "alice", dm_id))
			testing.expect(t, add_user_dm(ws, "bob", dm_id))
			subscribe_to_dm_internal(alice, dm_id)
			subscribe_to_dm_internal(bob, dm_id)
		}
		waiting_dms: [2]pr.ConversationID
		for i in 0 ..< 2 {
			dm_id := pr.ConversationID(pr.DM_CONV_FLAG | u64(610 + i))
			waiting_dms[i] = dm_id
			conv := get_or_create_conversation(ws, dm_id)
			conv.dm_participants = new(DM_Participants)
			conv.dm_participants.user_a = intern_username("bob")
			conv.dm_participants.user_b = intern_username("waiting")
			testing.expect(t, add_user_dm(ws, "waiting", dm_id))
			testing.expect(t, add_user_dm(ws, "bob", dm_id))
			subscribe_to_dm_internal(waiting, dm_id)
			subscribe_to_dm_internal(bob, dm_id)
		}
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		nrc_sim_clear_inboxes(&ctx.sim)

		td.presence.sim_units = 1
		// Queue alice at FIFO head and waiting behind her.
		notify_dm_partners_status(ws, "alice", false, 100)
		notify_dm_partners_status(ws, "waiting", false, 101)
		testing.expect_value(t, td.presence.dm_fifo_count, u32(2))

		// Repeatedly flap alice's status after EVERY single room step while
		// waiting is queued: waiting must still complete both DMs during the churn.
		alice_state := false
		waiting_completed_during_churn := false
		for step in 0 ..< 8 {
			begin_input_turn()
			begin_presence_batch_wave()
			step_work, step_ok := worker_finish_callback_wave()
			testing.expect(t, step_work && step_ok)
			_ = drain_deferred_outbox_pumps()
			nrc_sim_run_all_send_completions(&ctx.sim)

			// Count how many DMs waiting has delivered so far.
			waiting_done := 0
			for i in 0 ..< nrc_sim_client_frame_count(&ctx.sim, bob.sock) {
				payload, frame_ok := nrc_sim_frame_protocol_payload(nrc_sim_client_frame(&ctx.sim, bob.sock, i))
				if !frame_ok || len(payload) < 2 || pr.get_opcode(payload) != .S_DMPartnerStatus do continue
				msg, err := pr.parseDMPartnerStatusMessage(payload)
				if err == nil && msg.username == "waiting" do waiting_done += 1
			}
			if waiting_done == 2 {
				waiting_completed_during_churn = true
			}
			// Flap alice on every step (final churn state online = true at ts = 999).
			alice_state = !alice_state
			ts := step == 7 ? u64(999) : u64(200 + step)
			if step == 7 do alice_state = true
			notify_dm_partners_status(ws, "alice", alice_state, ts)
		}
		testing.expect(t, waiting_completed_during_churn, "waiting user must finish all DMs even while head user flaps on every step")

		// Churn ends with alice's final state (online = true, ts = 999).
		// Drain remaining turns and verify all 3 of alice's DMs end with that exact final state.
		for turn := 0; turn < 16 && presence_gate_closed(); turn += 1 {
			begin_input_turn()
			begin_presence_batch_wave()
			step_work, step_ok := worker_finish_callback_wave()
			testing.expect(t, step_work && step_ok)
			_ = drain_deferred_outbox_pumps()
			nrc_sim_run_all_send_completions(&ctx.sim)
		}
		testing.expect(t, !presence_gate_closed())

		alice_final_online: [3]bool
		alice_final_ts: [3]u64
		waiting_final_seen: [2]bool
		for i in 0 ..< nrc_sim_client_frame_count(&ctx.sim, bob.sock) {
			payload, frame_ok := nrc_sim_frame_protocol_payload(nrc_sim_client_frame(&ctx.sim, bob.sock, i))
			if !frame_ok || len(payload) < 2 || pr.get_opcode(payload) != .S_DMPartnerStatus do continue
			msg, err := pr.parseDMPartnerStatusMessage(payload)
			if !testing.expect_value(t, err, pr.ProtocolParseError(nil)) do continue
			if msg.username == "alice" {
				for dm_id, j in alice_dms {
					if msg.conv_id == dm_id {
						alice_final_online[j] = msg.online
						alice_final_ts[j] = msg.last_seen
					}
				}
			} else if msg.username == "waiting" {
				for dm_id, j in waiting_dms {
					if msg.conv_id == dm_id && !msg.online do waiting_final_seen[j] = true
				}
			}
		}
		for j in 0 ..< 2 do testing.expect(t, waiting_final_seen[j])
		for j in 0 ..< 3 {
			testing.expect(t, alice_final_online[j], "every alice DM must end online after flapping stops")
			testing.expect_value(t, alice_final_ts[j], u64(999))
		}
	}

	@(test)
	test_presence_dm_slots_bounded_capacity_and_oom_recovery :: proc(t: ^testing.T) {
		original := context.allocator
		tracker: mem.Tracking_Allocator
		mem.tracking_allocator_init(&tracker, original, original)
		defer mem.tracking_allocator_destroy(&tracker)
		context.allocator = mem.tracking_allocator(&tracker)
		defer {context.allocator = original}

		ws := new(Workspace_State)
		ws.user_dms = make(map[string]User_DMs, 4)
		defer {
			presence_discard()
			for _, dms in ws.user_dms {
				delete(dms.ids)
				delete(dms.username)
			}
			delete(ws.user_dms)
			free(ws)
			testing.expect_value(t, len(tracker.allocation_map), 0)
			testing.expect_value(t, len(tracker.bad_free_array), 0)
		}

		// Under OOM, add_user_dm must fail cleanly without inserting into ws.user_dms.
		context.allocator = mem.Allocator {
			procedure = json_metadata_failing_allocator,
		}
		testing.expect_value(t, presence_dm_reserve(), u32(0))
		context.allocator = mem.tracking_allocator(&tracker)
		testing.expect(t, !presence_dm_probe_slots(PRESENCE_DM_CAP + 1))

		// Fill all PRESENCE_DM_CAP slots and verify exact bounded cap + reuse.
		ids := make([]u32, PRESENCE_DM_CAP, original)
		defer delete(ids, original)
		for i in 0 ..< PRESENCE_DM_CAP {
			id := presence_dm_reserve()
			if !testing.expect_value(t, id, u32(i + 1)) do return
			ids[i] = id
		}
		testing.expect_value(t, presence_dm_reserve(), u32(0))
		// With the bounded pool full, add_user_dm refuses a brand-new user cleanly.
		testing.expect(t, !add_user_dm(ws, "overflow-user", pr.ConversationID(pr.DM_CONV_FLAG | 1)))
		testing.expect(t, "overflow-user" not_in ws.user_dms)
		// Releasing 1 slot restores admission and remove_user_dm releases it back.
		presence_dm_release_slot(ids[256])
		testing.expect(t, add_user_dm(ws, "admitted-user", pr.ConversationID(pr.DM_CONV_FLAG | 1)))
		testing.expect(t, "admitted-user" in ws.user_dms)
		testing.expect_value(t, presence_dm_reserve(), u32(0))
		remove_user_dm(ws, "admitted-user", pr.ConversationID(pr.DM_CONV_FLAG | 1))
		testing.expect(t, "admitted-user" not_in ws.user_dms)
		testing.expect_value(t, presence_dm_reserve(), ids[256])
		fmt.printf("DM status pool peak: %d slots, %d bytes accounted total (< 32 MiB)\n", PRESENCE_DM_CAP, PRESENCE_ACCOUNTED_BYTES)
	}

	Budget_Advance_Alloc :: struct {
		inner:      mem.Allocator,
		world:      ^Sim_World,
		fired:      bool,
		fail_alloc: bool,
	}

	budget_advance_alloc_proc :: proc(
		allocator_data: rawptr,
		mode: mem.Allocator_Mode,
		size, alignment: int,
		old_memory: rawptr,
		old_size: int,
		location := #caller_location,
	) -> (
		[]byte,
		mem.Allocator_Error,
	) {
		state := (^Budget_Advance_Alloc)(allocator_data)
		if state.fail_alloc && (mode == .Alloc || mode == .Alloc_Non_Zeroed) {
			if !state.fired {
				state.fired = true
				state.world.now += PRESENCE_TURN_BUDGET
			}
			return nil, .Out_Of_Memory
		}
		data, err := state.inner.procedure(state.inner.data, mode, size, alignment, old_memory, old_size, location)
		if !state.fired && (mode == .Alloc || mode == .Alloc_Non_Zeroed) && err == .None {
			state.fired = true
			state.world.now += PRESENCE_TURN_BUDGET
		}
		return data, err
	}

	@(test)
	test_presence_budget_recheck_after_short_materialization_defers_flush :: proc(t: ^testing.T) {
		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		workspace :: "short-stage-recheck"
		obs := simulation_test_install_client(&ctx.sim, 0, workspace, "obs", true)
		departing := simulation_test_install_client(&ctx.sim, 1, workspace, "departing", true)
		probe := simulation_test_install_client(&ctx.sim, 2, "other", "probe", true)
		ctx.conns[0], ctx.conns[1], ctx.conns[2] = obs, departing, probe
		subscribe_to_conversation(obs, 80)
		subscribe_to_conversation(departing, 80)
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		nrc_sim_clear_inboxes(&ctx.sim)

		// Departing leaves only 1 room (< 32 staged entries, so the modulo-32
		// check inside the staging loop never fires).
		connection_close(departing, false)
		nrc_sim_run_all_close_completions(&ctx.sim)
		ctx.conns[1] = nil; connection_test_live_count -= 1
		testing.expect(t, td.presence.fifo_head != 0)

		// Advance simulated clock by PRESENCE_TURN_BUDGET during materialization's
		// spool allocation; the post-materialization recheck must defer flush.
		saved_backing := td.spool.backing_allocator
		hook := Budget_Advance_Alloc {
			inner = saved_backing,
			world = &ctx.sim.world,
		}
		td.spool.backing_allocator = mem.Allocator {
			procedure = budget_advance_alloc_proc,
			data      = &hook,
		}
		begin_input_turn()
		begin_presence_batch_wave()
		did_work, ok := worker_finish_callback_wave()
		td.spool.backing_allocator = saved_backing
		testing.expect(t, did_work && ok && hook.fired)
		testing.expect_value(t, td.presence.fifo_head, u32(0))
		testing.expect_value(t, td.presence_batch_count, 1)
		testing.expect(t, presence_gate_closed())
		_ = drain_deferred_outbox_pumps()
		nrc_sim_run_all_send_completions(&ctx.sim)
		testing.expect_value(t, nrc_sim_client_opcode_count(&ctx.sim, obs.sock, .S_RoomPresenceUpdate), 0)

		// Independent Ping must still be served before the deferred flush runs.
		ping_buf: [32]byte
		ping_n := pr.serializePingRequest(77, ping_buf[:])
		ping_ws := make_test_ws_frame(ping_buf[:ping_n], .opBinary, true); defer delete(ping_ws)
		begin_input_turn()
		begin_presence_batch_wave()
		receive_websocket_input(probe, ping_ws)
		nrc_sim_run_all_send_completions(&ctx.sim)
		testing.expect_value(t, nrc_sim_client_opcode_count(&ctx.sim, probe.sock, .S_Pong), 1)
		// Next slice flushes the already-staged batch cleanly.
		did_work, ok = worker_finish_callback_wave()
		testing.expect(t, did_work && ok)
		_ = drain_deferred_outbox_pumps()
		nrc_sim_run_all_send_completions(&ctx.sim)
		testing.expect_value(t, nrc_sim_client_opcode_count(&ctx.sim, obs.sock, .S_RoomPresenceUpdate), 1)
		testing.expect(t, !presence_gate_closed())
	}

	@(test)
	test_presence_budget_recheck_oom_on_first_staging_defers_blocking_flush :: proc(t: ^testing.T) {
		ctx: Sim_Test_Context
		simulation_test_begin(&ctx)
		defer simulation_test_end(&ctx)
		workspace :: "oom-first-stage-recheck"
		obs := simulation_test_install_client(&ctx.sim, 0, workspace, "obs", true)
		dep1 := simulation_test_install_client(&ctx.sim, 1, workspace, "dep1", true)
		dep2 := simulation_test_install_client(&ctx.sim, 2, workspace, "dep2", true)
		probe := simulation_test_install_client(&ctx.sim, 3, "other", "probe", true)
		ctx.conns[0], ctx.conns[1], ctx.conns[2], ctx.conns[3] = obs, dep1, dep2, probe
		subscribe_to_conversation(obs, 81)
		subscribe_to_conversation(dep1, 81)
		subscribe_to_conversation(dep2, 81)
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		nrc_sim_clear_inboxes(&ctx.sim)

		// Stage dep1's UserLeft into td.presence_batches[0] (exact-sized single
		// frame buffer), then queue dep2's UserLeft at fifo_head so growing the
		// existing batch for room 81 requires byte_pool.alloc(PRESENCE_BATCH_BYTES).
		connection_close(dep1, false)
		nrc_sim_run_all_close_completions(&ctx.sim)
		ctx.conns[1] = nil; connection_test_live_count -= 1
		staged_ok, _, _, _ := presence_materialize_head()
		testing.expect(t, staged_ok)
		testing.expect_value(t, td.presence_batch_count, 1)
		testing.expect_value(t, td.presence.fifo_head, u32(0))

		connection_close(dep2, false)
		nrc_sim_run_all_close_completions(&ctx.sim)
		ctx.conns[2] = nil; connection_test_live_count -= 1
		testing.expect(t, td.presence.fifo_head != 0)

		// First staging attempt in this turn fails with OOM AND exhausts the 250us
		// budget (staged == 0, blocking == room 81). The worker must NOT flush the
		// blocking batch in this turn; it must defer until after I/O.
		saved_backing := td.spool.backing_allocator
		hook := Budget_Advance_Alloc {
			inner      = saved_backing,
			world      = &ctx.sim.world,
			fail_alloc = true,
		}
		td.spool.backing_allocator = mem.Allocator {
			procedure = budget_advance_alloc_proc,
			data      = &hook,
		}
		begin_input_turn()
		begin_presence_batch_wave()
		_, ok := worker_finish_callback_wave()
		testing.expect(t, ok && hook.fired)
		testing.expect_value(t, td.presence_batch_count, 1)
		testing.expect(t, td.presence.fifo_head != 0)
		testing.expect(t, td.presence.deferred_flush_conv != nil)
		testing.expect(t, presence_gate_closed())
		_ = drain_deferred_outbox_pumps()
		nrc_sim_run_all_send_completions(&ctx.sim)
		testing.expect_value(t, nrc_sim_client_opcode_count(&ctx.sim, obs.sock, .S_RoomPresenceUpdate), 0)

		// Independent Ping runs during I/O before the deferred flush executes.
		td.spool.backing_allocator = saved_backing
		ping_buf: [32]byte
		ping_n := pr.serializePingRequest(88, ping_buf[:])
		ping_ws := make_test_ws_frame(ping_buf[:ping_n], .opBinary, true); defer delete(ping_ws)
		begin_input_turn()
		begin_presence_batch_wave()
		receive_websocket_input(probe, ping_ws)
		nrc_sim_run_all_send_completions(&ctx.sim)
		testing.expect_value(t, nrc_sim_client_opcode_count(&ctx.sim, probe.sock, .S_Pong), 1)

		// Even if OOM still persists on the next turn, the deferred blocking batch
		// MUST flush first (guaranteed forward progress without livelock).
		hook.fired = false
		td.spool.backing_allocator = mem.Allocator {
			procedure = budget_advance_alloc_proc,
			data      = &hook,
		}
		saved_logger := context.logger
		context.logger = {}
		did_work, ok2 := worker_finish_callback_wave()
		context.logger = saved_logger
		td.spool.backing_allocator = saved_backing
		testing.expect(t, did_work && ok2)
		_ = drain_deferred_outbox_pumps()
		nrc_sim_run_all_send_completions(&ctx.sim)
		testing.expect_value(t, nrc_sim_client_opcode_count(&ctx.sim, obs.sock, .S_RoomPresenceUpdate), 1)
		testing.expect_value(t, td.presence_batch_count, 0)
		testing.expect(t, td.presence.fifo_head != 0)

		// Once OOM clears and the 1ms backoff elapses, dep2 drains cleanly too.
		ctx.sim.world.now += 2 * time.Millisecond
		testing.expect(t, simulation_test_publish_output(&ctx.sim))
		testing.expect_value(t, nrc_sim_client_opcode_count(&ctx.sim, obs.sock, .S_RoomPresenceUpdate), 2)
		testing.expect(t, !presence_gate_closed())
	}
} else {
	_ :: byte_pool.alloc
	_ :: fmt.printf
	_ :: mem.Allocator
	_ :: time.Microsecond

	@(test)
	test_presence_active_timing_records_real_fanout_and_dm_status :: proc(t: ^testing.T) {
		worker_state_init_core(nil, 99, 8)
		defer worker_state_destroy_core_for_test()
		ws := get_or_create_workspace("presence-timing")
		a := connection_test_install_fake(
			{
				sock = connection_test_fake_socket(201),
				state = .Idle,
				workspace_id = "presence-timing",
				authenticated = true,
				verified_username = "alice",
				init_send_queue = true,
			},
		)
		b := connection_test_install_fake(
			{
				sock = connection_test_fake_socket(202),
				state = .Idle,
				workspace_id = "presence-timing",
				authenticated = true,
				verified_username = "bob",
				init_send_queue = true,
			},
		)
		assert(a != nil && b != nil)
		defer {
			discard_deferred_outbox_pumps()
			presence_discard()
			send_queue_drain(a); send_queue_drain(b)
			cleanup_connection_subscriptions(a); untrack_user_connection(a); remove_all_rooms(a)
			cleanup_connection_subscriptions(b); untrack_user_connection(b); remove_all_rooms(b)
			connection_test_uninstall(a); connection_test_uninstall(b)
		}
		a.is_sending, b.is_sending = true, true
		on_user_connect(ws, intern_username("alice"), true); track_user_connection(a)
		on_user_connect(ws, intern_username("bob"), true); track_user_connection(b)
		subscribe_to_conversation(a, 50)
		subscribe_to_conversation(b, 50)
		dm_id := pr.ConversationID(pr.DM_CONV_FLAG | 50)
		conv := get_or_create_conversation(ws, dm_id)
		conv.dm_participants = new(DM_Participants)
		conv.dm_participants.user_a = intern_username("alice")
		conv.dm_participants.user_b = intern_username("bob")
		add_user_dm(ws, "alice", dm_id); add_user_dm(ws, "bob", dm_id)
		subscribe_to_dm_internal(a, dm_id); subscribe_to_dm_internal(b, dm_id)
		// Verify send_shared_presence_to_subscribers_conv charges active turn time
		// across the actual fanout call (not prematurely before it).
		presence_begin_turn()
		update := pr.RoomPresenceUpdate {
			conv_id    = 50,
			sequence   = 1,
			event_type = .UserJoined,
			username   = transmute([]byte)string("alice"),
		}
		buf := create_shared_presence_broadcast_buffer(update)
		testing.expect(t, buf != nil)
		if buf != nil {
			_ = send_shared_presence_to_subscribers_conv(get_conversation(ws, 50), buf)
		}
		testing.expect(t, td.presence.turn_scope_depth == 0 && td.presence.turn_active_time > 0, "room fanout must accumulate non-zero active presence time")
		// Verify notify_dm_partners_status charges active turn time across actual work.
		presence_begin_turn()
		notify_dm_partners_status(ws, "alice", true, 12345)
		testing.expect(
			t,
			td.presence.turn_scope_depth == 0 && td.presence.turn_active_time > 0,
			"DM status notification must accumulate non-zero active presence time",
		)
	}
}
