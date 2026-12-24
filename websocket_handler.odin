//
// websocket_handler.odin - WebSocket Message Processing
//
// This file handles WebSocket frame processing and protocol operations including:
// - Receiving and parsing WebSocket frames from clients
// - Protocol message dispatching and opcode handling
// - WebSocket flow control and send rate limiting
// - WebSocket close frame generation and transmission
// - Buffer overflow protection and connection state management
//
package main

import "base:intrinsics"
import "core:container/queue"
import "core:log"
import "core:net"

import "byte_pool"
import nbio "nbio/poly"
import pr "protocol"
import ws "websocket"

// Maximum allowed frame size (128KB) - prevents memory exhaustion attacks
MAX_FRAME_SIZE :: 131072
// Maximum allowed protocol payload size (bytes), excluding WebSocket frame header
MAX_PROTOCOL_PAYLOAD_SIZE :: pr.MAX_PROTOCOL_PAYLOAD_SIZE

// Helper function to create binary WebSocket frame header
create_binary_header :: proc(payload_len: u64) -> ws.header {
	return ws.header {
		fin           = true,
		opcode        = .opBinary,
		payloadLength = payload_len,
		mask          = false, // Server doesn't mask
	}
}

// Helper function to create close WebSocket frame header
create_close_header :: proc(payload_len: u64) -> ws.header {
	return ws.header {
		fin           = true,
		opcode        = .opClose,
		payloadLength = payload_len,
		mask          = false, // Server doesn't mask
	}
}

// Calculate WebSocket header size based on payload length
// Returns the number of bytes needed for the WebSocket frame header
get_ws_header_size :: proc(payload_len: int) -> int {
	if payload_len > 65535 do return 10 // 2 bytes base + 8 bytes for u64 length
	if payload_len > 125 do return 4 // 2 bytes base + 2 bytes for u16 length
	return 2 // Just 2 bytes for small payloads
}

get_ws_received_header_size :: proc(h: ws.header) -> int {
	size := get_ws_header_size(int(h.payloadLength))
	if h.mask {
		size += 4
	}
	return size
}

// Allocates buffer and writes WebSocket header, ready for protocol serialization
// Returns (buffer, header_len) where protocol data should be written at buf[header_len:]
// Returns (nil, 0) on allocation failure
allocate_websocket_frame_buffer :: proc(protocol_size: int, error_context: string) -> ([]u8, int) {
	if protocol_size > MAX_PROTOCOL_PAYLOAD_SIZE {
		log.errorf(
			"[T%d] Protocol payload size %d exceeds maximum allowed %d for %s",
			td.thread_index,
			protocol_size,
			MAX_PROTOCOL_PAYLOAD_SIZE,
			error_context,
		)
		return nil, 0
	}

	header_len := get_ws_header_size(protocol_size)
	buf_size := header_len + protocol_size

	buf, err := byte_pool.alloc(td.spool, uint(buf_size))
	if err != .None {
		log.errorf("[T%d] Failed to allocate buffer for %s", td.thread_index, error_context)
		return nil, 0
	}

	// Write WebSocket header first
	ws_header := create_binary_header(u64(protocol_size))
	header_data, _ := ws.writeFrameHeader(ws_header)
	copy(buf[:header_len], header_data[:header_len])

	return buf, header_len
}

validate_websocket_frame_target :: proc(c: ^NRC_Connection, data: []byte) -> (target: int, complete_header: bool, success: bool) {
	h, header_size, header_err := ws.readFrameHeader(data)
	if header_err == .tooShort {
		return 0, false, true
	}
	if header_err != nil {
		log.errorf("[T%d] Malformed WebSocket frame header from %v: %v", td.thread_index, c.sock, header_err)
		connection_close(c, false)
		return 0, false, false
	}

	// Security check: enforce protocol payload size (decoded data only, no WS header)
	if h.payloadLength > u64(MAX_PROTOCOL_PAYLOAD_SIZE) {
		log.errorf(
			"[T%d] Protocol payload length %d exceeds maximum allowed %d - closing connection %v",
			td.thread_index,
			h.payloadLength,
			MAX_PROTOCOL_PAYLOAD_SIZE,
			c.sock,
		)
		connection_close(c, false)
		return 0, true, false
	}
	if h.payloadLength > cast(u64)max(int) - cast(u64)header_size {
		log.errorf("[T%d] WebSocket frame payload length %d overflows platform int on %v", td.thread_index, h.payloadLength, c.sock)
		connection_close(c, false)
		return 0, true, false
	}

	total_frame_size := header_size + int(h.payloadLength)

	// Security check: enforce WebSocket envelope size (header + payload)
	if total_frame_size > MAX_FRAME_SIZE {
		log.errorf("[T%d] Frame size %d exceeds maximum allowed %d - closing connection %v", td.thread_index, total_frame_size, MAX_FRAME_SIZE, c.sock)
		connection_close(c, false)
		return 0, true, false
	}
	return total_frame_size, true, true
}

start_receive_accumulator :: proc(c: ^NRC_Connection, data: []byte) -> bool {
	target, header_complete, success := validate_websocket_frame_target(c, data)
	if !success do return false
	assert(!header_complete || len(data) < target, "receive accumulator requires a parser-reported incomplete suffix")
	capacity := 14 // Largest masked WebSocket header.
	if header_complete do capacity = target
	buf_data, buf_err := byte_pool.alloc(td.spool, uint(capacity))
	if buf_err != nil {
		log.errorf("[T%d] Failed to allocate receive accumulator (%d bytes) for connection %v: %v", td.thread_index, capacity, c.sock, buf_err)
		connection_close(c, false)
		return false
	}
	copy(buf_data[:len(data)], data)
	c.receive_accumulator = Receive_Accumulator {
		buf    = buf_data,
		used   = len(data),
		target = target,
	}
	return true
}

reset_receive_accumulator :: proc(c: ^NRC_Connection) {
	if c.receive_accumulator.buf != nil {
		byte_pool.release(td.spool, c.receive_accumulator.buf)
	}
	c.receive_accumulator = {}
}

// on_recv_websocket_fixed is defined in callbacks.odin (Category 1 callback).
// See callbacks.odin for the implementation and buffer architecture documentation.

reset_fragment_accumulator :: proc(c: ^NRC_Connection) {
	if c.fragment_buf != nil {
		byte_pool.release(td.spool, c.fragment_buf)
	}
	c.fragment_buf = nil
	c.fragment_len = 0
}

start_fragment_accumulator :: proc(c: ^NRC_Connection, initial_payload: []byte) -> bool {
	if len(initial_payload) > MAX_PROTOCOL_PAYLOAD_SIZE {
		log.errorf("[T%d] Fragmented frame start exceeds protocol payload maximum %d on %v", td.thread_index, MAX_PROTOCOL_PAYLOAD_SIZE, c.sock)
		connection_close(c, false)
		return false
	}

	initial_capacity := max(len(initial_payload), 64)
	buf_data, buf_err := byte_pool.alloc(td.spool, uint(initial_capacity))
	if buf_err != nil {
		log.errorf("[T%d] Failed to allocate fragment buffer (%d bytes) for connection %v: %v", td.thread_index, initial_capacity, c.sock, buf_err)
		connection_close(c, false)
		return false
	}

	copy(buf_data[:len(initial_payload)], initial_payload)
	c.fragment_buf = buf_data
	c.fragment_len = len(initial_payload)

	return true
}

