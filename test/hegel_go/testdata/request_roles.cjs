// Receives semantic inputs only, never the Go producer's bytes. IDs cross the
// process boundary as decimal strings to avoid rounding through Number.
const { Opcode: op, chat, retained, tasks, assets, graph, workspace, transactions, frames: codec } = require('../../../protocol-js');
const { id, other, corr: c, text: s, limit: n, revision, ids } = JSON.parse(process.argv[2]);
const a = BigInt(id), b = BigInt(other), v = BigInt(revision), room = 0n;
const data = new TextEncoder().encode(s), dm = a | (1n << 63n);
const mid = Buffer.alloc(16); mid.writeBigUInt64BE(a); mid.writeBigUInt64BE(b, 8);
const frames = new Map();
function add(code, bytes) {
  if (frames.has(code)) throw new Error(`duplicate opcode ${code}`);
  frames.set(code, Buffer.from(bytes).toString('hex'));
}
add(1, chat.encodeLegacyMessage(a, c, 1, data));
add(2, chat.encodeLegacySubscribe([a, b]));
add(3, chat.encodeUnsubscribe([a, b], c));
add(16, chat.encodeStartDM(s, c));
add(17, chat.encodeListDMs(c));
add(18, chat.encodeLeaveDM(dm, c));
add(19, chat.encodePing(v));
add(20, tasks.encodeCreateTask(room, s, 'desc', 1, 0, '', 0n, [], 0, c, 'project'));
add(21, tasks.encodeUpdateTask(room, a, s, 'desc', 1, 'owner', 2, 0, '', v, b, [], 'project', c));
add(22, tasks.encodeDeleteTask(room, a, c));
add(81, codec.encodeOperation(tasks.encodeDeleteTask(room, a, c), mid));
add(23, tasks.encodeMoveTask(room, a, 1, c));
add(24, tasks.encodeGetTasks(room, c));
add(25, tasks.encodeListTasksPaged(room, 1, n, true, v, b, c));
add(26, tasks.encodeGetTask(room, a, c));
add(27, transactions.createSliceTask(transactions.prepareSliceTask(s, 'desc', b), c));
add(28, tasks.encodeTaskQuery({ statusMask: 1, sort: 'priority', blocked: null, overdueBefore: v, assignee: s, project: null }, null, c));
add(29, tasks.encodeListTaskProjects(c));
add(30, assets.encodeCreateAsset(room, 5, 1, a, 'preview', 0, data.length, data, [], c));
add(31, assets.encodeUpdateAsset(room, a, 'preview', 0, data.length, data, [], c));
add(32, assets.encodeDeleteAsset(room, a, c));
add(33, assets.encodeGetAsset(room, a, c));
add(34, assets.encodeListAssets(room, 5, true, c));
add(35, assets.encodeListAssetsPaged(room, 5, true, n, v, a, c));
add(36, assets.encodeListAssetsPagedByProject(s, room, 5, false, n, v, a, c));
add(37, assets.encodeListNoteProjects(room, c));
add(38, assets.encodeListAssetsPagedByTag(s, room, 5, true, n, v, b, c));
add(39, assets.encodeListNoteTags(room, c));
add(40, graph.createEdge(room, 2, a, 1, b, 1, c));
add(41, graph.deleteEdge(room, a, c));
add(42, graph.listEdges(room, 2, a, c));
add(43, graph.listAllEdges(room, c));
add(44, graph.graphQuery(room, 2, a, 2, 1, 0, 0, c));
add(45, graph.shortestPath(room, 2, a, 1, b, 1, 2, 3, 1, c));
add(46, graph.degreeQuery(room, n, 2, 1, c));
add(47, graph.commonNeighbors(room, 2, a, 1, b, 1, 0, c));
add(48, retained.encodeSendMessage(op.C_SendMessageV2, a, mid, c, 1, data));
add(49, retained.encodeSubscribe(op.C_SubscribeConvsV2, [a, b], c));
add(50, retained.encodeRangeRequest(op.C_ListMessagesBefore, a, b, n, c));
add(51, retained.encodeRangeRequest(op.C_ReplayMessagesAfter, a, b, n, c));
add(53, graph.listAllEdgesPaged(room, n, b, c));
add(54, graph.listEdgesPaged(room, 1, a, n, b, c));
add(55, assets.encodeCustomerPage(room, assets.encodeCustomerSearchText(s), {limit:n, afterId:b, includeArchived:true}, c));
add(56, graph.listSlices(room, n, c, null, {owner:s, project:'project'}, false));
add(57, tasks.encodeListTaskAssignees(c));
add(58, workspace.encodeCalendar({start:v, end:v+1n}, s, 'project', null, c));
add(59, workspace.encodeOverview(c));
add(60, tasks.encodeGetTasksByIds(ids.map(BigInt), c));
add(61, assets.encodeGetAssetsByIds(ids.map(BigInt), false, c));
add(62, workspace.encodeHistory(1, a, b, n, c));
add(63, assets.encodeTicketPage(assets.encodeTicketQueryText({limit:n}), c));
add(64, tasks.encodeListTaskDependents(a, b, c));
add(65, assets.encodePersonList(op.C_ListSliceOwners, c));
add(66, assets.encodePersonList(op.C_ListTicketAssignees, c));
add(67, assets.encodePersonList(op.C_ListCalendarPeople, c));
add(70, workspace.encodeIncidentAction(a, v, 1, s, c));
add(73, workspace.encodeMonitorStatus(a, null, true, 'all', '', c));
add(74, workspace.encodeChronicle({op:'status'}, c));
add(76, workspace.encodeOpenIncidents(b, n, c));
add(77, workspace.encodeReview({op:'get', form_id:id}, c));
add(80, workspace.encodeCustomerProject({op:'task_update', project_id:id, task_id:other, if_revision:revision, title:s}, c));
const groupedSlice = graph.listSlices(room, n, c,
  {closed:true, sortAt:-v, sliceId:a | (1n << 63n)}, {owner:s, project:'project', group:BigInt(n)}, true);
const taskCreates = ['', 'project'].map(project => Buffer.from(
  tasks.encodeCreateTask(room, s, 'desc', 1, 0, '', 0n, [], 0, c, project, mid)).toString('hex'));
const packet = code => Uint8Array.from(Buffer.from(frames.get(code), 'hex')).buffer;
const guarded = {};
for (const code of [21, 22, 23, 31, 32]) {
  guarded[code] = Buffer.from(codec.encodeOperation(packet(code), mid, v + 1n)).toString('hex');
}
const assert = require('node:assert/strict');
for (const code of [20, 27, 30, 40, 41, 81]) {
  const inner = packet(code);
  assert.throws(() => codec.encodeOperation(inner, mid, v), `guarded opcode ${code}`);
}
for (const guard of [0n, -1n, 1n << 63n, 1]) {
  assert.throws(() => codec.encodeOperation(packet(22), mid, guard), `invalid guard ${guard}`);
}
process.stdout.write(JSON.stringify({frames:Object.fromEntries(frames), groupedSlice:Buffer.from(groupedSlice).toString('hex'), taskCreates, guarded}));
