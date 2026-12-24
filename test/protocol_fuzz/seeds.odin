package protocol_fuzz

import pr "../../protocol"
import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:strings"

// The corpus is generated from the protocol package's own serializers and
// write_* helpers and re-parsed before it is written. A serializer/parser drift
// therefore fails the generator loudly instead of silently producing seeds that
// never reach a handler. Where only other clients encode a request, the seed
// supplies a representative wire frame for the same production decoder.

SEED_DIR_FLAG :: "-nrc-write-seeds="
MAX_SEED_BYTES :: 64 * 1024

Seed :: struct {
	name:  string,
	bytes: []byte,
}

// A string literal has the same {ptr, len} layout as a byte slice.
bstr :: proc "contextless" (s: string) -> []byte {return transmute([]byte)s}

SEED_ATTACHMENTS := [?]pr.Attachment {
	{file_id = bstr("01H8Z3W0Q4"), filename = bstr("spec.pdf"), size = 2048, mime_type = bstr("application/pdf"), uploaded_at = 1_700_000_000_000_000_000},
	{file_id = bstr("01H8Z3W0Q5"), filename = bstr("shot.png"), size = 512, mime_type = bstr("image/png"), uploaded_at = 1_700_000_100_000_000_000},
}

add_seed :: proc(seeds: ^[dynamic]Seed, name: string, bytes: []byte) {
	clone := make([]byte, len(bytes), context.allocator)
	copy(clone, bytes)
	append(seeds, Seed{name = name, bytes = clone})
}

build_task_and_asset_seeds :: proc(seeds: ^[dynamic]Seed, buf: []byte) {
	task_create := pr.CreateTaskRequest {
		conv_id        = 42,
		title          = bstr("Ship protocol fuzzing"),
		description    = bstr("Exercise the request parsers"),
		priority       = 3,
		color          = .Gold,
		external_ref   = bstr("NRC-300"),
		due_at         = 1_700_000_200_000_000_000,
		status         = .Note,
		project        = bstr("tooling"),
		correlation_id = 0xdeadbeef,
	}
	n := pr.serializeCreateTaskRequest(task_create, buf)
	assert(n > 0)
	add_seed(seeds, "create_task_min", buf[:n])

	task_create.attachments = SEED_ATTACHMENTS[:]
	task_create.description = bstr("")
	task_create.project = bstr("")
	n = pr.serializeCreateTaskRequest(task_create, buf)
	assert(n > 0)
	add_seed(seeds, "create_task_attachments", buf[:n])
	task_create.operation_id[15] = 1
	n = pr.serializeCreateTaskRequest(task_create, buf)
	assert(n > 0)
	add_seed(seeds, "create_task_operation_id", buf[:n])

	task_update := pr.UpdateTaskRequest {
		conv_id        = 42,
		task_id        = 7,
		title          = bstr("Updated title"),
		description    = bstr("Updated description"),
		status         = .InProgress,
		assignee       = bstr("rene"),
		priority       = 2,
		color          = .Red,
		external_ref   = bstr("NRC-301"),
		due_at         = 1_700_000_300_000_000_000,
		blocked_by     = 5,
		project        = bstr("tooling"),
		correlation_id = 0x01020304,
	}
	n = pr.serializeUpdateTaskRequest(task_update, buf)
	assert(n > 0)
	add_seed(seeds, "update_task_min", buf[:n])

	task_update.attachments = SEED_ATTACHMENTS[:]
	n = pr.serializeUpdateTaskRequest(task_update, buf)
	assert(n > 0)
	add_seed(seeds, "update_task_attachments", buf[:n])

	task_update.preserve_attachments = true
	n = pr.serializeUpdateTaskRequest(task_update, buf)
	assert(n > 0)
	add_seed(seeds, "update_task_preserve", buf[:n])

	asset_create := pr.CreateAssetRequest {
		conv_id          = 42,
		asset_type       = .Note,
		parent_type      = .Task,
		parent_id        = 7,
		payload_encoding = .Plain,
		preview          = bstr("A note preview"),
		payload          = bstr("# Heading\n\nBody text.\n"),
		correlation_id   = 0x0a0b0c0d,
	}
	asset_create.payload_raw_len = u32(len(asset_create.payload))
	n = pr.serializeCreateAssetRequest(asset_create, buf)
	assert(n > 0)
	add_seed(seeds, "create_asset_min", buf[:n])

	asset_create.asset_type = .Document
	asset_create.parent_type = .Asset
	asset_create.parent_id = 3
	asset_create.payload_encoding = .Zstd
	asset_create.payload = bstr("\x28\xb5\x2f\xfd\x00\x58\x25\x00\x00")
	asset_create.payload_raw_len = 4096
	asset_create.attachments = SEED_ATTACHMENTS[:]
	asset_create.if_parent_updated_at = 1_700_000_000_000_000_000
	n = pr.serializeCreateAssetRequest(asset_create, buf)
	assert(n > 0)
	add_seed(seeds, "create_asset_parent_version", buf[:n])

	asset_update := pr.UpdateAssetRequest {
		conv_id          = 42,
		asset_id         = 11,
		payload_encoding = .Plain,
		preview          = bstr("Updated preview"),
		payload          = bstr("updated payload"),
		correlation_id   = 0x11223344,
	}
	asset_update.payload_raw_len = u32(len(asset_update.payload))
	n = pr.serializeUpdateAssetRequest(asset_update, buf)
	assert(n > 0)
	add_seed(seeds, "update_asset_min", buf[:n])

	asset_update.attachments = SEED_ATTACHMENTS[:]
	n = pr.serializeUpdateAssetRequest(asset_update, buf)
	assert(n > 0)
	add_seed(seeds, "update_asset_attachments", buf[:n])
}