append_fragment_accumulator :: proc(c: ^NRC_Connection, payload: []byte) -> bool {
	if c.fragment_buf == nil {
		log.errorf("[T%d] append_fragment_accumulator called without active fragment on %v", td.thread_index, c.sock)
		connection_close(c, false)
		return false
	}

	new_len := c.fragment_len + len(payload)
	if new_len > MAX_PROTOCOL_PAYLOAD_SIZE {
		log.errorf("[T%d] Fragmented frame size %d exceeds protocol payload maximum %d on %v", td.thread_index, new_len, MAX_PROTOCOL_PAYLOAD_SIZE, c.sock)
		reset_fragment_accumulator(c)
		connection_close(c, false)
		return false
	}
	if new_len > len(c.fragment_buf) {
		new_capacity := len(c.fragment_buf)
		for new_capacity < new_len {
			new_capacity = min(MAX_PROTOCOL_PAYLOAD_SIZE, max(new_capacity * 2, new_len))
		}
		grown, grow_err := byte_pool.alloc(td.spool, uint(new_capacity))
		if grow_err != .None {
			log.errorf("[T%d] Failed to grow fragment buffer to %d bytes for connection %v: %v", td.thread_index, new_capacity, c.sock, grow_err)
			reset_fragment_accumulator(c)
			connection_close(c, false)
			return false
		}
		copy(grown[:c.fragment_len], c.fragment_buf[:c.fragment_len])
		byte_pool.release(td.spool, c.fragment_buf)
		c.fragment_buf = grown
	}

	copy(c.fragment_buf[c.fragment_len:new_len], payload)
	c.fragment_len = new_len
	return true
}

submit_monitor_request :: proc(c: ^NRC_Connection, opcode: pr.Opcode, body: []byte, correlation: u32, parse_err: pr.ProtocolParseError, error_msg: string) {
	if parse_err != nil {
		send_error_response(c, opcode, error_msg, correlation)
		return
	}
	worker_db_submit_command(c, opcode, body, correlation)
}

