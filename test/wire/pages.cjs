const assert = require('node:assert/strict');
const frame = require('./frame.js');

assert.deepEqual(frame(186), {
  opcode: 186, kind: 'operation_replay', originOpcode: 41,
  entityId: 0xf123456789abcdefn, correlationId: 0x89abcdef,
});

const query = frame(138);
const dependents = frame(170);
for (const page of [query, dependents]) {
  assert.equal(page.success, true);
  assert.equal(page.convId, 0x0102030405060708n);
  assert.deepEqual(page.tasks.map(t => [t.id, t.title, t.blockedBy]),
    [[103n, 'Gate', 71n], [218n, 'Verify café', 71n]]);
}
assert.deepEqual([query.kind, query.hasMore, query.totalCount, query.nextCursorNumber,
  query.nextCursorTaskId, query.nextCursorText, query.correlationId],
  ['task_query_page', true, 913, -1543n, 218n, 'Verify café', 0xa0123402]);
assert.deepEqual([dependents.kind, dependents.taskId, dependents.nextTaskId, dependents.hasMore, dependents.correlationId],
  ['task_dependents_page', 71n, 218n, false, 0xa0123403]);

const overview = frame(167);
assert.deepEqual([overview.kind, overview.sampledAt, overview.assignedTasks, overview.unassignedTasks,
  overview.openSlices, overview.statusCounts, overview.sizeBuckets, overview.blockedBuckets, overview.ageBuckets, overview.correlationId],
  ['workspace_overview', 12345678901n, 721, 311, 54, [101, 204, 309, 418], [13, 11, 9, 7, 14], [15, 16, 23], [10, 8, 12, 18, 6], 0xa0123405]);

const tickets = frame(169);
assert.deepEqual([tickets.kind, tickets.correlationId, tickets.page.has_more, tickets.page.total_count, tickets.page.cursor],
  ['ticket_page', 0xa0123408, true, 17, { id: '933', number: '-37', text: 'café' }]);