build_message_seeds :: proc(seeds: ^[dynamic]Seed, buf: []byte) {
	message := pr.SendMessageV2Request {
		conv_id           = 42,
		client_message_id = {'0', '1', 'H', '8', 'Z', '3', 'W', '0', 'Q', '6', 'A', 'B', 'C', 'D', 'E', 'F'},
		correlation_id    = 0x55667788,
		content_type      = .Markdown,
		content           = bstr("**hello** from the fuzzer"),
	}
	n := pr.serializeSendMessageV2Request(message, buf)
	assert(n > 0)
	add_seed(seeds, "send_message_v2", buf[:n])

	conv_ids := [?]pr.ConversationID{1, 42, 9001}
	subscribe := pr.SubscribeConvsV2Request {
		conv_ids       = conv_ids[:],
		correlation_id = 0x99aabbcc,
	}
	n = pr.serializeSubscribeConvsV2Request(subscribe, buf)
	assert(n > 0)
	add_seed(seeds, "subscribe_convs_v2", buf[:n])

	graph := pr.GraphQueryRequest {
		conv_id        = 42,
		start_type     = pr.TargetType.Task,
		start_id       = 7,
		max_depth      = 3,
		relation_mask  = 0x000f,
		direction      = .Both,
		flags          = 0,
		correlation_id = 0xddeeff00,
	}
	n = pr.serializeGraphQueryRequest(graph, buf)
	assert(n > 0)
	add_seed(seeds, "graph_query", buf[:n])
}

build_transaction_seeds :: proc(seeds: ^[dynamic]Seed, buf: []byte) {
	bodies := make([]byte, 8 * 1024, context.allocator)
	defer delete(bodies, context.allocator)

	task_create := pr.TransactionTaskCreate {
		conv_id = 42,
		status = .Note,
		priority = 4,
		color = .Gold,
		due_at = 1_700_000_200_000_000_000,
		blocked_by = {kind = .Existing, entity_type = .Task, value = 0},
		title = bstr("Fuzzed task"),
		description = bstr("Created by the transaction codec"),
		external_ref = bstr("NRC-300"),
		project = bstr("tooling"),
	}
	create_size := pr.serializeTransactionTaskCreate(task_create, bodies)
	assert(create_size > 0)
	single := [?]pr.TransactionOperation{{op_type = .TaskCreate, body = bodies[:create_size]}}
	n := pr.serializeApplyTransactionRequest(0x12345678, single[:], buf)
	assert(n > 0)
	add_seed(seeds, "transaction_task_create", buf[:n])

	// Each body is serialized into its own slice so the envelope can reference
	// them together.
	body_offsets: [7]int
	body_lengths: [7]int
	offset := 0

	body_offsets[0] = offset
	body_lengths[0] = pr.serializeTransactionTaskCreate(task_create, bodies[offset:])
	offset += body_lengths[0]

	task_patch := pr.TransactionTaskPatch {
		conv_id = 42,
		task = {kind = .Existing, entity_type = .Task, value = 9},
		if_updated_at = 1_700_000_000_000_000_000,
		present = pr.TRANSACTION_TASK_PATCH_TITLE | pr.TRANSACTION_TASK_PATCH_STATUS | pr.TRANSACTION_TASK_PATCH_ASSIGNEE | pr.TRANSACTION_TASK_PATCH_PROJECT,
		status = .InProgress,
		title = bstr("Renamed task"),
		assignee = bstr("rene"),
		project = bstr("fuzzing"),
	}
	body_offsets[1] = offset
	body_lengths[1] = pr.serializeTransactionTaskPatch(task_patch, bodies[offset:])
	offset += body_lengths[1]

	asset_create := pr.TransactionAssetCreate {
		conv_id = 42,
		asset_type = .Note,
		parent_type = .Asset,
		parent = {kind = .Existing, entity_type = .Asset, value = 7},
		payload_encoding = .Zstd,
		payload_raw_len = 512,
		preview = bstr("Compressed note preview"),
		payload = bstr("\x28\xb5\x2f\xfd\x00\x58\x25\x00\x00"),
	}
	body_offsets[2] = offset
	body_lengths[2] = pr.serializeTransactionAssetCreate(asset_create, bodies[offset:])
	offset += body_lengths[2]

	asset_patch := pr.TransactionAssetPatch {
		conv_id = 42,
		asset = {kind = .Existing, entity_type = .Asset, value = 11},
		if_updated_at = 0,
		present = pr.TRANSACTION_ASSET_PATCH_PREVIEW | pr.TRANSACTION_ASSET_PATCH_PAYLOAD,
		payload_encoding = .Plain,
		payload_raw_len = 11,
		preview = bstr("Patched preview"),
		payload = bstr("plain bytes"),
	}
	body_offsets[3] = offset
	body_lengths[3] = pr.serializeTransactionAssetPatch(asset_patch, bodies[offset:])
	offset += body_lengths[3]

	edge_create := pr.TransactionEdgeCreate {
		conv_id = 42,
		source = {kind = .Existing, entity_type = .Task, value = 3},
		target = {kind = .CreatedBy, entity_type = .Asset, value = 0},
		relation = .MemberOf,
	}
	body_offsets[4] = offset
	body_lengths[4] = pr.serializeTransactionEdgeCreate(edge_create, bodies[offset:])
	offset += body_lengths[4]

	task_delete := pr.TransactionDelete {
		conv_id = 42,
		entity = {kind = .Existing, entity_type = .Task, value = 5},
		if_updated_at = 1_700_000_000_000_000_000,
	}
	body_offsets[5] = offset
	body_lengths[5] = pr.serializeTransactionDelete(task_delete, bodies[offset:], .Task)
	offset += body_lengths[5]

	edge_delete := pr.TransactionDelete {
		conv_id = 42,
		entity = {kind = .Existing, entity_type = .Edge, value = 5},
	}
	body_offsets[6] = offset
	body_lengths[6] = pr.serializeTransactionDelete(edge_delete, bodies[offset:], .Edge)
	offset += body_lengths[6]

	op_types := [?]pr.TransactionOperationType{.TaskCreate, .TaskPatch, .AssetCreate, .AssetPatch, .EdgeCreate, .TaskDelete, .EdgeDelete}
	mixed: [7]pr.TransactionOperation
	for op_type, i in op_types {
		assert(body_lengths[i] > 0)
		mixed[i] = {
			op_type = op_type,
			body    = bodies[body_offsets[i]:body_offsets[i] + body_lengths[i]],
		}
	}
	n = pr.serializeApplyTransactionRequest(0x87654321, mixed[:], buf)
	assert(n > 0)
	add_seed(seeds, "transaction_mixed", buf[:n])
}

