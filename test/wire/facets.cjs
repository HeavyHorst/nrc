const assert = require('node:assert/strict');
const frame = require('./frame.js');

for (const [i, [opcode, kind]] of [
  [139, 'task_projects'], [165, 'task_assignees'], [171, 'slice_owners'],
  [172, 'ticket_assignees'], [173, 'calendar_people'],
].entries()) {
  assert.deepEqual(frame(opcode), {
    opcode, kind, convId: 9007199254741009n, values: [`Größe/${i}`, 'Z'],
    hasMore: i % 2 === 0, correlationId: 0xef010203 + i,
  });
}