process_protocol_payload :: proc(c: ^NRC_Connection, payload: []byte, dm_authorized := false) {
	frame_data := payload
	if len(frame_data) < 2 {
		log.errorf("[T%d] Protocol payload too short (%d bytes) from %v", td.thread_index, len(frame_data), c.sock)
		send_error_response(c, pr.Opcode(0xFFFF), "Protocol payload too short")
		return
	}

	if len(frame_data) > MAX_PROTOCOL_PAYLOAD_SIZE {
		log.errorf("[T%d] Protocol payload size %d exceeds maximum allowed %d from %v", td.thread_index, len(frame_data), MAX_PROTOCOL_PAYLOAD_SIZE, c.sock)
		connection_close(c, false)
		return
	}
	opcode := pr.get_opcode(frame_data)
	operation_id: [16]byte
	if_updated_at: i64
	if opcode == .C_Operation {
		err: pr.ProtocolParseError
		operation_id, frame_data, if_updated_at, err = pr.parseOperation(frame_data[2:])
		if err != nil {
			send_error_response(c, opcode, "Invalid operation envelope")
			return
		}
		opcode = pr.get_opcode(frame_data)
	}
	if !chronicle_service_opcode_allowed(c.chronicle_access, opcode) {
		send_error_response(c, opcode, "Chronicle service connection is restricted")
		return
	}
	if presence_ordered_opcode(opcode) {
		if presence_gate_closed() || presence_fresh_input_must_yield(c) {
			presence_park_payload(c, frame_data)
			return
		}
		if !dm_authorized {
			previous := td.database.next_request
			if worker_db_defer_dm_access(c, opcode, frame_data[2:]) {
				if td.database.next_request != previous && presence_queue_input(c) {
					c.presence_input.request_id = td.database.next_request
				}
				return
			}
		}
	} else if !dm_authorized && worker_db_defer_dm_access(c, opcode, frame_data[2:]) do return
	if opcode != .C_ListHistory && is_workspace_data_opcode(opcode) && !workspace_data_scope_valid(frame_data[2:]) {
		send_error_response(c, opcode, "Workspace data requires scope 0; update your client")
		return
	}
	#partial switch opcode {
	case .C_CustomerProject:
		_, correlation, err := pr.parseChronicleEnvelope(frame_data[2:])
		if err != nil {
			send_error_response(c, opcode, "Invalid customer project envelope", correlation)
		} else if c.user_type != .User && c.user_type != .Admin && !c.portal_account_bot {
			send_error_response(c, opcode, "Customer project access denied", correlation)
		} else {
			worker_db_submit_command(c, opcode, frame_data[2:], correlation)
		}
	case .C_PortalAccount:
		_, correlation, err := pr.parseChronicleEnvelope(frame_data[2:])
		if err != nil {
			send_error_response(c, opcode, "Invalid portal account envelope", correlation)
		} else {
			worker_db_submit_command(c, opcode, frame_data[2:], correlation)
		}
	case .C_Review:
		if len(frame_data) < 8 {
			send_error_response(c, opcode, "Invalid review envelope")
		} else {
			_, correlation, _ := pr.parseChronicleEnvelope(frame_data[2:])
			worker_db_submit_command(c, opcode, frame_data[2:], correlation)
		}
	case .C_Chronicle:
		process_chronicle(c, frame_data[2:])
	case .C_ListTaskDependents:
		req, err := pr.parseListTaskDependentsRequest(frame_data[2:])
		if err != nil {
			send_error_response(c, opcode, "Failed to parse request")
		} else {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		}
	case .C_ListHistory:
		process_list_history(c, frame_data[2:])
	case .C_SendMessage:
		req, parse_err := pr.parseSendMessageRequest(frame_data[2:])
		if parse_err == nil {
			process_send_message(c, req)
		} else {
			log.errorf("[T%d] Failed to parse SendMessageRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_SendMessage, "Failed to parse request")
		}
	case .C_SendMessageV2:
		req, parse_err := pr.parseSendMessageV2Request(frame_data[2:])
		if parse_err == nil {
			process_send_message_v2(c, req)
		} else {
			log.errorf("[T%d] Failed to parse SendMessageV2Request: %v", td.thread_index, parse_err)
			send_error_response(c, .C_SendMessageV2, "Failed to parse request")
		}
	case .C_SubscribeConvs:
		req, parse_err := pr.parseSubscribeConvsRequest(frame_data[2:])
		if parse_err == nil {
			presence_start_cursor(c, opcode, req.conv_ids, 0)
		} else {
			log.errorf("[T%d] Failed to parse SubscribeConvsRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_SubscribeConvs, "Failed to parse request")
		}
	case .C_SubscribeConvsV2:
		req, parse_err := pr.parseSubscribeConvsV2Request(frame_data[2:])
		if parse_err == nil {
			process_subscribe_conversations_v2(c, req)
		} else {
			send_error_response(c, .C_SubscribeConvsV2, "Failed to parse request")
		}
	case .C_ListMessagesBefore, .C_ReplayMessagesAfter:
		req, parse_err := pr.parseMessageRangeRequest(frame_data[2:])
		if parse_err == nil {
			process_message_history(c, req, opcode == .C_ReplayMessagesAfter)
		} else {
			send_error_response(c, opcode, "Failed to parse request")
		}
	case .C_UnsubscribeConvs:
		req, parse_err := pr.parseUnsubscribeConvsRequest(frame_data[2:])
		if parse_err == nil {
			presence_start_cursor(c, opcode, req.conv_ids, req.correlation_id)
		} else {
			log.errorf("[T%d] Failed to parse UnsubscribeConvsRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_UnsubscribeConvs, "Failed to parse request")
		}
	case .C_Stats:
		req, parse_err := pr.parseStatsRequest(frame_data[2:])
		if parse_err == nil {
			process_stats(c, req)
		} else {
			log.errorf("[T%d] Failed to parse StatsRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_Stats, "Failed to parse request")
		}
	case .C_Ping:
		req, parse_err := pr.parsePingRequest(frame_data[2:])
		if parse_err == nil {
			process_ping(c, req)
		} else {
			log.errorf("[T%d] Failed to parse PingRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_Ping, "Failed to parse request")
		}
	case .C_CreateTask:
		attachments: [pr.MAX_ATTACHMENTS_PER_TASK]pr.Attachment
		req, parse_err := pr.parseCreateTaskRequest(frame_data[2:], attachments[:])
		if parse_err == nil {
			process_create_task(c, req)
		} else {
			log.errorf("[T%d] Failed to parse CreateTaskRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_CreateTask, "Failed to parse request")
		}
	case .C_UpdateTask:
		attachments: [pr.MAX_ATTACHMENTS_PER_TASK]pr.Attachment
		req, parse_err := pr.parseUpdateTaskRequest(frame_data[2:], attachments[:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id, operation_id, if_updated_at)
		} else {
			log.errorf("[T%d] Failed to parse UpdateTaskRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_UpdateTask, "Failed to parse request")
		}
	case .C_DeleteTask:
		req, parse_err := pr.parseDeleteTaskRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id, operation_id, if_updated_at)
		} else {
			log.errorf("[T%d] Failed to parse DeleteTaskRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_DeleteTask, "Failed to parse request")
		}
	case .C_MoveTask:
		req, parse_err := pr.parseMoveTaskRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id, operation_id, if_updated_at)
		} else {
			log.errorf("[T%d] Failed to parse MoveTaskRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_MoveTask, "Failed to parse request")
		}
	case .C_GetTasks:
		req, parse_err := pr.parseGetTasksRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		} else {
			log.errorf("[T%d] Failed to parse GetTasksRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_GetTasks, "Failed to parse request")
		}
	case .C_GetTasksByIDs, .C_GetAssetsByIDs:
		ids: [pr.MAX_ID_BATCH_SIZE]u64
		req, parse_err := pr.parseGetRecordsByIDsRequest(frame_data[2:], ids[:])
		if parse_err != nil {
			send_error_response(c, opcode, "Invalid ID batch", req.correlation_id)
		} else {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		}
	case .C_ListTasksPaged:
		req, parse_err := pr.parseListTasksPagedRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		} else {
			log.errorf("[T%d] Failed to parse ListTasksPagedRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_ListTasksPaged, "Failed to parse request")
		}
	case .C_GetTask:
		req, parse_err := pr.parseGetTaskRequest(frame_data[2:])
		if parse_err == nil {
			process_get_task(c, req)
		} else {
			log.errorf("[T%d] Failed to parse GetTaskRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_GetTask, "Failed to parse request")
		}
	case .C_ApplyTransaction:
		operations: [pr.MAX_TRANSACTION_OPERATIONS]pr.TransactionOperation
		req, parse_err := pr.parseApplyTransactionRequest(frame_data[2:], operations[:])
		if parse_err == nil {
			for operation in req.operations {
				if !workspace_data_scope_valid(operation.body) {
					send_error_response(c, .C_ApplyTransaction, "Workspace data requires scope 0; update your client", req.correlation_id)
					return
				}
			}
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id, operation_id)
		} else {
			log.errorf("[T%d] Failed to parse ApplyTransactionRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_ApplyTransaction, "Failed to parse request")
		}
	case .C_QueryTasks:
		req, parse_err := pr.parseTaskQueryRequest(frame_data[2:])
		if parse_err != nil {
			send_error_response(c, opcode, "Failed to parse request")
		} else {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		}
	case .C_ListTaskProjects, .C_ListTaskAssignees:
		// Assignee metadata uses the same scope/correlation request as projects.
		req, parse_err := pr.parseListTaskProjectsRequest(frame_data[2:])
		if parse_err != nil {
			send_error_response(c, opcode, "Failed to parse request")
		} else {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		}
	case .C_ListSliceOwners, .C_ListTicketAssignees, .C_ListCalendarPeople:
		req, parse_err := pr.parseListTaskProjectsRequest(frame_data[2:])
		if parse_err != nil {
			send_error_response(c, opcode, "Failed to parse request")
		} else {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		}
	case .C_QueryCalendar:
		req, parse_err := pr.parseCalendarRequest(frame_data[2:])
		if parse_err != nil {
			send_error_response(c, opcode, "Failed to parse request")
		} else {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		}
	case .C_ListTaskSlices:
		req, parse_err := pr.parseListTaskSlicesRequest(frame_data[2:])
		if parse_err != nil {
			send_error_response(c, opcode, "Failed to parse request")
		} else {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		}
	case .C_GetWorkspaceOverview:
		// Same fixed scope/correlation body as the metadata queries.
		req, parse_err := pr.parseListTaskProjectsRequest(frame_data[2:])
		if parse_err != nil {
			send_error_response(c, opcode, "Failed to parse request")
		} else {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		}
	case .C_ListIncidents:
		req, parse_err := pr.parseListIncidentsRequest(frame_data[2:])
		submit_monitor_request(c, opcode, frame_data[2:], req.correlation_id, parse_err, "Invalid incident page request")
	case .C_ListOpenIncidents:
		req, parse_err := pr.parseListOpenIncidentsRequest(frame_data[2:])
		submit_monitor_request(c, opcode, frame_data[2:], req.correlation_id, parse_err, "Invalid open incident request")
	case .C_QueryMonitorStatus:
		req, parse_err := pr.parseQueryMonitorStatusRequest(frame_data[2:])
		submit_monitor_request(c, opcode, frame_data[2:], req.correlation_id, parse_err, "Invalid monitor status request")
	case .C_MonitorHistory:
		req, parse_err := pr.parseMonitorHistoryRequest(frame_data[2:])
		submit_monitor_request(c, opcode, frame_data[2:], req.correlation_id, parse_err, "Invalid monitor history request")
	case .C_GetMonitorState:
		req, parse_err := pr.parseGetMonitorStateRequest(frame_data[2:])
		submit_monitor_request(c, opcode, frame_data[2:], req.correlation_id, parse_err, "Invalid monitor state request")
	case .C_ApplyMonitorRun:
		rows: [pr.MAX_MONITOR_INSTANCES]pr.Monitor_Observation
		req, parse_err := pr.parseApplyMonitorRunRequest(frame_data[2:], rows[:])
		submit_monitor_request(c, opcode, frame_data[2:], req.correlation_id, parse_err, "Invalid monitor run")
	case .C_ControlMonitorInstance:
		req, parse_err := pr.parseControlMonitorInstanceRequest(frame_data[2:])
		submit_monitor_request(c, opcode, frame_data[2:], req.correlation_id, parse_err, "Invalid monitor instance action")
	case .C_ActOnIncident:
		req, parse_err := pr.parseActOnIncidentRequest(frame_data[2:])
		submit_monitor_request(c, opcode, frame_data[2:], req.correlation_id, parse_err, "Invalid incident action")
	case .C_MonitorDelivery:
		req, parse_err := pr.parseMonitorDeliveryRequest(frame_data[2:])
		submit_monitor_request(c, opcode, frame_data[2:], req.correlation_id, parse_err, "Invalid monitor delivery action")
	case .C_CreateAsset:
		attachments: [pr.MAX_ATTACHMENTS_PER_TASK]pr.Attachment
		req, parse_err := pr.parseCreateAssetRequestWithAttachments(frame_data[2:], attachments[:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id, operation_id)
		} else {
			log.errorf("[T%d] Failed to parse CreateAssetRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_CreateAsset, "Failed to parse request")
		}
	case .C_UpdateAsset:
		attachments: [pr.MAX_ATTACHMENTS_PER_TASK]pr.Attachment
		req, parse_err := pr.parseUpdateAssetRequestWithAttachments(frame_data[2:], attachments[:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id, operation_id, if_updated_at)
		} else {
			log.errorf("[T%d] Failed to parse UpdateAssetRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_UpdateAsset, "Failed to parse request")
		}
	case .C_DeleteAsset:
		req, parse_err := pr.parseDeleteAssetRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id, operation_id, if_updated_at)
		} else {
			log.errorf("[T%d] Failed to parse DeleteAssetRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_DeleteAsset, "Failed to parse request")
		}
	case .C_GetAsset:
		req, parse_err := pr.parseGetAssetRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		} else {
			log.errorf("[T%d] Failed to parse GetAssetRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_GetAsset, "Failed to parse request")
		}
	case .C_ListAssets:
		req, parse_err := pr.parseListAssetsRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		} else {
			log.errorf("[T%d] Failed to parse ListAssetsRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_ListAssets, "Failed to parse request")
		}
	case .C_ListAssetsPaged:
		req, parse_err := pr.parseListAssetsPagedRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		} else {
			log.errorf("[T%d] Failed to parse ListAssetsPagedRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_ListAssetsPaged, "Failed to parse request")
		}
	case .C_ListAssetsPagedByProject:
		req, parse_err := pr.parseListAssetsPagedByProjectRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		} else {
			log.errorf("[T%d] Failed to parse ListAssetsPagedByProjectRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_ListAssetsPagedByProject, "Failed to parse request")
		}
	case .C_ListNoteProjects:
		req, parse_err := pr.parseListNoteProjectsRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		} else {
			log.errorf("[T%d] Failed to parse ListNoteProjectsRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_ListNoteProjects, "Failed to parse request")
		}
	case .C_ListAssetsPagedByTag:
		req, parse_err := pr.parseListAssetsPagedByTagRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		} else {
			log.errorf("[T%d] Failed to parse ListAssetsPagedByTagRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_ListAssetsPagedByTag, "Failed to parse request")
		}
	case .C_ListNoteTags:
		req, parse_err := pr.parseListNoteTagsRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		} else {
			log.errorf("[T%d] Failed to parse ListNoteTagsRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_ListNoteTags, "Failed to parse request")
		}
	// Edge/Knowledge Graph operations
	case .C_CreateEdge:
		req, parse_err := pr.parseCreateEdgeRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id, operation_id)
		} else {
			log.errorf("[T%d] Failed to parse CreateEdgeRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_CreateEdge, "Failed to parse request")
		}
	case .C_DeleteEdge:
		req, parse_err := pr.parseDeleteEdgeRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id, operation_id)
		} else {
			log.errorf("[T%d] Failed to parse DeleteEdgeRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_DeleteEdge, "Failed to parse request")
		}
	case .C_ListEdges:
		req, parse_err := pr.parseListEdgesRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		} else {
			log.errorf("[T%d] Failed to parse ListEdgesRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_ListEdges, "Failed to parse request")
		}
	case .C_ListAllEdges:
		req, parse_err := pr.parseListAllEdgesRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		} else {
			log.errorf("[T%d] Failed to parse ListAllEdgesRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_ListAllEdges, "Failed to parse request")
		}
	case .C_ListAllEdgesPaged:
		req, parse_err := pr.parseListAllEdgesPagedRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		} else {
			send_error_response(c, .C_ListAllEdgesPaged, "Failed to parse request")
		}
	case .C_ListEdgesPaged:
		req, parse_err := pr.parseListEdgesPagedRequest(frame_data[2:])
		if parse_err != nil {
			send_error_response(c, .C_ListEdgesPaged, "Failed to parse request")
		} else {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		}
	case .C_SearchCustomers:
		req, parse_err := pr.parseSearchCustomersRequest(frame_data[2:])
		if parse_err != nil {
			send_error_response(c, opcode, "Failed to parse request")
		} else {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		}
	case .C_QueryTickets:
		req, parse_err := pr.parseTicketQueryRequest(frame_data[2:])
		if parse_err != nil {
			send_error_response(c, .C_QueryTickets, "Failed to parse request")
		} else {
			worker_db_submit_tickets(c, frame_data[2:], req)
		}
	// Graph Query operations
	case .C_GraphQuery:
		req, parse_err := pr.parseGraphQueryRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		} else {
			log.errorf("[T%d] Failed to parse GraphQueryRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_GraphQuery, "Failed to parse request")
		}
	case .C_GraphShortestPath:
		req, parse_err := pr.parseGraphShortestPathRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		} else {
			log.errorf("[T%d] Failed to parse GraphShortestPathRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_GraphShortestPath, "Failed to parse request")
		}
	case .C_GraphDegree:
		req, parse_err := pr.parseGraphDegreeRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		} else {
			log.errorf("[T%d] Failed to parse GraphDegreeRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_GraphDegree, "Failed to parse request")
		}
	case .C_GraphCommonNeighbors:
		req, parse_err := pr.parseGraphCommonNeighborsRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		} else {
			log.errorf("[T%d] Failed to parse GraphCommonNeighborsRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_GraphCommonNeighbors, "Failed to parse request")
		}
	case .C_GraphRank:
		req, parse_err := pr.parseGraphRankRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_command(c, opcode, frame_data[2:], req.correlation_id)
		} else {
			log.errorf("[T%d] Failed to parse GraphRankRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_GraphRank, "Failed to parse request")
		}
	case .C_StartDM:
		req, parse_err := pr.parseStartDMRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_dm(c, opcode, frame_data[2:], req.correlation_id, req.username)
		} else {
			log.errorf("[T%d] Failed to parse StartDMRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_StartDM, "Failed to parse request")
		}
	case .C_ListDMs:
		req, parse_err := pr.parseListDMsRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_dm(c, opcode, frame_data[2:], req.correlation_id)
		} else {
			log.errorf("[T%d] Failed to parse ListDMsRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_ListDMs, "Failed to parse request")
		}
	case .C_LeaveDM:
		req, parse_err := pr.parseLeaveDMRequest(frame_data[2:])
		if parse_err == nil {
			worker_db_submit_dm(c, opcode, frame_data[2:], req.correlation_id)
		} else {
			log.errorf("[T%d] Failed to parse LeaveDMRequest: %v", td.thread_index, parse_err)
			send_error_response(c, .C_LeaveDM, "Failed to parse request")
		}
	case:
		if opcode == pr.Opcode(0xFFFF) {
			log.errorf("[T%d] Invalid/corrupted protocol opcode from %v (data: %x)", td.thread_index, c.sock, frame_data[:min(len(frame_data), 8)])
			send_error_response(c, pr.Opcode(0xFFFF), "Invalid protocol opcode")
		} else {
			log.warnf("[T%d] Unhandled protocol opcode %v (%d) from %v", td.thread_index, opcode, u16(opcode), c.sock)
			send_error_response(c, opcode, "Unhandled protocol opcode")
		}
	}
}

send_websocket_pong_control_frame :: proc(c: ^NRC_Connection, payload: []byte) -> bool {
	header := ws.header {
		fin           = true,
		opcode        = .opPong,
		mask          = false,
		payloadLength = u64(len(payload)),
	}
	header_data, header_len := ws.writeFrameHeader(header)
	frame, err := byte_pool.alloc(td.spool, uint(header_len + len(payload)))
	if err != .None {
		log.errorf("[T%d] Failed to allocate WebSocket pong control frame for %v", td.thread_index, c.sock)
		connection_close(c, false)
		return false
	}
	copy(frame[:header_len], header_data[:header_len])
	copy(frame[header_len:], payload)
	if !send_pooled_buffer_priority(c, frame) {
		if c.state < .Will_Close {
			connection_close(c, false)
		}
		return false
	}
	return true
}

// A non-nil yielded opts into worker admission. Direct parser-only callers keep
// the original API. Yield is distinct from an incomplete frame and happens
// before frame_iterator can unmask the next payload in place.
process_websocket_frames :: proc(c: ^NRC_Connection, buf: []byte, yielded: ^bool = nil) -> (processed: int, closed: bool) {
	if yielded != nil do yielded^ = false
	data := buf
	for {
		if len(data) > 0 && yielded != nil && input_budget_exhausted() {
			yielded^ = true
			td.input_budget_yields += 1
			return len(buf) - len(data), false
		}
		h, frame_data, frame_status := ws.frame_iterator(&data)
		if frame_status == .Incomplete do break
		if frame_status == .Protocol_Error {
			log.errorf("[T%d] Received malformed WebSocket frame from %v", td.thread_index, c.sock)
			connection_close(c, false)
			return len(buf), true
		}

		if !h.mask {
			log.errorf("[T%d] Received unmasked client WebSocket frame from %v", td.thread_index, c.sock)
			connection_close(c, false)
			return len(buf), true
		}
		if h.rsv1 || h.rsv2 || h.rsv3 {
			log.errorf("[T%d] Received WebSocket frame with reserved bits set from %v", td.thread_index, c.sock)
			connection_close(c, false)
			return len(buf), true
		}
		#partial switch h.opcode {
		case ._reserved_3, ._reserved_4, ._reserved_5, ._reserved_6, ._reserved_7, ._reserved_11, ._reserved_12, ._reserved_13, ._reserved_14, ._reserved_15:
			log.errorf("[T%d] Received WebSocket frame with reserved opcode %v from %v", td.thread_index, h.opcode, c.sock)
			connection_close(c, false)
			return len(buf), true
		}

		#partial switch h.opcode {
		case .opClose, .opPing, .opPong:
			if !h.fin || h.payloadLength > 125 || (h.opcode == .opClose && h.payloadLength == 1) {
				log.errorf("[T%d] Received invalid WebSocket control frame from %v", td.thread_index, c.sock)
				connection_close(c, false)
				return len(buf), true
			}
		}

		if h.payloadLength > u64(MAX_PROTOCOL_PAYLOAD_SIZE) || get_ws_received_header_size(h) + int(h.payloadLength) > MAX_FRAME_SIZE {
			log.errorf("[T%d] WebSocket frame size exceeds configured limits from %v", td.thread_index, c.sock)
			connection_close(c, false)
			return len(buf), true
		}

		if yielded != nil && td.input_budget_active do td.input_frames_remaining -= 1
		#partial switch h.opcode {
		case .opText:
			log.errorf("[T%d] Received unsupported WebSocket text frame from %v", td.thread_index, c.sock)
			connection_close(c, false)
			return len(buf), true
		case .opBinary:
			if c.fragment_buf != nil {
				log.errorf("[T%d] Received new data frame while fragmented message is in progress from %v", td.thread_index, c.sock)
				connection_close(c, false)
				return len(buf), true
			}
			if h.fin {
				process_protocol_payload(c, frame_data)
			} else {
				if !start_fragment_accumulator(c, frame_data) {
					return len(buf), true
				}
			}
		case .opContinuation:
			if c.fragment_buf == nil {
				log.errorf("[T%d] Received continuation frame without active fragmented message from %v", td.thread_index, c.sock)
				connection_close(c, false)
				return len(buf), true
			}
			if !append_fragment_accumulator(c, frame_data) do return len(buf), true
			if h.fin {
				assembled := c.fragment_buf[:c.fragment_len]
				process_protocol_payload(c, assembled)
				reset_fragment_accumulator(c)
			}
		case .opPing:
			if !send_websocket_pong_control_frame(c, frame_data) {
				return len(buf), true
			}
		case .opPong:
		// Native WebSocket pong frames are protocol-level keepalive responses; NRC's
		// application-level C_Ping/S_Pong messages are handled separately.
		case .opClose:
			when ODIN_DEBUG do debug_log("[T%d] Client %v sent close frame.", td.thread_index, c.sock)
			send_websocket_peer_close_reply(c, frame_data)
			return len(buf), true
		}
		if c.state >= .Will_Close do return len(buf), true
		if c.presence_input.queued {
			if yielded != nil do yielded^ = true
			return len(buf) - len(data), false
		}
	}
	return len(buf) - len(data), false
}

