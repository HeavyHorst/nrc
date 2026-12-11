package main

import pr "../../../protocol"
import fuzz "../../protocol_fuzz"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"

// Only called for accepted frames. Read a field from the production parser's
// result, never from the raw frame. All three clients report exact strings
// (including decimal integers) so JS Number cannot round the comparison.
project :: proc(b: []byte, slice_trailers: bool) -> pr.ProtocolParseError {
	arena: virtual.Arena
	assert(virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	attachments: [pr.MAX_ATTACHMENTS_PER_TASK]pr.Attachment
	tasks: [2]pr.Task
	edges: [2]pr.Edge
	dms: [2]pr.DMEntry
	nodes: [2]pr.GraphQueryNode
	path: [2]pr.GraphPathNode
	degrees: [2]pr.GraphDegreeEntry
	v: string
	#partial switch pr.get_opcode(b) {
	case .S_ServerReady:
		r := pr.parseServerReadyMessage(b) or_return; v = string(r.build_version)
	case .S_NewMessage:
		r := pr.parseNewMessageEventMessage(b) or_return; v = string(r.content)
	case .S_AckSendMessage:
		r := pr.parseAckSendMessageMessage(b) or_return; v = fmt.aprint(r.assigned_seq)
	case .S_ErrorResponse:
		r := pr.parseErrorResponseMessage(b) or_return; v = string(r.error_msg)
	case .S_RoomPresenceUpdate:
		r := pr.parseRoomPresenceUpdateMessage(b, context.allocator) or_return; v = string(r.user_list[1])
	case .S_StatsResponse:
		r := pr.parseStatsResponseMessage(b) or_return; v = fmt.aprint(r.connections)
	case .S_AuthResponse:
		r := pr.parseAuthenticateResponseMessage(b) or_return; v = string(r.nickname)
	case .S_DMStarted:
		r := pr.parseDMStartedMessage(b) or_return; v = r.username
	case .S_DMList:
		r := pr.parseDMListMessage(b, dms[:]) or_return; v = r.entries[0].username
	case .S_DMError:
		r := pr.parseDMErrorMessage(b) or_return; v = r.message
	case .S_DMLeft:
		r := pr.parseDMLeftMessage(b) or_return; v = fmt.aprint(r.conv_id)
	case .S_DMPartnerStatus:
		r := pr.parseDMPartnerStatusMessage(b) or_return; v = fmt.aprint(r.last_seen)
	case .S_Pong:
		r := pr.parsePongResponseMessage(b) or_return; v = fmt.aprint(r.timestamp)
	case .S_AckUnsubscribeConvs:
		r := pr.parseAckUnsubscribeConvsMessage(b) or_return; v = fmt.aprint(r.correlation_id)
	case .S_TaskCreated:
		r := pr.parseTaskCreated(b, attachments[:]) or_return; v = string(r.task.title)
	case .S_TaskUpdated:
		r := pr.parseTaskUpdated(b, attachments[:]) or_return; v = string(r.task.description)
	case .S_TaskDeleted:
		r := pr.parseTaskDeleted(b) or_return; v = fmt.aprint(r.task_id)
	case .S_TaskMoved:
		r := pr.parseTaskMoved(b) or_return; v = string(r.completed_by)
	case .S_TaskListResponse:
		r := pr.parseTaskListResponse(b, tasks[:], attachments[:]) or_return; v = string(r.tasks[0].title)
	case .S_TaskListPage:
		r := pr.parseTaskListPage(b, tasks[:], attachments[:]) or_return; v = string(r.tasks[0].project)
	case .S_TaskFull:
		r := pr.parseTaskFull(b, attachments[:]) or_return; v = string(r.task.project)
	case .S_TaskSliceList:
		r := pr.parseTaskSliceList(b, context.allocator) or_return
		if slice_trailers {
			values := make([dynamic]string)
			append(&values, fmt.aprint(r.correlation_id))
			for s in r.slices {
				reviews := r.include_reviews ? fmt.aprint(s.reviews) : "absent"
				group := r.include_groups ? fmt.aprint(s.group_id) : "absent"
				append(&values, string(s.name), reviews, group)
			}
			encoded, err := json.marshal(values[:]); assert(err == nil)
			fmt.println(string(encoded))
			return nil
		}
		v = string(r.slices[0].name)
	case .S_AssetCreated:
		r := pr.parseAssetCreatedMessage(b, attachments[:]) or_return; v = string(r.asset.owner)
	case .S_AssetUpdated:
		r := pr.parseAssetUpdatedMessage(b, attachments[:]) or_return; v = string(r.asset.owner)
	case .S_AssetDeleted:
		r := pr.parseAssetDeletedMessage(b) or_return; v = fmt.aprint(r.asset_id)
	case .S_AssetFull:
		r := pr.parseAssetFullMessage(b, attachments[:]) or_return; v = string(r.asset.owner)
	case .S_AssetList:
		r := pr.parseAssetListMessage(b, context.allocator, attachments[:]) or_return; v = string(r.assets[0].owner)
	case .S_AssetListPage:
		r := pr.parseAssetListPageMessage(b, context.allocator, attachments[:]) or_return; v = string(r.assets[0].owner)
	case .S_NoteProjectList:
		r := pr.parseNoteProjectListMessage(b, context.allocator) or_return; v = r.projects[0]
	case .S_NoteTagList:
		r := pr.parseNoteTagListMessage(b, context.allocator) or_return; v = r.tags[0]
	case .S_EdgeCreated:
		r := pr.parseEdgeCreatedMessage(b) or_return; v = string(r.edge.created_by)
	case .S_EdgeDeleted:
		r := pr.parseEdgeDeletedMessage(b) or_return; v = fmt.aprint(r.edge_id)
	case .S_EdgeList:
		r := pr.parseEdgeListMessage(b, edges[:]) or_return; v = string(r.edges[0].created_by)
	case .S_AllEdgeList:
		r := pr.parseAllEdgeListMessage(b, edges[:]) or_return; v = string(r.edges[0].created_by)
	case .S_AllEdgeListPage:
		r := pr.parseAllEdgeListPageMessage(b, edges[:]) or_return; v = string(r.edges[0].created_by)
	case .S_GraphQueryResult:
		r := pr.parseGraphQueryResult(b, nodes[:], edges[:]) or_return; v = string(r.edges[0].created_by)
	case .S_GraphShortestPathResult:
		r := pr.parseGraphShortestPathResult(b, path[:], edges[:]) or_return; v = string(r.edges[0].created_by)
	case .S_GraphCommonNeighborsResult:
		r := pr.parseGraphCommonNeighborsResult(b, path[:], edges[:]) or_return; v = string(r.edges[0].created_by)
	case .S_GraphDegreeResult:
		r := pr.parseGraphDegreeResult(b, degrees[:]) or_return; v = fmt.aprint(r.entries[0].degree)
	case .S_SubscriptionReady:
		r := pr.parseSubscriptionReady(b[2:]) or_return; v = fmt.aprint(r.entries[0].high_water_seq)
	case .S_MessagePage:
		r := pr.parseMessagePage(b[2:]) or_return; v = string(r.messages[0].content)
	case:
		return .InvalidOpcode
	}
	encoded, err := json.marshal(v)
	assert(err == nil)
	fmt.println(string(encoded))
	return nil
}

main :: proc() {
	paths := os.args[1:]
	slice_trailers := len(paths) > 0 && paths[0] == "--slice-trailers"
	if slice_trailers do paths = paths[1:]
	for path in paths {
		frame, err := os.read_entire_file(path, context.allocator)
		assert(err == nil)
		if fuzz.exercise_response(frame) == nil {
			assert(project(frame, slice_trailers) == nil)
		} else {
			fmt.println("null")
		}
		delete(frame)
	}
}