build_request_seeds :: proc(seeds: ^[dynamic]Seed, buf: []byte) {
	n: int

	// Legacy chat and presence.
	n = pr.serializeSendMessageRequest(42, 7, .PlainText, bstr("hello from the fuzzer"), buf)
	assert(n > 0)
	add_seed(seeds, "send_message_legacy", buf[:n])

	convs := [?]pr.ConversationID{1, 42, 9001}
	n = pr.serializeSubscribeConvsRequest(convs[:], buf)
	assert(n > 0)
	add_seed(seeds, "subscribe_convs", buf[:n])
	n = pr.serializeUnsubscribeConvsRequest(convs[:], buf, 0x01020304)
	assert(n > 0)
	add_seed(seeds, "unsubscribe_convs", buf[:n])

	n = pr.serializeStatsRequest(1_700_000_000_000_000_000, buf)
	assert(n > 0)
	add_seed(seeds, "stats", buf[:n])
	n = pr.serializePingRequest(1_700_000_000_000_000_000, buf)
	assert(n > 0)
	add_seed(seeds, "ping", buf[:n])

	// Direct messages.
	n = pr.serializeStartDMRequest("rene", 0x01020304, buf)
	assert(n > 0)
	add_seed(seeds, "start_dm", buf[:n])
	n = pr.serializeListDMsRequest(0x01020304, buf)
	assert(n > 0)
	add_seed(seeds, "list_dms", buf[:n])
	n = pr.serializeLeaveDMRequest(42, 0x01020304, buf)
	assert(n > 0)
	add_seed(seeds, "leave_dm", buf[:n])

	// Task requests.
	n = pr.serializeDeleteTaskRequest(42, 7, buf, 0x01020304)
	assert(n > 0)
	add_seed(seeds, "delete_task", buf[:n])
	copy(buf[18:18 + n], buf[:n])
	endian.put_u16(buf, .Big, u16(pr.Opcode.C_Operation))
	copy(buf[2:18], bstr("\x00operation-id-01"))
	add_seed(seeds, "operation_delete_task", buf[:18 + n])
	copy(buf[28:28 + n], buf[18:18 + n])
	endian.put_u16(buf[18:], .Big, 0xffff)
	endian.put_u64(buf[20:], .Big, 0x0102030405060708)
	add_seed(seeds, "guarded_operation_delete_task", buf[:28 + n])
	move := pr.MoveTaskRequest {
		conv_id        = 42,
		task_id        = 7,
		status         = .InProgress,
		flags          = {},
		order_index    = 2,
		correlation_id = 0x01020304,
	}
	n = pr.serializeMoveTaskRequest(move, buf)
	assert(n > 0)
	add_seed(seeds, "move_task", buf[:n])
	n = pr.serializeGetTasksRequest({conv_id = 42, correlation_id = 0x01020304}, buf)
	assert(n > 0)
	add_seed(seeds, "get_tasks", buf[:n])
	n = pr.serializeListTasksPagedRequest({conv_id = 42, status_mask = 0x0f, limit = 25, correlation_id = 0x01020304}, buf)
	assert(n > 0)
	add_seed(seeds, "list_tasks_paged", buf[:n])
	n = pr.serializeGetTaskRequest({conv_id = 42, task_id = 7, correlation_id = 0x01020304}, buf)
	assert(n > 0)
	add_seed(seeds, "get_task", buf[:n])
	n = pr.serializeTaskQueryRequest(
		{
			conv_id = 42,
			status_mask = 0x0f,
			limit = 25,
			sort = .Priority,
			color = 255,
			has_assignee = true,
			assignee = bstr("rene"),
			has_project = true,
			project = bstr("tooling"),
			correlation_id = 0x01020304,
		},
		buf,
	)
	assert(n > 0)
	add_seed(seeds, "query_tasks", buf[:n])

	// The project register backs six opcodes with one wire format.
	for entry in ([?]struct {
			op:   pr.Opcode,
			name: string,
		}{{.C_ListTaskProjects, "list_task_projects"}, {.C_ListTaskAssignees, "list_task_assignees"}, {.C_ListSliceOwners, "list_slice_owners"}, {.C_ListTicketAssignees, "list_ticket_assignees"}, {.C_ListCalendarPeople, "list_calendar_people"}, {.C_GetWorkspaceOverview, "workspace_overview"}}) {
		n = pr.serializeListTaskProjectsRequest(42, 0x01020304, buf, entry.op)
		assert(n > 0)
		add_seed(seeds, entry.name, buf[:n])
	}

	n = pr.serializeListTaskSlicesRequest(
		{conv_id = 42, has_owner = true, owner = bstr("rene"), has_name = true, name = bstr("tooling"), limit = 25, correlation_id = 0x01020304},
		buf,
	)
	assert(n > 0)
	add_seed(seeds, "list_task_slices", buf[:n])

	calendar_start := i64(1_700_000_000_000_000_000)
	n = pr.serializeCalendarRequest(
		{
			conv_id = 42,
			start = calendar_start,
			end = calendar_start + 86_400_000_000_000,
			limit = 50,
			assignee = bstr("rene"),
			project = bstr("tooling"),
			correlation_id = 0x01020304,
		},
		buf,
	)
	assert(n > 0)
	add_seed(seeds, "query_calendar", buf[:n])

	// Batch reads share one format; the opcode selects the entity type.
	ids := [?]u64{7, 9}
	for entry in ([?]struct {
			op:   pr.Opcode,
			name: string,
		}{{.C_GetTasksByIDs, "get_tasks_by_ids"}, {.C_GetAssetsByIDs, "get_assets_by_ids"}}) {
		n = pr.serializeGetRecordsByIDsRequest({conv_id = 42, correlation_id = 0x01020304, full_content = true, ids = ids[:]}, buf, entry.op)
		assert(n > 0)
		add_seed(seeds, entry.name, buf[:n])
	}

	n = pr.serializeListTaskDependentsRequest({conv_id = 42, task_id = 7, limit = 25, after_task_id = 0, correlation_id = 0x01020304}, buf)
	assert(n > 0)
	add_seed(seeds, "list_task_dependents", buf[:n])

	// Assets.
	n = pr.serializeDeleteAssetRequest(42, 11, buf, 0x01020304)
	assert(n > 0)
	add_seed(seeds, "delete_asset", buf[:n])
	n = pr.serializeGetAssetRequest(42, 11, buf, 0x01020304)
	assert(n > 0)
	add_seed(seeds, "get_asset", buf[:n])
	n = pr.serializeListAssetsRequest(42, true, .Note, false, buf, 0x01020304)
	assert(n > 0)
	add_seed(seeds, "list_assets", buf[:n])
	n = pr.serializeListAssetsPagedRequest(42, .Note, false, 25, false, 0, 0, buf, 0x01020304)
	assert(n > 0)
	add_seed(seeds, "list_assets_paged", buf[:n])
	n = pr.serializeListAssetsPagedByProjectRequest(42, .Note, false, 25, false, 0, 0, "tooling", buf, 0x01020304)
	assert(n > 0)
	add_seed(seeds, "list_assets_by_project", buf[:n])
	n = pr.serializeListNoteProjectsRequest(42, buf, 0x01020304)
	assert(n > 0)
	add_seed(seeds, "list_note_projects", buf[:n])
	n = pr.serializeListAssetsPagedByTagRequest(42, .Note, false, 25, false, 0, 0, "fuzzing", buf, 0x01020304)
	assert(n > 0)
	add_seed(seeds, "list_assets_by_tag", buf[:n])
	n = pr.serializeListNoteTagsRequest(42, buf, 0x01020304)
	assert(n > 0)
	add_seed(seeds, "list_note_tags", buf[:n])

	// Edges.
	n = pr.serializeCreateEdgeRequest(
		{conv_id = 42, source_type = .Task, source_id = 7, target_type = .Asset, target_id = 11, relation = .MemberOf, correlation_id = 0x01020304},
		buf,
	)
	assert(n > 0)
	add_seed(seeds, "create_edge", buf[:n])
	n = pr.serializeDeleteEdgeRequest(42, 3, buf, 0x01020304)
	assert(n > 0)
	add_seed(seeds, "delete_edge", buf[:n])
	n = pr.serializeListEdgesRequest({conv_id = 42, target_type = .Task, target_id = 7, correlation_id = 0x01020304}, buf)
	assert(n > 0)
	add_seed(seeds, "list_edges", buf[:n])
	n = pr.serializeListAllEdgesRequest({conv_id = 42, correlation_id = 0x01020304}, buf)
	assert(n > 0)
	add_seed(seeds, "list_all_edges", buf[:n])
	n = pr.serializeListAllEdgesPagedRequest({conv_id = 42, limit = 25, after_edge_id = 0, correlation_id = 0x01020304}, buf)
	assert(n > 0)
	add_seed(seeds, "list_all_edges_paged", buf[:n])
	n = pr.serializeListEdgesPagedRequest({conv_id = 42, target_type = .Task, target_id = 7, limit = 25, after_edge_id = 0, correlation_id = 0x01020304}, buf)
	assert(n > 0)
	add_seed(seeds, "list_edges_paged", buf[:n])
	n = pr.serializeSearchCustomersRequest({conv_id = 42, limit = 25, after_company_id = 0, query = bstr("acme"), correlation_id = 0x01020304}, buf)
	assert(n > 0)
	add_seed(seeds, "search_customers", buf[:n])

	// Graph.
	n = pr.serializeGraphShortestPathRequest(
		{
			conv_id = 42,
			from_type = .Task,
			from_id = 7,
			to_type = .Asset,
			to_id = 11,
			relation_mask = 0x000f,
			direction = .Both,
			max_depth = 3,
			flags = 0,
			correlation_id = 0x01020304,
		},
		buf,
	)
	assert(n > 0)
	add_seed(seeds, "graph_shortest_path", buf[:n])
	n = pr.serializeGraphDegreeRequest({conv_id = 42, top_n = 10, type_filter = 0, relation_mask = 0x000f, correlation_id = 0x01020304}, buf)
	assert(n > 0)
	add_seed(seeds, "graph_degree", buf[:n])
	n = pr.serializeGraphCommonNeighborsRequest(
		{conv_id = 42, a_type = .Task, a_id = 7, b_type = .Task, b_id = 9, relation_mask = 0x000f, direction = .Both, correlation_id = 0x01020304},
		buf,
	)
	assert(n > 0)
	add_seed(seeds, "graph_common_neighbors", buf[:n])

	rank := pr.GraphRankRequest {
		conv_id         = 42,
		anchor_count    = 1,
		candidate_count = 1,
		max_depth       = 3,
		relation_mask   = 0x000f,
		direction       = .Both,
		top_n           = 10,
		correlation_id  = 0x01020304,
	}
	rank.anchors[0] = {
		target_type = .Task,
		target_id   = 7,
	}
	rank.candidates[0] = {
		target_type = .Asset,
		target_id   = 11,
	}
	n = pr.serializeGraphRankRequest(rank, buf)
	assert(n > 0)
	add_seed(seeds, "graph_rank", buf[:n])

	// Retained message ranges.
	range := pr.MessageRangeRequest {
		conv_id        = 42,
		cursor         = 100,
		limit          = 25,
		correlation_id = 0x01020304,
	}
	n = pr.serializeMessageRangeRequest(.C_ListMessagesBefore, range, buf)
	assert(n > 0)
	add_seed(seeds, "list_messages_before", buf[:n])
	n = pr.serializeMessageRangeRequest(.C_ReplayMessagesAfter, range, buf)
	assert(n > 0)
	add_seed(seeds, "replay_messages_after", buf[:n])

	// History: workspace-data scope, entity filter, page limit.
	n = pr.serializeListHistoryRequest({conv_id = pr.WORKSPACE_DATA_ID, kind = 1, entity = 7, before = 100, limit = 25, correlation_id = 0x01020304}, buf)
	assert(n > 0)
	add_seed(seeds, "list_history", buf[:n])

	// Chronicle JSON requests own decoded strings; include escaped text and
	// identities above signed-64-bit range in serializer-generated seeds.
	chronicle_names := [4]string{"chronicle_status", "chronicle_claim", "chronicle_chunk", "chronicle_commit"}
	for request, i in ([?]pr.Chronicle_Request{{op = "status"}, {op = "claim", consumer = pr.CHRONICLE_CONSUMER_VERSION, limit = 32}, {op = "chunk", consumer = pr.CHRONICLE_CONSUMER_VERSION, epoch = "1", generation = "9007199254740993", cursor = "18446744073709551615", field = 5, length = 16384}, {op = "commit", consumer = pr.CHRONICLE_CONSUMER_VERSION, epoch = "1", generation = "9007199254740993", sources = {"9007199254740993", "18446744073709551615"}, outcome = "result", summary = "Notiz: \"α\" wurde geändert.", model = "fake", prompt_version = "test", schema_version = "s1"}}) {
		n = pr.serializeChronicleRequest(request, 0x01020304, buf)
		assert(n > 0)
		add_seed(seeds, chronicle_names[i], buf[:n])
	}

	n = pr.serializeReviewRequest({op = "get", form_id = "9007199254740993"}, 0x01020304, buf)
	assert(n > 0)
	add_seed(seeds, "review_get", buf[:n])

	// Customer project requests are produced by Go and JS, not an Odin serializer.
	project := bstr(`{"op":"task_update","project_id":"9007199254740993","task_id":"42","if_revision":"2","title":"Review \"α\"","tags":["A","B"]}`)
	endian.put_u16(buf, .Big, u16(pr.Opcode.C_CustomerProject))
	copy(buf[2:], project)
	endian.put_u32(buf[2 + len(project):], .Big, 0x01020304)
	add_seed(seeds, "customer_project_task_update", buf[:6 + len(project)])

	n = pr.serializeListIncidentsRequest({correlation_id = 0x01020304, limit = 16}, buf)
	assert(n > 0)
	add_seed(seeds, "list_incidents_first", buf[:n])
	n = pr.serializeListIncidentsRequest({correlation_id = 0x01020304, cursor_opened_at = max(i64), cursor_id = max(u64), limit = 1, cursor_priority = 1}, buf)
	assert(n > 0)
	add_seed(seeds, "list_incidents_cursor", buf[:n])

	n = pr.serializeApplyMonitorRunRequest({correlation_id = 31, monitor_id = 7, revision = 11, sequence = 13, observations = {{"worker", 1, 1.25}}}, buf)
	assert(n > 0)
	add_seed(seeds, "apply_monitor_run", buf[:n])
	n = pr.serializeControlMonitorInstanceRequest({31, 7, 11, 17, 2}, buf)
	assert(n > 0)
	add_seed(seeds, "control_monitor_instance", buf[:n])
	n = pr.serializeActOnIncidentRequest({31, 7, 11, 1, "ops"}, buf)
	assert(n > 0)
	add_seed(seeds, "act_on_incident", buf[:n])
	n = pr.serializeMonitorDeliveryRequest({31, 7, 1, 6, 0, 0, ""}, buf)
	assert(n > 0)
	add_seed(seeds, "monitor_delivery", buf[:n])

	// Read requests encoded only by clients. Start from zero for optional cursors.
	for item in ([?]struct {
			op:   pr.Opcode,
			name: string,
			size: int,
		}{{.C_GetMonitorState, "get_monitor_state", 14}, {.C_MonitorHistory, "monitor_history", 39}, {.C_QueryMonitorStatus, "query_monitor_status", 33}, {.C_ListOpenIncidents, "list_open_incidents", 15}}) {
		for &b in buf[:item.size] do b = 0
		endian.put_u16(buf, .Big, u16(item.op))
		endian.put_u32(buf[2:], .Big, 31)
		endian.put_u64(buf[6:], .Big, 7)
		if item.op == .C_QueryMonitorStatus do buf[31] = 16
		if item.op == .C_ListOpenIncidents do buf[14] = 16
		add_seed(seeds, item.name, buf[:item.size])
	}
	account := bstr(`{"op":"list","cursor":"9007199254740993"}`)
	endian.put_u16(buf, .Big, u16(pr.Opcode.C_PortalAccount))
	copy(buf[2:], account)
	endian.put_u32(buf[2 + len(account):], .Big, 31)
	add_seed(seeds, "portal_account_list", buf[:6 + len(account)])

	// Tickets: the body is the raw query payload behind a correlation id.
	n = pr.serializeTicketQueryRequest(0x01020304, bstr(`{"ticket":1}`), buf)
	assert(n > 0)
	add_seed(seeds, "query_tickets", buf[:n])
}