// Schedule next receive operation with buffer allocation
schedule_next_recv :: proc(c: ^NRC_Connection) {
	if c == nil || c.state >= .Will_Close || c.deferred_input != nil {
		return
	}
	when NRC_SIMULATION {
		if nrc_sim_has_client(c.sock) {
			return
		}
	}

	// Buffer selection is handled by kernel from provided buffer ring.
	// Pass a generational socket/handle context so stale recv completions cannot
	// target a new connection if the OS reuses the socket descriptor.
	if !connection_io_pin(c) do return
	ctx := connection_io_context_make(c)
	ctx.pinned = true
	c.recv_completion = nbio.recv_provided(&td.io, c.sock, ctx, on_recv_websocket_fixed)
}

// Submit one item to the connection-owned outbox. Every outbound frame,
// including an idle connection's first frame, crosses this ownership boundary.
outbox_enqueue :: proc(c: ^NRC_Connection, item: Send_Item, priority: bool = false) -> bool {
	frame_lease_validate_owner(item.lease, item.handle)
	queued := priority ? send_queue_push_priority(c, item) : send_queue_push(c, item)
	if !queued {
		lease := item.lease
		frame_lease_dispose(&lease)
		// Even a terminal close frame may fail to enqueue. The transport
		// disconnect still forces a resync; never count an unowned queue item.
		connection_close(c, false)
		return false
	}
	if !priority {
		if td.defer_normal_outbox_pumps > 0 {
			if !c.outbox_pump_deferred {
				deferred_outbox_enqueue(c)
			}
		}
		if c.outbox_pump_deferred do return true
	}
	if !c.is_sending {
		pump_outbox(c)
	}
	return true
}

