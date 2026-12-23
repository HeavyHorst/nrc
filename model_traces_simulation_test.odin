package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import pr "protocol"
import sql "sqlite"
import db "workspace_db"

when NRC_SIMULATION {
	model_observe :: proc(log: ^strings.Builder, name: string, state: $T) {
		if log == nil do return
		data, err := json.marshal(state)
		assert(err == nil)
		defer delete(data)
		fmt.sbprint(log, `{"tag":"trace","event":{"name":"`, name, `","state":`, string(data), "}}\n", sep = "")
	}

	model_save :: proc(t: ^testing.T, dir: string, index: int, log: strings.Builder) {
		if dir == "" do return
		path := fmt.aprintf("%s/%d.ndjson", dir, index)
		defer delete(path)
		testing.expect_value(t, os.write_entire_file(path, transmute([]byte)strings.to_string(log)), nil)
	}

	@(test)
	test_model_close_barrier :: proc(t: ^testing.T) {
		dir := os.get_env_alloc("NRC_LIFECYCLE_TRACES", context.allocator)
		defer delete(dir)
		modes := [?]Global_Event_Close_Mode{.Physical, .Partial_Send, .Partial_Send_Error}
		for scenario in 0 ..< 2 * len(modes) {
			mode := modes[scenario / 2]
			campaign: Global_Event_Campaign
			started := global_event_campaign_begin(&campaign, mode)
			defer global_event_campaign_end(&campaign)
			if !testing.expect(t, started) do return
			log := strings.builder_make()
			defer strings.builder_destroy(&log)
			actions := [?]Global_Event_Action{.Run_Send, .Start_Close, .Run_Send, .Run_Receive, .Run_Close, .Install_Replacement}
			if scenario % 2 == 1 do actions[2], actions[3] = actions[3], actions[2]
			for action, i in actions {
				if i == 0 && mode == .Physical do continue
				if !testing.expect_value(t, global_event_campaign_run(&campaign, action), "") do return
				old := global_event_old_connection(&campaign)
				sim := &campaign.ctx.sim
				sends, receives := nrc_sim_send_completion_count(sim), nrc_sim_receive_event_count(sim)
				closes := nrc_sim_close_completion_count(sim)
				testing.expect(t, closes == 0 || sends + receives == 0, "close submitted with outstanding I/O")
				if dir != "" {
					name := fmt.aprintf("%v", action)
					defer delete(name)
					State :: struct {
						pins, sends, receives, closes, callbacks, errors: int,
						retained, mapped:                                 bool,
					}
					model_observe(
						&log,
						i == 0 ? (mode == .Partial_Send ? "Partial" : "PartialError") : name,
						State {
							old != nil ? int(old.pending_io) : 0,
							sends,
							receives,
							closes,
							campaign.send_record.callback_count,
							campaign.send_record.error_count,
							old != nil,
							connection_get(campaign.old_sock) != nil,
						},
					)
				}
			}
			testing.expect_value(t, global_event_campaign_finish_check(&campaign), "")
			model_save(t, dir, scenario, log)
		}
	}

	model_stream_observe :: proc(log: ^strings.Builder, name: string, visible, consumed: int) {
		State :: struct {
			pending, credits, frames, reads, consumed: int,
			charged:                                   bool,
		}
		port := td.database.port
		model_observe(log, name, State{len(td.database.pending), port.in_flight, visible, worker_db_test_count, consumed, port.charged_bytes != 0})
	}

	@(test)
	test_model_sqlite_streams :: proc(t: ^testing.T) {
		dir := os.get_env_alloc("NRC_STREAM_TRACES", context.allocator)
		defer delete(dir)
		for scenario in 0 ..< 3 {
			ctx: Sim_Test_Context
			simulation_test_begin(&ctx)
			defer simulation_test_end(&ctx)
			workspace :: "model-stream"
			database := simulation_test_start_db(workspace, worker_db_test_spool_command)
			defer simulation_test_stop_db(database)
			sim := &ctx.sim
			a := simulation_test_install_client(sim, 0, workspace, "alice", true)
			b := simulation_test_install_client(sim, 1, workspace, "bob", true)
			ctx.conns[0], ctx.conns[1] = a, b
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
			if !testing.expect(t, worker_db_submit(a, stream, 71, worker_db_complete_command)) do return
			a_id := td.database.next_request
			if !testing.expect(t, worker_db_submit(a, get, 82, worker_db_test_callback)) do return
			read_id := td.database.next_request
			b_id: u64
			log := strings.builder_make()
			defer strings.builder_destroy(&log)
			offsets: [2]int
			cancelled := false
			for step := 0; len(td.database.pending) > 0; step += 1 {
				id := simulation_test_capture_db(t, sim)
				job := sim.world.events[nrc_sim_db_event_index(&sim.world)].payload.(Sim_DB_Completion).job
				pending := td.database.pending[job.request.request_id]
				if !testing.expect_value(t, job.result.status, sql.OK) do return
				name := "Read"
				n := job.result.command.count
				request_id := job.request.request_id
				index := request_id == b_id ? 1 : 0
				client := index == 0 ? a : b
				testing.expect_value(t, pending.handle, client.handle)
				cancel := false
				if request_id == read_id {
					testing.expect_value(t, pending.correlation, u32(82))
					testing.expect_value(t, job.request.operation, db.Operation.Get_Task)
					testing.expect_value(t, offsets[0], 200)
				} else {
					testing.expect(t, request_id == a_id || (b_id != 0 && request_id == b_id))
					testing.expect_value(t, pending.correlation, index == 0 ? u32(71) : u32(93))
					if !testing.expect(t, n > 0 && offsets[index] + n <= 200) do return
					testing.expect_value(t, job.result.command.more, offsets[index] + n < 200)
					cancel = index == 0 && !cancelled && (scenario == 1 || scenario == 2 && offsets[0] > 0)
					cancelled = cancelled || cancel
					name = cancel ? "CancelA" : (index == 0 ? "ChunkA" : "ChunkB")
				}
				if cancel {
					testing.expect(t, sim_world_cancel_event(&sim.world, id))
				} else {
					testing.expect(t, sim_world_run_runnable_rank(&sim.world, 0, .DB_Completion))
				}
				testing.expect(t, simulation_test_publish_output(sim))
				visible := nrc_sim_client_frame_count(sim, client.sock)
				testing.expect(t, !cancelled || index != 0 || visible == 0, "cancelled stream published a suffix")
				testing.expect_value(t, visible, cancelled && index == 0 ? 0 : n)
				testing.expect_value(t, nrc_sim_client_frame_count(sim, index == 0 ? b.sock : a.sock), 0)
				for i in 0 ..< visible {
					payload, ok := nrc_sim_frame_protocol_payload(nrc_sim_client_frame(sim, client.sock, i))
					if !testing.expect(t, ok) do return
					msg, err := pr.parseAssetDeletedMessage(payload)
					testing.expect(t, err == nil && msg.asset_id == u64(index * 1000 + offsets[index] + i + 1))
				}
				nrc_sim_clear_inboxes(sim)
				offsets[index] += n
				if dir != "" do model_stream_observe(&log, name, visible, n)
				// Hold back B until the first two chunks so cancellation replay has a deterministic prefix.
				if step == 1 {
					stream.scope = 1000
					if !testing.expect(t, worker_db_submit(b, stream, 93, worker_db_complete_command)) do return
					b_id = td.database.next_request
					if dir != "" do model_stream_observe(&log, "SubmitB", 0, 0)
				}
			}
			testing.expect(t, offsets == [2]int{200, 200} && worker_db_test_count == 1)
			testing.expect(t, worker_db_test_results[0].correlation == 82 && worker_db_test_results[0].handle == a.handle)
			testing.expect_value(t, sim_worker_quiescence_reason([]Connection_Handle{a.handle, b.handle}, baseline), "")
			model_save(t, dir, scenario, log)
		}
	}
} else {
	_ :: json.marshal
	_ :: fmt.aprintf
	_ :: os.write_entire_file
	_ :: strings.Builder
	_ :: testing.expect
	_ :: pr.Opcode
	_ :: sql.OK
	_ :: db.Request
}