build_response_seeds :: proc(seeds: ^[dynamic]Seed, buf: []byte) {
	// The seed task/asset/edge are shared by every record-carrying response so
	// the corpus exercises nested record parsing, not only empty lists.
	seed_task := pr.Task {
		id           = 7,
		conv_id      = 42,
		title        = bstr("Ship response fuzzing"),
		description  = bstr("Exercise the response parsers"),
		status       = .Todo,
		order_index  = 1,
		assignee     = bstr("alice"),
		priority     = 2,
		color        = .Gold,
		created_by   = bstr("alice"),
		created_at   = 1_700_000_000_000_000_000,
		updated_at   = 1_700_000_100_000_000_000,
		external_ref = bstr("NRC-400"),
		project      = bstr("tooling"),
	}
	seed_asset := pr.Asset {
		asset_type       = .Note,
		asset_id         = 11,
		parent_type      = .Task,
		parent_id        = 7,
		owner            = bstr("alice"),
		created_at       = 1_700_000_000_000_000_000,
		updated_at       = 1_700_000_100_000_000_000,
		conv_id          = 42,
		payload_encoding = .Plain,
		payload_raw_len  = 4,
		preview          = bstr(`{"title":"note"}`),
		payload          = bstr("body"),
	}
	seed_edge := pr.Edge {
		edge_id     = 3,
		conv_id     = 42,
		source_type = .Task,
		source_id   = 7,
		target_type = .Asset,
		target_id   = 11,
		relation    = .MemberOf,
		created_at  = 1_700_000_000_000_000_000,
		created_by  = bstr("alice"),
	}

	// Handshake, chat and presence.
	n := pr.serializeServerReady(
		{build_version = bstr("dev-test"), protocol_version = 1, cpu_model = bstr("cpu"), username = bstr("alice"), is_authenticated = true},
		buf,
	)
	assert(n > 0)
	add_seed(seeds, "response_server_ready", buf[:n])

	n = pr.serializeNewMessageEvent(
		{conv_id = 42, seq = 1, author_username = bstr("alice"), timestamp = 1_700_000_000_000_000_000, content_type = .PlainText, content = bstr("hello")},
		buf,
	)
	assert(n > 0)
	add_seed(seeds, "response_new_message", buf[:n])

	n = pr.serializeAckSendMessage({client_req_id = 1, assigned_seq = 2, timestamp = 1_700_000_000_000_000_000}, buf)
	assert(n > 0)
	add_seed(seeds, "response_ack_send_message", buf[:n])

	n = pr.serializeErrorResponse({origin_opcode = .C_CreateTask, error_msg = bstr("nope"), correlation_id = 1}, buf)
	assert(n > 0)
	add_seed(seeds, "response_error", buf[:n])

	n = pr.serializeRoomPresenceUpdate(
		{
			conv_id = 42,
			event_type = .UserListSync,
			sequence = 1,
			username = bstr("alice"),
			is_authenticated = true,
			user_type = .User,
			old_username = bstr(""),
			user_list = [][]byte{bstr("alice"), bstr("bob")},
		},
		buf,
	)
	assert(n > 0)
	add_seed(seeds, "response_room_presence", buf[:n])

	n = pr.serializeStatsResponse({timestamp = 1, server_timestamp = 2, total_threads = 1, connections = 1}, buf)
	assert(n > 0)
	add_seed(seeds, "response_stats", buf[:n])

	n = pr.serializeAuthenticateResponse({success = true, user_id = bstr("u1"), nickname = bstr("alice"), error_msg = bstr("")}, buf)
	assert(n > 0)
	add_seed(seeds, "response_auth", buf[:n])

	// Direct messages use the protocol's write_* helpers instead of serializers.
	pr.write_dm_started(buf, 42, "alice", true, true, true, 1)
	add_seed(seeds, "response_dm_started", buf[:pr.dm_started_size("alice")])
	pr.write_dm_list_header(buf, 1, 1)
	_ = pr.write_dm_entry(buf[pr.dm_list_header_size():], {conv_id = 42, username = "alice", authenticated = true, online = true, last_seen = 123})
	add_seed(seeds, "response_dm_list", buf[:pr.dm_list_header_size() + pr.dm_entry_size("alice")])
	pr.write_dm_error(buf, .User_Not_Found, "bob", "not found", 1)
	add_seed(seeds, "response_dm_error", buf[:pr.dm_error_size("bob", "not found")])
	pr.write_dm_left(buf, 42, 1)
	add_seed(seeds, "response_dm_left", buf[:pr.dm_left_size()])
	pr.write_dm_partner_status(buf, 42, true, "alice", 123)
	add_seed(seeds, "response_dm_partner_status", buf[:pr.dm_partner_status_size("alice")])

	n = pr.serializePongResponse({timestamp = 1, server_timestamp = 2}, buf)
	assert(n > 0)
	add_seed(seeds, "response_pong", buf[:n])

	n = pr.serializeAckUnsubscribeConvs({correlation_id = 1}, buf)
	assert(n > 0)
	add_seed(seeds, "response_ack_unsubscribe", buf[:n])

	n = pr.serializeSubscriptionReady(
		{correlation_id = 1, entries = []pr.SubscriptionReadyEntry{{conv_id = 42, high_water_seq = 10, retention_cutoff_seq = 0}}},
		buf,
	)
	assert(n > 0)
	add_seed(seeds, "response_subscription_ready", buf[:n])

	n = pr.serializeMessagePage(
		{
			conv_id = 42,
			ascending = true,
			has_more = false,
			truncated = false,
			high_water_seq = 10,
			retention_cutoff_seq = 0,
			continuation_cursor = 0,
			correlation_id = 1,
			messages = []pr.MessageRecord {
				{
					conv_id = 42,
					seq = 1,
					author_username = bstr("alice"),
					timestamp = 1_700_000_000_000_000_000,
					content_type = .PlainText,
					content = bstr("hello"),
				},
			},
		},
		buf,
	)
	assert(n > 0)
	add_seed(seeds, "response_message_page", buf[:n])

	// Tasks.
	n = pr.serializeTaskCreated({task = seed_task, correlation_id = 1}, buf)
	assert(n > 0)
	add_seed(seeds, "response_task_created", buf[:n])
	n = pr.serializeTaskUpdated({task = seed_task, correlation_id = 1}, buf)
	assert(n > 0)
	add_seed(seeds, "response_task_updated", buf[:n])
	n = pr.serializeTaskDeleted({task_id = 7, conv_id = 42, correlation_id = 1}, buf)
	assert(n > 0)
	add_seed(seeds, "response_task_deleted", buf[:n])
	n = pr.serializeTaskMoved(
		{
			task_id = 7,
			conv_id = 42,
			status = .Done,
			order_index = 1,
			completed_at = 1_700_000_200_000_000_000,
			completed_by = bstr("alice"),
			correlation_id = 1,
		},
		buf,
	)
	assert(n > 0)
	add_seed(seeds, "response_task_moved", buf[:n])
	n = pr.serializeTaskListResponse({conv_id = 42, success = true, tasks = []pr.Task{seed_task}, error = bstr(""), correlation_id = 1}, buf)
	assert(n > 0)
	add_seed(seeds, "response_task_list", buf[:n])
	n = pr.serializeTaskListPage(
		{
			conv_id = 42,
			success = true,
			tasks = []pr.Task{seed_task},
			has_more = false,
			next_cursor_sort_at = 0,
			next_cursor_task_id = 0,
			total_count = 1,
			error = bstr(""),
			correlation_id = 1,
		},
		buf,
	)
	assert(n > 0)
	add_seed(seeds, "response_task_list_page", buf[:n])
	n = pr.serializeTaskFull({conv_id = 42, success = true, has_task = true, task = seed_task, error = bstr(""), correlation_id = 1}, buf)
	assert(n > 0)
	add_seed(seeds, "response_task_full", buf[:n])
	n = pr.serializeTaskSliceList(
		{
			conv_id = 42,
			success = true,
			slices = []pr.TaskSlice{{name = bstr("tooling"), slice_id = 11, owner = bstr("alice")}},
			has_more = false,
			next_cursor_closed = false,
			next_cursor_sort_at = 0,
			next_cursor_slice_id = 0,
			total_count = 1,
			assigned_tasks = 1,
			unassigned_tasks = 0,
			error = bstr(""),
			correlation_id = 1,
		},
		buf,
	)
	assert(n > 0)
	add_seed(seeds, "response_task_slice_list", buf[:n])

	// Assets.
	n = pr.serializeAssetCreatedMessage({asset = seed_asset, correlation_id = 1}, buf)
	assert(n > 0)
	add_seed(seeds, "response_asset_created", buf[:n])
	n = pr.serializeAssetUpdatedMessage({asset = seed_asset, correlation_id = 1}, buf)
	assert(n > 0)
	add_seed(seeds, "response_asset_updated", buf[:n])
	n = pr.serializeAssetDeletedMessage({conv_id = 42, asset_id = 11, correlation_id = 1}, buf)
	assert(n > 0)
	add_seed(seeds, "response_asset_deleted", buf[:n])
	n = pr.serializeAssetFullMessage({asset = seed_asset, correlation_id = 1}, buf)
	assert(n > 0)
	add_seed(seeds, "response_asset_full", buf[:n])
	n = pr.serializeAssetListMessage({conv_id = 42, assets = []pr.Asset{seed_asset}, full_content = true, correlation_id = 1}, buf)
	assert(n > 0)
	add_seed(seeds, "response_asset_list", buf[:n])
	n = pr.serializeAssetListPageMessage(
		{
			conv_id = 42,
			assets = []pr.Asset{seed_asset},
			full_content = true,
			has_more = false,
			next_cursor_updated_at = 0,
			next_cursor_asset_id = 0,
			total_count = 1,
			correlation_id = 1,
		},
		buf,
	)
	assert(n > 0)
	add_seed(seeds, "response_asset_list_page", buf[:n])
	n = pr.serializeNoteProjectListMessage({conv_id = 42, projects = []string{"tooling"}, correlation_id = 1}, buf)
	assert(n > 0)
	add_seed(seeds, "response_note_projects", buf[:n])
	n = pr.serializeNoteTagListMessage({conv_id = 42, tags = []string{"fuzzing"}, correlation_id = 1}, buf)
	assert(n > 0)
	add_seed(seeds, "response_note_tags", buf[:n])

	// Edges.
	n = pr.serializeEdgeCreatedMessage({edge = seed_edge, correlation_id = 1}, buf)
	assert(n > 0)
	add_seed(seeds, "response_edge_created", buf[:n])
	n = pr.serializeEdgeDeletedMessage({conv_id = 42, edge_id = 3, correlation_id = 1}, buf)
	assert(n > 0)
	add_seed(seeds, "response_edge_deleted", buf[:n])
	n = pr.serializeEdgeListMessage({conv_id = 42, target_type = .Task, target_id = 7, edges = []pr.Edge{seed_edge}, correlation_id = 1}, buf)
	assert(n > 0)
	add_seed(seeds, "response_edge_list", buf[:n])
	n = pr.serializeAllEdgeListMessage({conv_id = 42, edges = []pr.Edge{seed_edge}, correlation_id = 1}, buf)
	assert(n > 0)
	add_seed(seeds, "response_all_edge_list", buf[:n])
	n = pr.serializeAllEdgeListPageMessage(
		{conv_id = 42, has_more = false, next_edge_id = 0, total_count = 1, edges = []pr.Edge{seed_edge}, correlation_id = 1},
		buf,
	)
	assert(n > 0)
	add_seed(seeds, "response_all_edge_list_page", buf[:n])

	// Graph queries.
	n = pr.serializeGraphQueryResult(
		{
			conv_id = 42,
			start_type = .Task,
			start_id = 7,
			truncated = false,
			nodes = []pr.GraphQueryNode{{target_type = .Task, target_id = 7, depth = 0}},
			edges = []pr.Edge{seed_edge},
			correlation_id = 1,
		},
		buf,
	)
	assert(n > 0)
	add_seed(seeds, "response_graph_query", buf[:n])
	n = pr.serializeGraphShortestPathResult(
		{
			conv_id = 42,
			from_type = .Task,
			from_id = 7,
			to_type = .Asset,
			to_id = 11,
			found = true,
			path_length = 1,
			nodes = []pr.GraphPathNode{{target_type = .Task, target_id = 7}, {target_type = .Asset, target_id = 11}},
			edges = []pr.Edge{seed_edge},
			correlation_id = 1,
		},
		buf,
	)
	assert(n > 0)
	add_seed(seeds, "response_graph_shortest_path", buf[:n])
	n = pr.serializeGraphDegreeResult(
		{conv_id = 42, entries = []pr.GraphDegreeEntry{{target_type = .Task, target_id = 7, degree = 1}}, correlation_id = 1},
		buf,
	)
	assert(n > 0)
	add_seed(seeds, "response_graph_degree", buf[:n])
	n = pr.serializeGraphCommonNeighborsResult(
		{
			conv_id = 42,
			a_type = .Task,
			a_id = 7,
			b_type = .Task,
			b_id = 9,
			nodes = []pr.GraphPathNode{{target_type = .Task, target_id = 7}},
			edges = []pr.Edge{seed_edge},
			correlation_id = 1,
		},
		buf,
	)
	assert(n > 0)
	add_seed(seeds, "response_graph_common_neighbors", buf[:n])
}