// SQLite completions are already committed; retained responses still wait for
// their message WAL's existing durability boundary.
outbox_item_is_durable :: proc(item: ^Send_Item) -> bool {
	if item == nil || item.message_store == nil do return true
	store := item.message_store
	return !store.poisoned && store.wal.enabled && (item.message_generation < store.active_generation || item.message_record <= store.wal.durable_record_count)
}

wait_for_durable_outbox :: proc(c: ^NRC_Connection, waiters: ^[dynamic]Connection_Handle) {
	if c.outbox_waiting_durability do return
	if len(waiters^) >= MAX_CONNECTIONS_PER_THREAD {
		live := 0
		for handle in waiters^ {
			conn := connection_get_by_handle(handle)
			if conn == nil || conn.state >= .Will_Close || !conn.outbox_waiting_durability do continue
			waiters^[live] = handle
			live += 1
		}
		resize(waiters, live)
	}
	if len(waiters^) >= MAX_CONNECTIONS_PER_THREAD {
		send_websocket_close_frame_and_close(c, 1013, "Server too busy")
		return
	}
	if _, err := append(waiters, c.handle); err != nil {
		send_websocket_close_frame_and_close(c, 1013, "Server too busy")
		return
	}
	c.outbox_waiting_durability = true
}

resume_durable_outboxes :: proc(pending: ^[dynamic]Connection_Handle) {
	waiters := pending^
	pending^ = nil
	defer delete(waiters)
	for handle in waiters {
		c := connection_get_by_handle(handle)
		if c == nil do continue
		c.outbox_waiting_durability = false
		if c.state < .Will_Close && !c.is_sending do pump_outbox(c)
	}
}

