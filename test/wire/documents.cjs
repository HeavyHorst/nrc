const assert = require('node:assert/strict');
const readFrame = require('./frame.js');

const id = '9007199254740993';
function page(opcode, kind) {
  const decoded = readFrame(opcode);
  assert.equal(decoded.kind, kind);
  assert.equal(decoded.correlationId, 0x91ab23cd);
  return decoded.page;
}

const history = page(168, 'history_page');
assert.equal(history.nextBefore, '0');
assert.equal(history.events.length, 1);
const event = history.events[0];
assert.equal(event.id, '1');
assert.equal(event.timestamp, '678');
assert.equal(event.actorId, 'alice');
assert.equal(event.actorName, 'Alice');
assert.equal(event.entityType, 'task');
assert.equal(event.entityId, id);
assert.equal(event.action, 'updated');
assert.deepEqual(event.fields, ['title', 'priority']);

const chronicle = page(180, 'chronicle');
assert.equal(chronicle.status, 'ok');
assert.equal(chronicle.more, true);
assert.equal(chronicle.cursor, id);
assert.equal(chronicle.entries.length, 1);
assert.equal(chronicle.entries[0].generation, id);
assert.equal(chronicle.entries[0].summary, 'Updated café');
assert.equal(chronicle.entries[0].source_available, true);

const review = page(182, 'review');
assert.equal(review.status, 'ok');
assert.equal(review.form_id, id);
assert.equal(review.revision, '17');
assert.equal(review.form.title, 'Release checks');
assert.deepEqual(review.form.points, [{ id: '4', question: 'Ready?', instruction: '', expected: 'Yes' }]);

// These successful responses do not all carry a complete form.
const { frames } = require('../../protocol-js');
for (const body of [
  { status: 'ok', form_id: id },
  { status: 'ok', form: { title: 'Invitation' } },
  { ...review, form: { ...review.form, points: [{ ...review.form.points[0], question: String.raw`A\u0000` }] } },
]) {
  const wire = Buffer.concat([Buffer.from([0, 182, 0, 0, 0, 1]), Buffer.from(JSON.stringify(body))]);
  assert.deepEqual(frames.decodeServerFrame(new DataView(wire.buffer, wire.byteOffset, wire.length)).page, body);
}

const project = page(185, 'customer_project');
assert.equal(project.status, 'ok');
assert.deepEqual(project.projects, [{ id, company_id: '42', title: 'Cutover', open_count: 3, active_count: 2, done_count: 1 }]);