build_seeds :: proc() -> []Seed {
	seeds: [dynamic]Seed
	buf := make([]byte, MAX_SEED_BYTES, context.allocator)
	defer delete(buf, context.allocator)

	build_task_and_asset_seeds(&seeds, buf)
	build_message_seeds(&seeds, buf)
	build_transaction_seeds(&seeds, buf)
	build_request_seeds(&seeds, buf)
	build_response_seeds(&seeds, buf)

	return seeds[:]
}

// write_seeds regenerates the committed corpus. Every seed must parse without
// error, so a protocol change that invalidates the corpus fails here.
write_seeds :: proc(dir: string) -> bool {
	// An already existing directory is fine; only writing a seed can fail.
	os.make_directory(dir)
	seeds := build_seeds()
	defer {
		for seed in seeds do delete(seed.bytes, context.allocator)
		delete(seeds, context.allocator)
	}
	ok := true
	for seed in seeds {
		if err := exercise_message(seed.bytes); err != nil {
			fmt.eprintf("seed %q does not parse: %v\n", seed.name, err)
			ok = false
			continue
		}
		path := fmt.aprintf("%s/%s.bin", dir, seed.name)
		if err := os.write_entire_file_from_bytes(path, seed.bytes); err != nil {
			fmt.eprintln("write", path, os.error_string(err))
			ok = false
		}
		delete(path)
	}
	if ok do fmt.printf("wrote %d seeds to %s\n", len(seeds), dir)
	return ok
}

// seed_dir_from_args reports whether the caller asked to regenerate the corpus
// instead of fuzzing.
seed_dir_from_args :: proc(args: []string) -> (string, bool) {
	for arg in args {
		if strings.has_prefix(arg, SEED_DIR_FLAG) {
			return arg[len(SEED_DIR_FLAG):], true
		}
	}
	return "", false
}