defer_normal_outbox_pumps_begin :: #force_inline proc() {
	td.defer_normal_outbox_pumps += 1
}

defer_normal_outbox_pumps_end :: #force_inline proc() {
	assert(td.defer_normal_outbox_pumps > 0, "deferred outbox pump depth underflow")
	td.defer_normal_outbox_pumps -= 1
}

// Bound each publication turn so one large callback wave cannot turn into a
// multi-thousand-SQE send burst that starves receive processing near saturation.
// The ring queue keeps each batch removal O(batch size), independent of the
// remaining backlog.
Deferred_Outbox_Publish_Batch :: 16
Deferred_Outbox_Max_Handles :: MAX_CONNECTIONS_PER_THREAD

// The active ring contains each nonempty workspace once. Each tail points
// into the same bounded node pool: tail.next is the oldest handle in its FIFO.
Deferred_Outboxes :: struct {
	active: queue.Queue(string),
	tails:  map[string]int,
	nodes:  []struct {
		handle: Connection_Handle,
		next:   int,
	},
	free:   int,
	count:  int,
}

deferred_outboxes_init :: proc(q: ^Deferred_Outboxes, capacity: int) {
	nodes, node_err := make(type_of(q.nodes), capacity + 1) // index zero is the empty list
	if node_err != nil do panic("cannot reserve deferred outbox handles")
	q.nodes = nodes
	for i in 1 ..< capacity {q.nodes[i].next = i + 1}
	q.free = 1
	// Odin's map grows at 75% occupancy. Even if every connection belongs
	// to a different workspace, insertion must not rehash during a wave.
	tails, map_err := make(type_of(q.tails), (4 * capacity + 2) / 3)
	if map_err != nil do panic("cannot reserve deferred outbox workspace index")
	q.tails = tails
	if err := queue.init(&q.active, capacity); err != nil do panic("cannot reserve active outbox workspaces")
}

deferred_outboxes_destroy :: proc(q: ^Deferred_Outboxes) {
	assert(q.count == 0 && len(q.tails) == 0)
	queue.destroy(&q.active)
	delete(q.tails)
	delete(q.nodes)
	q^ = {}
}

deferred_outbox_activate :: proc(q: ^Deferred_Outboxes, workspace: string) {
	if ok, _ := queue.push_back(&q.active, workspace); !ok do panic("active outbox workspace overflow")
}

deferred_outbox_append :: proc(q: ^Deferred_Outboxes, workspace: string, handle: Connection_Handle) {
	i := q.free
	assert(i != 0)
	q.free = q.nodes[i].next
	q.nodes[i].handle = handle
	tail := q.tails[workspace]
	if tail == 0 {
		q.nodes[i].next = i
		deferred_outbox_activate(q, workspace)
	} else {
		q.nodes[i].next = q.nodes[tail].next
		q.nodes[tail].next = i
	}
	q.tails[workspace] = i
	q.count += 1
}

deferred_outbox_pop :: proc(q: ^Deferred_Outboxes) -> Connection_Handle {
	ws := queue.pop_front(&q.active)
	tail := q.tails[ws]
	head := q.nodes[tail].next
	if head == tail {
		delete_key(&q.tails, ws)
	} else {
		q.nodes[tail].next = q.nodes[head].next
		deferred_outbox_activate(q, ws)
	}
	q.nodes[head].next = q.free
	q.free = head
	q.count -= 1
	return q.nodes[head].handle
}

deferred_outbox_pump_count :: #force_inline proc() -> int {
	return td.deferred_outboxes.count
}

// Reclaim queue capacity from closed connection generations without allocating.
// This full-queue path is rare; pop/reappend preserves surviving FIFO order.
compact_deferred_outbox_pumps :: proc() {
	q := &td.deferred_outboxes
	groups := queue.len(q.active)
	for _ in 0 ..< groups {
		ws := queue.pop_front(&q.active)
		tail := q.tails[ws]
		i := q.nodes[tail].next
		kept := 0
		for {
			next := q.nodes[i].next
			c := connection_get_by_handle(q.nodes[i].handle)
			if c == nil || c.state >= .Will_Close {
				if c != nil do c.outbox_pump_deferred = false
				q.nodes[i].next = q.free
				q.free = i
				q.count -= 1
			} else {
				assert(c.outbox_pump_deferred)
				if kept == 0 {q.nodes[i].next = i} else {
					q.nodes[i].next = q.nodes[kept].next
					q.nodes[kept].next = i
				}
				kept = i
			}
			if i == tail do break
			i = next
		}
		if kept == 0 {delete_key(&q.tails, ws)} else {
			q.tails[ws] = kept
			deferred_outbox_activate(q, ws)
		}
	}
}

