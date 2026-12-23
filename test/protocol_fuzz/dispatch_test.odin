package protocol_fuzz

import pr "../../protocol"
import "core:fmt"
import "core:os"
import "core:reflect"
import "core:strings"
import "core:testing"

@(test)
test_js_request_wire_contracts :: proc(t: ^testing.T) {
	dir := os.get_env_alloc("NRC_WIRE_DIR", context.allocator)
	defer delete(dir)
	if dir == "" do return
	for op in ([?]pr.Opcode{.C_ListTaskAssignees, .C_ListHistory, .C_QueryMonitorStatus, .C_ListOpenIncidents, .C_ListIncidents}) {
		path := fmt.aprintf("%s/request-%d.bin", dir, u16(op)); defer delete(path)
		frame, err := os.read_entire_file(path, context.allocator); defer delete(frame)
		if !testing.expect(t, err == nil && len(frame) >= 2) do continue
		testing.expect_value(t, pr.get_opcode(frame), op)
		#partial switch op {
		case .C_ListTaskAssignees:
			r, e := pr.parseListTaskProjectsRequest(frame[2:]); testing.expect_value(t, e, nil)
			testing.expect_value(t, r, pr.ListTaskProjectsRequest{conv_id = 0, correlation_id = 0x87654321})
		case .C_ListHistory:
			r, e := pr.parseListHistoryRequest(frame[2:]); testing.expect_value(t, e, nil)
			testing.expect_value(
				t,
				r,
				pr.ListHistoryRequest{conv_id = 0, kind = 2, entity = 9007199254740995, before = 774, limit = 37, correlation_id = 0xfedc0102},
			)
		case .C_QueryMonitorStatus:
			r, e := pr.parseQueryMonitorStatusRequest(frame[2:]); testing.expect_value(t, e, nil)
			testing.expect_value(t, r, pr.QueryMonitorStatusRequest{correlation_id = 7, limit = 16, state_filter = 2, search = "disk"})
		case .C_ListOpenIncidents:
			r, e := pr.parseListOpenIncidentsRequest(frame[2:]); testing.expect_value(t, e, nil)
			testing.expect_value(t, r, pr.ListOpenIncidentsRequest{cursor_id = 9007199254740999, limit = 13, correlation_id = 0xdead1234})
		case .C_ListIncidents:
			r, e := pr.parseListIncidentsRequest(frame[2:]); testing.expect_value(t, e, nil)
			testing.expect_value(
				t,
				r,
				pr.ListIncidentsRequest {
					cursor_id = 18446744073709551614,
					cursor_opened_at = 9123,
					cursor_priority = 1,
					limit = 7,
					correlation_id = 0xbabe3456,
				},
			)
		}
	}
}

@(test)
test_customer_project_fuzz_entry_point :: proc(t: ^testing.T) {
	seed := #load("corpus/customer_project_task_update.bin", []byte)
	testing.expect_value(t, pr.get_opcode(seed), .C_CustomerProject)
	LLVMFuzzerTestOneInput(raw_data(seed), uint(len(seed)))
	testing.expect_value(t, last_error, .None)
}

// Every client-to-server opcode has to be dispatched. Adding one to Opcode
// without extending the target fails here instead of silently shrinking what
// the campaign can reach.
@(test)
test_every_client_opcode_is_dispatched :: proc(t: ^testing.T) {
	checked := 0
	for field in reflect.enum_fields_zipped(pr.Opcode) {
		if !strings.has_prefix(field.name, "C_") do continue
		op := u16(field.value)
		// A bare opcode is enough: every dispatched parser rejects the empty body
		// with a length error, while an undispatched one falls through to
		// InvalidOpcode.
		probe := [2]byte{u8(op >> 8), u8(op & 0xff)}
		if err := exercise(probe[:]); err == .InvalidOpcode {
			testing.expectf(t, false, "opcode %s is not dispatched by the fuzz target", field.name)
		}
		checked += 1
	}
	testing.expectf(t, checked > 0, "found no client opcodes to check")
}

