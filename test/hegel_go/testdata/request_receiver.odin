package main

import pr "../../../protocol"
import receiver "../../protocol_fuzz"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"

// JSON tuples keep strings, booleans and full-width integers distinct.
row :: proc(fields: []any, err: pr.ProtocolParseError) {
	if err != nil {fmt.println("invalid"); return}
	b, e := json.marshal(fields)
	assert(e == nil)
	fmt.println(string(b))
	delete(b)
}

decode :: proc(frame: []byte) {
	if err := receiver.exercise(frame); err != nil {row(nil, err); return}
	d := frame[2:]
	att: [pr.MAX_ATTACHMENTS_PER_TASK]pr.Attachment
	#partial switch pr.get_opcode(frame) {
	case .C_Operation:
		id, inner, e := pr.parseOperation(d)
		if e != nil {row(nil, e); return}
		r, err := pr.parseDeleteTaskRequest(inner[2:])
		row({id, u16(pr.get_opcode(inner)), r.conv_id, r.task_id, r.correlation_id}, err)
	case .C_SendMessage:
		r, e := pr.parseSendMessageRequest(d); row({r.conv_id, r.client_req_id, r.content_type, string(r.content)}, e)
	case .C_SubscribeConvs:
		r, e := pr.parseSubscribeConvsRequest(d); row({r.conv_ids}, e)
	case .C_UnsubscribeConvs:
		r, e := pr.parseUnsubscribeConvsRequest(d); row({r.conv_ids, r.correlation_id}, e)
	case .C_Stats:
		r, e := pr.parseStatsRequest(d); row({r.timestamp, r.database_stats, r.database_version}, e)
	case .C_Ping:
		r, e := pr.parsePingRequest(d); row({r.timestamp}, e)
	case .C_StartDM:
		r, e := pr.parseStartDMRequest(d); row({r.username, r.correlation_id}, e)
	case .C_ListDMs:
		r, e := pr.parseListDMsRequest(d); row({r.correlation_id}, e)
	case .C_LeaveDM:
		r, e := pr.parseLeaveDMRequest(d); row({r.conv_id, r.correlation_id}, e)
	case .C_CreateTask:
		r, e := pr.parseCreateTaskRequest(d, att[:])
		row(
			{
				r.conv_id,
				string(r.title),
				string(r.description),
				r.priority,
				r.color,
				string(r.external_ref),
				r.due_at,
				len(r.attachments),
				r.status,
				string(r.project),
				r.correlation_id,
				r.operation_id,
			},
			e,
		)
	case .C_UpdateTask:
		r, e := pr.parseUpdateTaskRequest(d, att[:])
		row(
			{
				r.conv_id,
				r.task_id,
				string(r.title),
				string(r.description),
				r.status,
				string(r.assignee),
				r.priority,
				r.color,
				string(r.external_ref),
				r.due_at,
				r.blocked_by,
				len(r.attachments),
				r.preserve_attachments,
				string(r.project),
				r.correlation_id,
			},
			e,
		)
	case .C_DeleteTask:
		r, e := pr.parseDeleteTaskRequest(d); row({r.conv_id, r.task_id, r.correlation_id}, e)
	case .C_MoveTask:
		r, e := pr.parseMoveTaskRequest(d); row({r.conv_id, r.task_id, r.status, transmute(u8)r.flags, r.order_index, r.correlation_id}, e)
	case .C_GetTasks:
		r, e := pr.parseGetTasksRequest(d); row({r.conv_id, r.correlation_id}, e)
	case .C_ListTasksPaged:
		r, e := pr.parseListTasksPagedRequest(d)
		row({r.conv_id, r.status_mask, r.limit, r.has_cursor, r.cursor_sort_at, r.cursor_task_id, r.correlation_id}, e)
	case .C_GetTask:
		r, e := pr.parseGetTaskRequest(d); row({r.conv_id, r.task_id, r.correlation_id}, e)
	case .C_ApplyTransaction:
		ops: [pr.MAX_TRANSACTION_OPERATIONS]pr.TransactionOperation
		r, e := pr.parseApplyTransactionRequest(d, ops[:]); if e != nil {row(nil, e); return}
		// The modeled transaction creates a task, then references it from an edge.
		assert(len(r.operations) == 2)
		t, te := pr.parseTransactionTaskCreate(r.operations[0].body); if te != nil {row(nil, te); return}
		x, xe := pr.parseTransactionEdgeCreate(r.operations[1].body)
		row(
			{
				r.version,
				r.correlation_id,
				r.operations[0].op_type,
				t.conv_id,
				t.status,
				t.priority,
				t.color,
				t.due_at,
				t.blocked_by.kind,
				t.blocked_by.entity_type,
				t.blocked_by.value,
				string(t.title),
				string(t.description),
				string(t.external_ref),
				string(t.project),
				r.operations[1].op_type,
				x.conv_id,
				x.source.kind,
				x.source.entity_type,
				x.source.value,
				x.target.kind,
				x.target.entity_type,
				x.target.value,
				x.relation,
			},
			xe,
		)
	case .C_QueryTasks:
		r, e := pr.parseTaskQueryRequest(d)
		row(
			{
				r.conv_id,
				r.status_mask,
				r.limit,
				r.sort,
				r.descending,
				r.color,
				r.blocked,
				r.overdue_before,
				r.has_assignee,
				string(r.assignee),
				r.has_project,
				string(r.project),
				r.has_cursor,
				r.cursor_number,
				string(r.cursor_text),
				r.cursor_task_id,
				r.correlation_id,
				r.slice_id,
			},
			e,
		)
	case .C_ListTaskProjects, .C_ListTaskAssignees, .C_ListSliceOwners, .C_ListTicketAssignees, .C_ListCalendarPeople, .C_GetWorkspaceOverview:
		r, e := pr.parseListTaskProjectsRequest(d); row({r.conv_id, r.correlation_id}, e)
	case .C_CreateAsset:
		r, e := pr.parseCreateAssetRequest(d, att[:])
		row(
			{
				r.conv_id,
				r.asset_type,
				r.parent_type,
				r.parent_id,
				r.payload_encoding,
				r.payload_raw_len,
				string(r.preview),
				string(r.payload),
				len(r.attachments),
				r.correlation_id,
			},
			e,
		)
	case .C_UpdateAsset:
		r, e := pr.parseUpdateAssetRequest(d, att[:])
		row({r.conv_id, r.asset_id, r.payload_encoding, r.payload_raw_len, string(r.preview), string(r.payload), len(r.attachments), r.correlation_id}, e)
	case .C_DeleteAsset:
		r, e := pr.parseDeleteAssetRequest(d); row({r.conv_id, r.asset_id, r.correlation_id}, e)
	case .C_GetAsset:
		r, e := pr.parseGetAssetRequest(d); row({r.conv_id, r.asset_id, r.correlation_id}, e)
	case .C_ListAssets:
		r, e := pr.parseListAssetsRequest(d); row({r.conv_id, r.filter_by_type, r.asset_type, r.full_content, r.correlation_id}, e)
	case .C_ListAssetsPaged:
		r, e := pr.parseListAssetsPagedRequest(d)
		row(
			{r.conv_id, r.asset_type, r.full_content, r.limit, r.has_cursor, r.cursor_updated_at, r.cursor_asset_id, r.correlation_id, r.active_contacts_only},
			e,
		)
	case .C_ListAssetsPagedByProject:
		r, e := pr.parseListAssetsPagedByProjectRequest(d)
		row({r.conv_id, r.asset_type, r.full_content, r.limit, r.has_cursor, r.cursor_updated_at, r.cursor_asset_id, r.project, r.correlation_id}, e)
	case .C_ListAssetsPagedByTag:
		r, e := pr.parseListAssetsPagedByTagRequest(d)
		row({r.conv_id, r.asset_type, r.full_content, r.limit, r.has_cursor, r.cursor_updated_at, r.cursor_asset_id, r.tag, r.correlation_id}, e)
	case .C_ListNoteProjects:
		r, e := pr.parseListNoteProjectsRequest(d); row({r.conv_id, r.correlation_id}, e)
	case .C_ListNoteTags:
		r, e := pr.parseListNoteTagsRequest(d); row({r.conv_id, r.correlation_id}, e)
	case .C_CreateEdge:
		r, e := pr.parseCreateEdgeRequest(d); row({r.conv_id, r.source_type, r.source_id, r.target_type, r.target_id, r.relation, r.correlation_id}, e)
	case .C_DeleteEdge:
		r, e := pr.parseDeleteEdgeRequest(d); row({r.conv_id, r.edge_id, r.correlation_id}, e)
	case .C_ListEdges:
		r, e := pr.parseListEdgesRequest(d); row({r.conv_id, r.target_type, r.target_id, r.correlation_id}, e)
	case .C_ListAllEdges:
		r, e := pr.parseListAllEdgesRequest(d); row({r.conv_id, r.correlation_id}, e)
	case .C_GraphQuery:
		r, e := pr.parseGraphQueryRequest(d)
		row({r.conv_id, r.start_type, r.start_id, r.max_depth, r.relation_mask, r.direction, r.flags, r.correlation_id}, e)
	case .C_GraphShortestPath:
		r, e := pr.parseGraphShortestPathRequest(d)
		row({r.conv_id, r.from_type, r.from_id, r.to_type, r.to_id, r.relation_mask, r.direction, r.max_depth, r.flags, r.correlation_id}, e)
	case .C_GraphDegree:
		r, e := pr.parseGraphDegreeRequest(d); row({r.conv_id, r.top_n, r.type_filter, r.relation_mask, r.correlation_id}, e)
	case .C_GraphCommonNeighbors:
		r, e := pr.parseGraphCommonNeighborsRequest(d); row({r.conv_id, r.a_type, r.a_id, r.b_type, r.b_id, r.relation_mask, r.direction, r.correlation_id}, e)
	case .C_SendMessageV2:
		r, e := pr.parseSendMessageV2Request(d); row({r.conv_id, r.client_message_id, r.correlation_id, r.content_type, string(r.content)}, e)
	case .C_SubscribeConvsV2:
		r, e := pr.parseSubscribeConvsV2Request(d); row({r.conv_ids, r.correlation_id}, e)
	case .C_ListMessagesBefore, .C_ReplayMessagesAfter:
		r, e := pr.parseMessageRangeRequest(d); row({r.conv_id, r.cursor, r.limit, r.correlation_id}, e)
	case .C_GraphRank:
		r, e := pr.parseGraphRankRequest(d)
		if e != nil {row(nil, e); return}
		row({r.conv_id, r.anchors[:r.anchor_count], r.candidates[:r.candidate_count], r.max_depth, r.relation_mask, r.direction, r.top_n, r.correlation_id}, e)
	case .C_ListAllEdgesPaged:
		r, e := pr.parseListAllEdgesPagedRequest(d); row({r.conv_id, r.limit, r.after_edge_id, r.correlation_id}, e)
	case .C_ListEdgesPaged:
		r, e := pr.parseListEdgesPagedRequest(d); row({r.conv_id, r.target_type, r.target_id, r.limit, r.after_edge_id, r.correlation_id}, e)
	case .C_SearchCustomers:
		r, e := pr.parseSearchCustomersRequest(d); row({r.conv_id, r.limit, r.after_company_id, r.include_archived, string(r.query), r.correlation_id}, e)
	case .C_ListTaskSlices:
		r, e := pr.parseListTaskSlicesRequest(d)
		row(
			{
				r.conv_id,
				r.include_closed,
				r.has_owner,
				string(r.owner),
				r.has_name,
				string(r.name),
				r.limit,
				r.has_cursor,
				r.cursor_closed,
				r.cursor_sort_at,
				r.cursor_slice_id,
				string(r.project),
				r.include_reviews,
				r.include_groups,
				r.has_group,
				r.group_id,
				r.correlation_id,
			},
			e,
		)
	case .C_QueryCalendar:
		r, e := pr.parseCalendarRequest(d)
		row(
			{
				r.conv_id,
				r.start,
				r.end,
				r.limit,
				r.has_cursor,
				r.cursor.at,
				r.cursor.kind,
				r.cursor.id,
				string(r.assignee),
				string(r.project),
				r.correlation_id,
			},
			e,
		)
	case .C_GetTasksByIDs, .C_GetAssetsByIDs:
		ids: [pr.MAX_ID_BATCH_SIZE]u64
		r, e := pr.parseGetRecordsByIDsRequest(d, ids[:]); row({r.conv_id, r.correlation_id, r.full_content, r.ids}, e)
	case .C_ListHistory:
		r, e := pr.parseListHistoryRequest(d); row({r.conv_id, r.kind, r.entity, r.before, r.limit, r.correlation_id}, e)
	case .C_QueryTickets:
		r, e := pr.parseTicketQueryRequest(d); row({r.correlation_id, string(r.query)}, e)
	case .C_ListTaskDependents:
		r, e := pr.parseListTaskDependentsRequest(d); row({r.conv_id, r.task_id, r.limit, r.after_task_id, r.correlation_id}, e)
	case .C_ApplyMonitorRun:
		obs: [pr.MAX_MONITOR_INSTANCES]pr.Monitor_Observation
		r, e := pr.parseApplyMonitorRunRequest(d, obs[:]); row({r.correlation_id, r.monitor_id, r.revision, r.sequence, r.failed, len(r.observations)}, e)
	case .C_ControlMonitorInstance:
		r, e := pr.parseControlMonitorInstanceRequest(d); row({r.correlation_id, r.monitor_id, r.revision, r.instance_id, r.action}, e)
	case .C_ActOnIncident:
		r, e := pr.parseActOnIncidentRequest(d); row({r.correlation_id, r.incident_id, r.revision, r.action, r.assignee}, e)
	case .C_MonitorDelivery:
		r, e := pr.parseMonitorDeliveryRequest(d); row({r.correlation_id, r.monitor_id, r.stream, r.action, r.id, r.generation, r.route}, e)
	case .C_GetMonitorState:
		r, e := pr.parseGetMonitorStateRequest(d); row({r.correlation_id, r.monitor_id, r.detailed, r.cursor, r.revision, r.sequence, r.at}, e)
	case .C_QueryMonitorStatus:
		r, e := pr.parseQueryMonitorStatusRequest(d)
		row({r.correlation_id, r.monitor_id, r.cursor_id, r.cursor_rank, r.at, r.limit, r.include_retired, r.state_filter, r.search}, e)
	case .C_MonitorHistory:
		r, e := pr.parseMonitorHistoryRequest(d); row({r.correlation_id, r.monitor_id, r.snapshot_id, r.cursor, r.at, r.acknowledge}, e)
	case .C_ListOpenIncidents:
		r, e := pr.parseListOpenIncidentsRequest(d); row({r.correlation_id, r.cursor_id, r.limit}, e)
	case .C_Chronicle, .C_Review, .C_PortalAccount, .C_CustomerProject:
		arena: virtual.Arena
		assert(virtual.arena_init_growing(&arena) == nil)
		defer virtual.arena_destroy(&arena)
		context.allocator = virtual.arena_allocator(&arena)
		#partial switch pr.get_opcode(frame) {
		case .C_Chronicle:
			r, c, e := pr.parseChronicleRequest(d)
			if r.op == "requeue" && len(r.sources) == 1 {row({r.op, r.sources[0], c}, e)} else {row({r.op, c}, e)}
		case .C_Review:
			r, c, e := pr.parseReviewRequest(d); row({r.op, r.form_id, c}, e)
		case .C_PortalAccount:
			r, c, e := pr.parsePortalAccountRequest(d); row({r.op, r.cursor, c}, e)
		case .C_CustomerProject:
			r, c, e := pr.parseCustomerProjectRequest(d); row({r.op, r.project_id, r.task_id, r.if_revision, r.title, c}, e)
		}
	case:
		panic("missing request field model")
	}
}

main :: proc() {
	if os.args[1] == "--opcodes" {
		for op in pr.Opcode do fmt.println(u16(op))
		return
	}
	data, err := os.read_entire_file(os.args[1], context.allocator)
	assert(err == nil)
	defer delete(data)
	for rest := data; len(rest) != 0; {
		n, ok := endian.get_u32(rest, .Big)
		assert(ok)
		decode(rest[4:4 + int(n)])
		rest = rest[4 + int(n):]
	}
}