deferred_outbox_enqueue :: proc(c: ^NRC_Connection) {
	assert(!c.outbox_pump_deferred, "connection already has a deferred outbox entry")
	q := &td.deferred_outboxes
	if q.free == 0 {
		compact_deferred_outbox_pumps()
		if q.free == 0 {
			panic("deferred outbox queue exceeded per-worker connection limit")
		}
	}
	deferred_outbox_append(q, c.workspace_id, c.handle)
	c.outbox_pump_deferred = true
}

drain_deferred_outbox_pumps :: proc() -> bool {
	if deferred_outbox_pump_count() == 0 do return false
	assert(td.defer_normal_outbox_pumps == 0, "cannot drain deferred outboxes while collecting fanout")

	drain_count := min(deferred_outbox_pump_count(), Deferred_Outbox_Publish_Batch)
	handles: [Deferred_Outbox_Publish_Batch]Connection_Handle
	for i in 0 ..< drain_count {
		handles[i] = deferred_outbox_pop(&td.deferred_outboxes)
	}

	for handle in handles[:drain_count] {
		conn := connection_get_by_handle(handle)
		if conn == nil do continue
		conn.outbox_pump_deferred = false
		if conn.state < .Will_Close && !conn.is_sending {
			pump_outbox(conn)
		}
	}
	return true
}

discard_deferred_outbox_pumps :: proc() {
	assert(td.defer_normal_outbox_pumps == 0, "cannot discard deferred outboxes while collecting fanout")
	for deferred_outbox_pump_count() > 0 {
		handle := deferred_outbox_pop(&td.deferred_outboxes)
		if conn := connection_get_by_handle(handle); conn != nil {
			conn.outbox_pump_deferred = false
		}
	}
}

// Pump the next item or bounded writev prefix from the connection-owned outbox.
// Uses hybrid strategy: batch when queue depth >= threshold, otherwise single send
// Optimization: prefetches next item while processing current to hide cache latency
pump_outbox :: proc(c: ^NRC_Connection) {
	// Guard: if already sending, return immediately (defensive)
	if c.is_sending {
		return
	}

	priority_len := send_queue_priority_len(c)
	use_priority := priority_len > 0
	q_len := priority_len
	if !use_priority {
		q_len = send_queue_normal_len(c)
	}
	if q_len == 0 {
		c.is_sending = false
		c.send_started_at = {}
		send_watchdog_untrack(c)
		return
	}

	if item := send_queue_peek(c); !outbox_item_is_durable(item) {
		wait_for_durable_outbox(c, &item.message_store.durability_waiters)
		c.send_started_at = {}
		send_watchdog_untrack(c)
		return
	}
	send_watchdog_started(c, nrc_time_now_monotonic())

	// Check if we should batch
	if q_len >= Batch_Queue_Threshold {
		if send_batch(c, use_priority) {
			return // Batch sent successfully
		}
		// Batch failed to send - fall through to single send
	}

	// Single send path with prefetch optimization
	// Prefetch next item while we process this one (hides cache miss latency)
	next_ptr := send_queue_peek(c)
	if next_ptr != nil {
		intrinsics.prefetch_read_data(next_ptr, 3) // 3 = high temporal locality (keep in all caches)
	}

	item := send_queue_pop(c)

	// Send via runtime boundary - pass socket separately for safe lookup in callback
	// The worker watchdog prevents stalled peers from pinning send SQEs indefinitely.
	// See callbacks.odin for on_queued_send_complete safety documentation
	nrc_io_send_all(c, frame_lease_data(item.lease), item)
}

// Batch multiple send items into a single writev operation
// Returns true if batch was sent, false if not (caller should fall back to single send)
send_batch :: proc(c: ^NRC_Connection, priority: bool = false) -> bool {
	q_len := send_queue_normal_len(c)
	if priority {
		q_len = send_queue_priority_len(c)
	}
	if q_len < Batch_Queue_Threshold {
		return false
	}
	first := send_queue_peek_normal(c)
	if priority do first = send_queue_peek(c)
	if !outbox_item_is_durable(first) do return false

	// Determine batch size: min of queue length, Max_Batch_Size
	batch_count := min(q_len, Max_Batch_Size)

	// Allocate batch state (single allocation for header, items, and iovec)
	state := alloc_batch_state(batch_count)
	if state == nil {
		log.errorf("[T%d] Failed to allocate batch state for %d items", td.thread_index, batch_count)
		return false
	}

	// Pop items from queue and populate batch state
	// Also enforce Max_Batch_Bytes limit during iteration
	actual_count := 0
	for _ in 0 ..< batch_count {
		next := send_queue_peek_normal(c)
		if priority do next = send_queue_peek(c)
		if !outbox_item_is_durable(next) do break
		// Check bytes limit before adding next item
		if actual_count > 0 && state.total_bytes >= Max_Batch_Bytes {
			break
		}

		item: Send_Item
		if priority {
			item = send_queue_pop_priority(c)
		} else {
			item = send_queue_pop_normal(c)
		}

		state.items[actual_count] = Batch_Item {
			handle   = item.handle,
			lease    = item.lease,
			action   = item.action,
			observer = item.observer,
		}
		frame_lease_validate_owner(item.lease, item.handle)
		buf := frame_lease_data(item.lease)
		item.lease = {}

		state.iovec[actual_count] = nbio.iovec {
			iov_base = raw_data(buf),
			iov_len  = uint(len(buf)),
		}

		state.total_bytes += len(buf)
		actual_count += 1
	}
	state.count = actual_count

	// Adjust iovec slice to actual count
	state.iovec = state.iovec[:actual_count]
	state.items = state.items[:actual_count]

	// Send via runtime boundary with a direct batch completion callback. The
	// worker watchdog prevents stalled peers from pinning send SQEs indefinitely.
	nrc_io_writev_all(c, state)

	return true
}

