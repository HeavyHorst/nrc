package pilot_test

import p "github.com/heavyhorst/nrc/protocol-go"

// Each entry identifies one field independently of either client decoder.
// Binary strings are found by their length-prefixed seed value. Numeric fields
// are addressed from the start of the frame (including the opcode).
type responseField struct {
	literal       string
	json          bool
	offset, width int
}

func str(s string) responseField          { return responseField{literal: s} }
func doc(s string) responseField          { return responseField{literal: s, json: true} }
func num(offset, width int) responseField { return responseField{offset: offset, width: width} }

type responseModel struct {
	decode                 func([]byte) (any, error)
	kind, goField, jsField string
	field                  responseField
}

func model[T any](decode func([]byte) (T, error), kind, goField, jsField string, field responseField) responseModel {
	return responseModel{func(b []byte) (any, error) { return decode(b) }, kind, goField, jsField, field}
}

var responseModels = map[uint16]responseModel{
	100: model(p.ParseServerReady, "server_ready", "BuildVersion", "buildVersion", str("dev-test")),
	102: model(p.DecodeChatMessage, "new_message", "Content", "content", str("hello")),
	103: model(p.DecodeAckSendMessage, "ack_send_message", "AssignedSeq", "assignedSeq", num(6, 8)),
	104: model(p.DecodeErrorResponse, "error_response", "ErrorMessage", "errorMsg", str("nope")),
	109: model(p.DecodePresenceUpdate, "room_presence", "Users.1.Username", "userList.1.username", str("bob")),
	110: model(p.DecodeStatsResponse, "", "Connections", "", num(26, 4)),
	111: model(p.DecodeAuthResponse, "", "Nickname", "", str("alice")),
	121: model(p.DecodeDMStarted, "dm_started", "Username", "username", str("alice")),
	122: model(p.DecodeDMList, "dm_list", "Entries.0.Username", "entries.0.username", str("alice")),
	123: model(p.DecodeDMError, "dm_error", "Message", "message", str("not found")),
	124: model(p.DecodeDMLeft, "dm_left", "ConvID", "convId", num(2, 8)),
	125: model(p.DecodeDMPartnerStatus, "dm_partner_status", "LastSeen", "lastSeen", num(18, 8)),
	126: model(p.DecodePongResponse, "pong", "Timestamp", "timestamp", num(2, 8)),
	127: model(p.DecodeAckUnsubscribeConvs, "ack_unsubscribe", "CorrelationID", "correlationId", num(2, 4)),
	130: model(p.DecodeTaskCreated, "task_created", "Task.Title", "task.title", str("Ship response fuzzing")),
	131: model(p.DecodeTaskUpdated, "task_updated", "Task.Description", "task.description", str("Exercise the response parsers")),
	132: model(p.DecodeTaskDeleted, "task_deleted", "TaskID", "taskId", num(2, 8)),
	133: model(p.DecodeTaskMoved, "task_moved", "CompletedBy", "completedBy", str("alice")),
	134: model(p.DecodeTaskListResponse, "task_list", "Tasks.0.Title", "tasks.0.title", str("Ship response fuzzing")),
	135: model(p.DecodeTaskListPage, "task_page", "Tasks.0.Project", "tasks.0.project", str("tooling")),
	136: model(p.DecodeTaskFull, "task_full", "Task.Project", "task.project", str("tooling")),
	137: model(p.DecodeTransactionResult, "transaction_result", "Results.0.EntityID", "operations.0.entityId", num(14, 8)),
	138: model(p.DecodeTaskQueryPage, "task_query_page", "Tasks.0.Title", "tasks.0.title", str("Gate")),
	139: model(p.DecodeTaskProjects, "task_projects", "Projects.0", "values.0", str("Größe/0")),
	140: model(p.DecodeAssetCreated, "asset_created", "Asset.Owner", "asset.owner", str("alice")),
	141: model(p.DecodeAssetUpdated, "asset_updated", "Asset.Owner", "asset.owner", str("alice")),
	142: model(p.DecodeAssetDeleted, "asset_deleted", "AssetID", "assetId", num(10, 8)),
	143: model(p.DecodeAssetFullResponse, "asset_full", "Asset.Owner", "asset.owner", str("alice")),
	144: model(p.DecodeAssetListResponse, "asset_list", "Assets.0.Owner", "assets.0.owner", str("alice")),
	145: model(p.DecodeAssetListPage, "asset_page", "Assets.0.Owner", "assets.0.owner", str("alice")),
	146: model(p.DecodeNoteProjectList, "note_projects", "Projects.0", "values.0", str("tooling")),
	147: model(p.DecodeNoteTagList, "note_tags", "Tags.0", "values.0", str("fuzzing")),
	150: model(p.DecodeEdgeCreated, "edge_created", "Edge.CreatedBy", "edge.createdBy", str("alice")),
	151: model(p.DecodeEdgeDeleted, "edge_deleted", "EdgeID", "edgeId", num(10, 8)),
	152: model(p.DecodeEdgeListResponse, "edge_list", "Edges.0.CreatedBy", "edges.0.createdBy", str("alice")),
	153: model(p.DecodeAllEdgeListResponse, "all_edge_list", "Edges.0.CreatedBy", "edges.0.createdBy", str("alice")),
	154: model(p.DecodeGraphQueryResult, "graph_query", "Edges.0.CreatedBy", "edges.0.createdBy", str("alice")),
	155: model(p.DecodeGraphShortestPathResult, "graph_path", "Edges.0.CreatedBy", "edges.0.createdBy", str("alice")),
	156: model(p.DecodeGraphDegreeResult, "graph_degree", "Entries.0.Degree", "entries.0.degree", num(22, 2)),
	157: model(p.DecodeGraphCommonNeighborsResult, "graph_common", "Edges.0.CreatedBy", "edges.0.createdBy", str("alice")),
	158: model(p.DecodeSubscriptionReady, "subscription_ready", "Entries.0.HighWaterSeq", "value.entries.0.highWaterSeq", num(16, 8)),
	159: model(p.DecodeMessagePage, "message_page", "Messages.0.Content", "value.messages.0.content", str("hello")),
	160: model(p.DecodeGraphRankResult, "", "ConvID", "", num(2, 8)),
	161: model(p.DecodeAllEdgeListPage, "all_edge_page", "Edges.0.CreatedBy", "edges.0.createdBy", str("alice")),
	162: model(p.DecodeEdgeListPage, "edge_page", "Edges.1.CreatedBy", "edges.1.createdBy", str("Helen")),
	163: model(p.DecodeCustomerSearchPage, "customer_search_page", "Assets.0.Owner", "assets.0.owner", str("Mae")),
	164: model(p.DecodeTaskSliceList, "task_slice_list", "Slices.0.Name", "slices.0.name", str("tooling")),
	165: model(p.DecodeTaskAssignees, "task_assignees", "Values.0", "values.0", str("Größe/1")),
	166: model(p.DecodeCalendarPage, "calendar_page", "Rows.1.Title", "rows.1.title", str("Review")),
	167: model(p.DecodeWorkspaceOverview, "workspace_overview", "ConvID", "convId", num(2, 8)),
	168: model(p.DecodeHistoryPage, "history_page", "Events.0.ActorName", "page.events.0.actorName", doc("Alice")),
	169: model(p.DecodeTicketPage, "ticket_page", "Assets.1.Owner", "assets.1.owner", str("Joe")),
	170: model(p.DecodeTaskDependentsPage, "task_dependents_page", "Tasks.1.Description", "tasks.1.description", str("second")),
	171: model(p.DecodeSliceOwners, "slice_owners", "Values.0", "values.0", str("Größe/2")),
	172: model(p.DecodeTicketAssignees, "ticket_assignees", "Values.0", "values.0", str("Größe/3")),
	173: model(p.DecodeCalendarPeople, "calendar_people", "Values.0", "values.0", str("Größe/4")),
	174: model(p.DecodeMonitorRunApplied, "", "Sequence", "", num(14, 8)),
	175: model(p.DecodeMonitorInstanceControlled, "", "InstanceID", "", num(14, 8)),
	176: model(p.DecodeIncidentActionApplied, "incident_action_applied", "IncidentID", "id", num(6, 8)),
	177: model(p.DecodeMonitorDeliveryResult, "", "CorrelationID", "", num(2, 4)),
	178: model(p.DecodeMonitorState, "", "Sequence", "", num(22, 8)),
	179: model(p.DecodeMonitorStatusPage, "monitor_status", "Rows.0.Identity", "page.rows.0.identity", doc("host=c")),
	180: model(p.DecodeChronicleResponse, "chronicle", "Entries.0.Summary", "page.entries.0.summary", doc("Updated café")),
	181: model(p.DecodeOpenIncidentPage, "open_incidents", "CorrelationID", "correlationId", num(2, 4)),
	182: model(p.DecodeReviewResponse, "review", "Form.Points.0.Question", "page.form.points.0.question", doc("Ready?")),
	183: model(p.DecodePortalAccountResponse, "", "Accounts.0.Name", "", doc("Alice")),
	184: model(p.DecodeIncidentPage, "incident_page", "Rows.0.Payload", "page.rows.0.payload", doc("host=c")),
	185: model(p.DecodeCustomerProjectResponse, "customer_project", "Projects.0.Title", "page.projects.0.title", doc("Cutover")),
	186: model(p.DecodeOperationReplay, "operation_replay", "EntityID", "entityId", num(4, 8)),
}