// These server responses have a serializer in the protocol package but no Odin
// parser: only the Go CLI and the JS client decode them. This is a manual
// inventory; adding an Odin parser requires removing the opcode here and adding
// a dispatch case. The test below verifies the target's dispatch, not whether a
// parser exists in the protocol package.
RESPONSE_OPCODES_WITHOUT_ODIN_PARSER := [?]pr.Opcode {
	.S_IncidentPage,
	.S_OpenIncidentPage,
	.S_MonitorStatusPage,
	.S_MonitorState,
	.S_MonitorRunApplied,
	.S_MonitorInstanceControlled,
	.S_IncidentActionApplied,
	.S_MonitorDelivery,
	.S_TransactionResult,
	.S_TaskQueryPage,
	.S_TaskProjects,
	.S_TaskAssignees,
	.S_CalendarPage,
	.S_WorkspaceOverview,
	.S_HistoryPage,
	.S_TaskDependentsPage,
	.S_SliceOwners,
	.S_TicketAssignees,
	.S_CalendarPeople,
	.S_EdgeListPage,
	.S_CustomerSearchPage,
	.S_TicketPage,
	.S_GraphRankResult,
	.S_Chronicle,
	.S_Review,
	.S_PortalAccount,
	.S_CustomerProject,
	.S_OperationReplay,
}

@(test)
test_client_wire_inventory :: proc(t: ^testing.T) {
	dir := os.get_env_alloc("NRC_WIRE_DIR", context.allocator)
	defer delete(dir)
	if dir == "" do return
	for op in RESPONSE_OPCODES_WITHOUT_ODIN_PARSER {
		path := fmt.aprintf("%s/%d.bin", dir, u16(op))
		defer delete(path)
		testing.expectf(t, os.exists(path), "missing serialized client fixture for %v", op)
		go_path := fmt.aprintf("%s/%d.go.checked", dir, u16(op))
		defer delete(go_path)
		testing.expectf(t, os.exists(go_path), "missing Go receiver check for %v", op)
	}
	for op in ([?]pr.Opcode{.S_TaskQueryPage, .S_TaskProjects, .S_TaskAssignees, .S_WorkspaceOverview, .S_HistoryPage, .S_TicketPage, .S_TaskDependentsPage, .S_SliceOwners, .S_TicketAssignees, .S_CalendarPeople, .S_IncidentActionApplied, .S_MonitorStatusPage, .S_Chronicle, .S_OpenIncidentPage, .S_Review, .S_IncidentPage, .S_CustomerProject, .S_OperationReplay}) {
		path := fmt.aprintf("%s/%d.js.checked", dir, u16(op))
		defer delete(path)
		testing.expectf(t, os.exists(path), "missing JS receiver check for %v", op)
	}
}

// Dispatching an empty frame proves reachability only. Require a valid frame
// from the seed generator for every opcode the Odin fuzz target can parse.
@(test)
test_every_odin_parser_accepts_a_seed :: proc(t: ^testing.T) {
	seen: #sparse[pr.Opcode]bool
	seeds := build_seeds()
	defer delete(seeds)
	for seed in seeds {
		defer delete(seed.bytes)
		err := exercise_message(seed.bytes)
		testing.expectf(t, err == nil, "seed %s: %v", seed.name, err)
		if err == nil do seen[pr.get_opcode(seed.bytes)] = true
	}
	for op in RESPONSE_OPCODES_WITHOUT_ODIN_PARSER do seen[op] = true
	for op in pr.Opcode do testing.expectf(t, seen[op], "no accepted wire seed for %v", op)
}

@(test)
test_every_response_opcode_is_dispatched :: proc(t: ^testing.T) {
	checked := 0
	for field in reflect.enum_fields_zipped(pr.Opcode) {
		if !strings.has_prefix(field.name, "S_") do continue
		op := pr.Opcode(field.value)
		probe := [2]byte{u8(u16(op) >> 8), u8(u16(op) & 0xff)}
		err := exercise_response(probe[:])
		skipped := false
		for candidate in RESPONSE_OPCODES_WITHOUT_ODIN_PARSER {
			if candidate == op {
				skipped = true
				break
			}
		}
		if skipped {
			testing.expectf(t, err == .InvalidOpcode, "opcode %s is listed as unparsed but the target dispatches it; remove it from the skip list", field.name)
		} else {
			testing.expectf(t, err != .InvalidOpcode, "response opcode %s is not dispatched by the fuzz target", field.name)
		}
		checked += 1
	}
	testing.expectf(t, checked > 0, "found no response opcodes to check")
}