// WebSocket send wrapper with queue-based serialization
// Returns true if send was initiated or queued, false if dropped/error
websocket_send_all_with_priority :: proc(
	c: ^NRC_Connection,
	lease: Frame_Lease,
	action := Send_Completion_Action.None,
	priority := false,
	observer := Send_Completion_Observer{},
	shard_independent := false,
) -> bool {
	owned_lease := lease
	// Check if connection is closing/closed
	if c.state >= .Will_Close {
		frame_lease_dispose(&owned_lease)
		return false
	}

	// Max_Queue_Size bounds frames waiting behind an active transport send. An
	// idle connection has no backlog, even though outbox_enqueue briefly places
	// its first frame in the queue before pump_outbox submits it. A deferred
	// connection likewise reserves its first queued frame as the next send; only
	// later frames count as backlog until the callback wave ends.
	queue_len := send_queue_len(c)
	queue_full :=
		(c.is_sending && queue_len >= Max_Queue_Size) ||
		(!c.is_sending && (c.outbox_pump_deferred || c.outbox_waiting_durability) && queue_len > Max_Queue_Size)
	if queue_full {
		log.warnf("[T%d] Connection %v send queue full (%d), closing with 'server busy'", td.thread_index, c.sock, Max_Queue_Size)
		frame_lease_dispose(&owned_lease)
		send_websocket_close_frame_and_close(c, 1013, "Server too busy")
		return false
	}
	// Only server-side durability waits feed back into admission. A slow
	// transport must hit its own cap/watchdog, not reduce other clients' budget.
	// Finish this handler atomically; never recurse into nbio or bypass fsync.
	if td.input_budget_active && queue_len + 1 >= max(1, Max_Queue_Size / 2) && !c.is_sending && !outbox_item_is_durable(send_queue_peek(c)) {
		td.input_pressure_handle = c.handle
		if td.input_frames_remaining > 0 {
			td.input_frames_remaining = 0
			td.input_pressure_yields += 1
		}
	}

	item := Send_Item {
		lease    = owned_lease,
		handle   = c.handle,
		action   = action,
		observer = observer,
	}
	if store := message_store_for_workspace(&td.message_stores, transmute([]byte)c.workspace_id); !shard_independent && store != nil {
		record := store.wal.record_count + store.wal.buffered_record_count
		if store.poisoned || !store.wal.enabled || record > store.wal.durable_record_count {
			item.message_store = store
			item.message_generation = store.active_generation
			item.message_record = record
		}
	}
	return outbox_enqueue(c, item, priority)
}

// Send helper for pooled buffers (ctx=nil) that must be released if enqueue/send fails.
send_pooled_buffer :: proc(c: ^NRC_Connection, buf: []byte) -> bool {
	return nrc_send_frame(c, Frame_Lease(Pooled_Frame_Lease{data = buf, pool = td.spool}))
}

send_pooled_buffer_priority :: proc(c: ^NRC_Connection, buf: []byte) -> bool {
	return nrc_send_frame(c, Frame_Lease(Pooled_Frame_Lease{data = buf, pool = td.spool}), priority = true)
}

Graceful_Close_Context :: struct {
	sock:   net.TCP_Socket,
	handle: Connection_Handle,
}

graceful_close_context_new :: proc(conn: ^NRC_Connection) -> ^Graceful_Close_Context {
	ctx, err := new(Graceful_Close_Context)
	if err != nil do return nil
	ctx.sock = conn.sock
	ctx.handle = conn.handle
	return ctx
}

graceful_close_context_connection :: proc(ctx: ^Graceful_Close_Context) -> ^NRC_Connection {
	if ctx == nil {
		return nil
	}
	conn := connection_get_by_handle(ctx.handle)
	if conn == nil || conn.sock != ctx.sock {
		return nil
	}
	return conn
}

graceful_close_context_discard :: proc(user: rawptr) {
	ctx := (^Graceful_Close_Context)(user)
	if ctx == nil do return
	free(ctx)
}

on_graceful_close_delay_elapsed :: proc(ctx: ^Graceful_Close_Context) {
	defer free(ctx)
	if conn := graceful_close_context_connection(ctx); conn != nil {
		connection_close(conn, false)
	}
}

on_graceful_close_shutdown_complete :: proc(user: rawptr, shutdown_err: net.Shutdown_Error) {
	ctx := (^Graceful_Close_Context)(user)
	conn := graceful_close_context_connection(ctx)
	if conn == nil {
		free(ctx)
		return
	}

	if shutdown_err != .None {
		when ODIN_DEBUG do debug_log("[T%d] Error during graceful shutdown(Send) for %v: %v", td.thread_index, ctx.sock, shutdown_err)
		connection_close(conn, false)
		connection_io_unpin(Connection_IO_Context{sock = ctx.sock, handle = ctx.handle, pinned = true})
		free(ctx)
		return
	}

	nrc_schedule_timer(Conn_Close_Delay, ctx, on_graceful_close_delay_elapsed)
	connection_io_unpin(Connection_IO_Context{sock = ctx.sock, handle = ctx.handle, pinned = true})
}

send_websocket_close_payload_internal :: proc(conn: ^NRC_Connection, payload: []byte, action: Send_Completion_Action) {
	if conn.state >= .Closing || conn.close_frame_reserved {
		return
	}
	conn.close_frame_reserved = true

	payload_len := min(len(payload), 125)
	ws_header := create_close_header(u64(payload_len))

	header_data, header_len := ws.writeFrameHeader(ws_header)
	total_frame_len := header_len + payload_len

	frame_buf := conn.close_frame_buf[:]
	if total_frame_len <= len(frame_buf) {
		copy(frame_buf[:header_len], header_data[:header_len])
		copy(frame_buf[header_len:header_len + payload_len], payload[:payload_len])

		item := Send_Item {
			lease  = Frame_Lease(Connection_Stable_Frame_Lease{data = frame_buf[:total_frame_len], owner = conn.handle}),
			handle = conn.handle,
			action = action,
		}
		outbox_enqueue(conn, item, priority = true)
	} else {
		conn.close_frame_reserved = false
	}
}

send_websocket_close_frame_internal :: proc(conn: ^NRC_Connection, code: u16, reason: string, action: Send_Completion_Action) {
	close_data: [125]byte
	close_data[0] = u8(code >> 8)
	close_data[1] = u8(code & 0xFF)
	reason_bytes := transmute([]byte)reason
	reason_len := min(len(reason_bytes), len(close_data) - 2)
	copy(close_data[2:2 + reason_len], reason_bytes[:reason_len])
	send_websocket_close_payload_internal(conn, close_data[:2 + reason_len], action)
}

send_websocket_peer_close_reply :: proc(conn: ^NRC_Connection, payload: []byte) {
	if !connection_begin_graceful_logical_close(conn, false) {
		return
	}
	send_websocket_close_payload_internal(conn, payload, .Peer_Close_After_Send)
}

// Send WebSocket close frame and then perform graceful FIN/close teardown.
send_websocket_close_frame_and_close :: proc(conn: ^NRC_Connection, code: u16, reason: string) {
	if !connection_begin_graceful_logical_close(conn, false) {
		return
	}
	send_websocket_close_frame_internal(conn, code, reason, .Close_After_Send)
}

send_error_response :: proc(c: ^NRC_Connection, origin_opcode: pr.Opcode, error_msg: string, correlation_id: u32 = 0) {
	// Parse failures can happen before request correlation_id is readable.
	// In that case callers intentionally send correlation_id=0.
	msg := pr.ErrorResponse {
		origin_opcode  = origin_opcode,
		error_msg      = transmute([]byte)error_msg,
		correlation_id = correlation_id,
	}

	protocol_size := pr.getSizeErrorResponse(msg)
	buf, header_len := allocate_websocket_frame_buffer(protocol_size, "error response")
	if buf == nil do return

	protocol_len := pr.serializeErrorResponse(msg, buf[header_len:])
	if protocol_len > 0 {
		total_len := header_len + protocol_len
		_ = send_pooled_buffer(c, buf[:total_len])
	} else {
		byte_pool.release(td.spool, buf)
	}
}
