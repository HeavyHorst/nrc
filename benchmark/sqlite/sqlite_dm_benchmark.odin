package sqlite_bench

import nrc "../.."

import "../../clock"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import pr "../../protocol"
import sql "../../sqlite"
import db "../../workspace_db"

@(test)
benchmark_sqlite_dm :: proc(t: ^testing.T) {
	enabled := os.get_env("BENCH_SQLITE_DM", context.allocator); defer delete(enabled)
	if enabled != "1" do return
	base := os.get_env("BENCH_SQLITE_DIR", context.allocator); defer delete(base)
	for n in ([3]int{1000, 10000, 100000}) {
		dir, err := os.make_directory_temp(base, "nrc-sqlite-dm-*", context.allocator)
		if !testing.expect(t, err == nil) do return
		defer {os.remove_all(dir); delete(dir)}
		name := fmt.aprintf("%s/shard.sqlite3", dir); defer delete(name)
		path := strings.clone_to_cstring(name); defer delete(path)
		store, rc := db.open(path, create = true)
		if !testing.expect_value(t, rc, sql.OK) do return
		defer db.close(&store)
		assert(db.begin(&store) == sql.OK)
		ids: [64]u64
		// 500 results fit the production command's 128 KiB response budget.
		growing_count := n / 200
		for i in 0 ..< n {
			// Exercise both membership indexes with fixed and growing viewer sets.
			peer := fmt.aprintf("%s%06d", i % 2 == 0 ? "a" : "z", i); defer delete(peer)
			actor := "viewer" if i < len(ids) else "grower" if i >= n - growing_count else "outsider"
			id := pr.make_dm_conversation_id(actor, peer)
			if i < len(ids) do ids[i] = id
			wire: [128]byte
			length := pr.serializeStartDMRequest(peer, 17, wire[:])
			request := db.Request {
				opcode           = .C_StartDM,
				workspace        = "bench",
				actor            = actor,
				body             = wire[2:length],
				dm_target_online = true,
			}
			output := db.Command_Output {
				limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE,
			}
			defer db.destroy_command_output(&output)
			assert(nrc.sqlite_execute_task_command(&store, &request, &output) == sql.OK)
			assert(len(output.dm_states) == 1 && output.dm_states[0].id == id && output.dm_states[0].members == 3)
		}
		assert(db.commit(&store) == sql.OK)
		for label in ([?]string{"list_64", "list_growing", "authorize_1", "authorize_64", "authorize_denied", "subscribe_v1_mixed", "send_v1", "send_v2", "history_before", "replay_after", "start_existing", "leave", "start_new"}) {
			wire: [1024]byte
			request := db.Request {
				workspace        = "bench",
				actor            = "viewer",
				dm_target_online = true,
			}
			length, count := 0, 1
			switch label {
			case "list_64", "list_growing":
				length = pr.serializeListDMsRequest(17, wire[:]); count = len(ids)
				if label == "list_growing" {request.actor = "grower"; count = growing_count}
			case "authorize_1", "authorize_64", "authorize_denied":
				if label == "authorize_64" do count = len(ids)
				if label == "authorize_denied" do request.actor = "outsider"
				length = pr.serializeSubscribeConvsV2Request({conv_ids = ids[:count], correlation_id = 17}, wire[:])
			case "subscribe_v1_mixed":
				count = 2
				length = pr.serializeSubscribeConvsRequest({ids[0], pr.make_dm_conversation_id("outsider", "a000064")}, wire[:])
			case "send_v1":
				length = pr.serializeSendMessageRequest(ids[0], 17, .PlainText, transmute([]byte)string("message"), wire[:])
			case "send_v2":
				message_id: pr.ClientMessageID; message_id[0] = 1
				length = pr.serializeSendMessageV2Request(
					{
						conv_id = ids[0],
						client_message_id = message_id,
						correlation_id = 17,
						content_type = .PlainText,
						content = transmute([]byte)string("message"),
					},
					wire[:],
				)
			case "history_before", "replay_after":
				length = pr.serializeMessageRangeRequest(
					label == "history_before" ? .C_ListMessagesBefore : .C_ReplayMessagesAfter,
					{conv_id = ids[0], cursor = 10, limit = 16, correlation_id = 17},
					wire[:],
				)
			case "start_existing":
				length = pr.serializeStartDMRequest("a000000", 17, wire[:])
			case "leave":
				length = pr.serializeLeaveDMRequest(ids[0], 17, wire[:])
			}
			elapsed: i64; rounds := 0
			for elapsed < 600_000_000 {
				expected := ids[0]
				if label == "start_new" {
					peer := fmt.aprintf("new%06d", rounds); defer delete(peer)
					length = pr.serializeStartDMRequest(peer, 17, wire[:]); expected = pr.make_dm_conversation_id("viewer", peer)
				}
				assert(length > 2)
				request.opcode = pr.get_opcode(wire[:length]); request.body = wire[2:length]
				output := db.Command_Output {
					limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE,
				}
				defer db.destroy_command_output(&output)
				start := clock.now_monotonic()
				assert(db.begin(&store) == sql.OK)
				assert(nrc.sqlite_execute_task_command(&store, &request, &output) == sql.OK)
				assert(db.commit(&store) == sql.OK)
				elapsed += i64(time.diff(start, clock.now_monotonic()))
				if label == "authorize_denied" {
					if !testing.expect(t, output.count == 1 && pr.get_opcode(output.frames[0].payload) == .S_ErrorResponse && len(output.dm_states) == 1 && output.dm_states[0].id == 0) do return
				} else {
					if !testing.expect(t, output.count == 0 && len(output.dm_states) == count) do return
					if label == "list_64" || label == "list_growing" {
						previous: u64
						for state in output.dm_states {
							if !testing.expect(t, state.id > previous && state.members == 3 && (state.user_a == request.actor || state.user_b == request.actor)) do return
							previous = state.id
						}
					} else {
						for state, i in output.dm_states {
							if label == "subscribe_v1_mixed" && i == 1 {
								if !testing.expect(t, state.id == pr.make_dm_conversation_id("outsider", "a000064") && state.members == 0) do return
								continue
							}
							if !testing.expect(t, state.id == (i == 0 ? expected : ids[i]) && state.members == (label == "leave" ? 1 : 3)) do return
						}
					}
					if label == "start_new" || label == "start_existing" {
						if !testing.expect_value(t, output.dm_states[0].previous_members, label == "start_new" ? u8(0) : u8(3)) do return
					}
				}
				if label == "leave" {
					// Restore the viewer's membership outside the measured interval.
					reset: [64]byte
					reset_length := pr.serializeStartDMRequest("a000000", 17, reset[:])
					reopen := db.Request {
						opcode    = .C_StartDM,
						workspace = "bench",
						actor     = "viewer",
						body      = reset[2:reset_length],
					}
					restored := db.Command_Output {
						limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE,
					}
					defer db.destroy_command_output(&restored)
					assert(db.begin(&store) == sql.OK)
					assert(nrc.sqlite_execute_task_command(&store, &reopen, &restored) == sql.OK)
					assert(db.commit(&store) == sql.OK)
					if !testing.expect(t, len(restored.dm_states) == 1 && restored.dm_states[0].previous_members == 1 && restored.dm_states[0].members == 3) do return
				}
				rounds += 1
			}
			fmt.printf("SQLITE_DM,%s,%d,%d,%d\n", label, n, rounds, elapsed)
		}
	}
}
