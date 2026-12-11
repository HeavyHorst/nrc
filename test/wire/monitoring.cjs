const assert = require('node:assert/strict');
const readFrame = require('./frame.js');

function decode(opcode, kind, correlationId) {
  const frame = readFrame(opcode);
  assert.deepEqual([frame.kind, frame.correlationId], [kind, correlationId]);
  return frame;
}

const ack = decode(176, 'incident_action_applied', 44);
assert.deepEqual([ack.id, ack.revision, ack.replayed], [2n, 106n, false]);

const status = decode(179, 'monitor_status', 45).page;
assert.match(status.at, /^[1-9]\d*$/);
assert.deepEqual([status.monitor_id, status.config_revision, status.cursor_id, status.cursor_rank, status.has_more, status.rows.length],
  ['1', '100', '3', 0, true, 1]);
const row = status.rows[0];
assert.deepEqual([row.id, row.identity, row.status, row.value, row.incident_open, row.incident_id, row.acknowledged_by, row.acknowledged_at],
  ['3', 'host=c', 'firing', 7.25, true, '2', 'alice', '106']);

for (const [opcode, kind, correlation, cursor] of [[181, 'open_incidents', 46, '3'], [184, 'incident_page', 47, '2']]) {
  const page = decode(opcode, kind, correlation).page;
  assert.deepEqual([page.cursor_id, page.has_more, page.rows.length, page.rows[0].id], [cursor, false, 1, '2']);
  const incident = JSON.parse(page.rows[0].preview);
  assert.deepEqual([incident.monitor_id, incident.instance_id, incident.status, incident.opened_at, incident.acknowledged_by, incident.acknowledged_at],
    ['1', '3', 'firing', '102', 'alice', '106']);
  if (opcode === 184) assert.deepEqual([page.cursor_opened_at, page.cursor_priority, page.rows[0].payload], ['102', 1, 'host=c']);
}
