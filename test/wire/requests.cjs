const { writeFileSync } = require('node:fs');
const { join } = require('node:path');
const assert = require('node:assert/strict');
const { tasks, assets, workspace, frames: codec } = require('../../protocol-js');

const id = new Uint8Array(16);
id[15] = 1;
const packet = new ArrayBuffer(131072 - 18 + 1);
const header = new DataView(packet);
header.setUint16(0, 22);
assert.throws(() => codec.encodeOperation(packet, id), codec.ProtocolError);
assert.equal(codec.encodeOperation(packet.slice(0, -1), id).byteLength, 131072);
for (const invalid of [new Uint8Array(16), id.slice(1), new Uint8Array(17).fill(1)]) {
  assert.throws(() => codec.encodeOperation(packet.slice(0, 22), invalid), codec.ProtocolError);
}
for (const op of [20, 21, 22, 23, 24, 27, 28, 30, 31, 32, 33, 40, 41, 42, 81, 186, 65535]) {
  header.setUint16(0, op);
  const encode = () => codec.encodeOperation(packet.slice(0, 22), id);
  if ([21, 22, 23, 27, 30, 31, 32, 40, 41].includes(op)) assert.doesNotThrow(encode);
  else assert.throws(encode, codec.ProtocolError);
}

for (const encode of [ids => tasks.encodeGetTasksByIds(ids, 1), ids => assets.encodeGetAssetsByIds(ids, false, 1)]) {
  for (const count of [0, 64]) {
    const view = new DataView(encode(Array(count).fill(7n)));
    assert.equal(view.byteLength, 17 + 8 * count);
    assert.equal(view.getUint16(15), count);
  }
  assert.throws(() => encode(Array(65).fill(7n)), RangeError);
}

const frames = [
  [57, tasks.encodeListTaskAssignees(0x87654321)],
  [62, workspace.encodeHistory(2, 9007199254740995n, 774n, 37, 0xfedc0102)],
  [73, workspace.encodeMonitorStatus(0n, null, false, 'healthy', 'disk', 7)],
  [76, workspace.encodeOpenIncidents(9007199254740999n, 13, 0xdead1234)],
  [79, workspace.encodeIncidents({cursor_id: '18446744073709551614', cursor_opened_at: '9123', cursor_priority: 1}, 7, 0xbabe3456)],
];
for (const [opcode, frame] of frames) writeFileSync(join(process.env.NRC_WIRE_DIR, `request-${opcode}.bin`), Buffer.from(frame));
