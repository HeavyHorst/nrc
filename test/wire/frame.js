const assert = require('node:assert/strict');
const { readFileSync, writeFileSync } = require('node:fs');
const { join } = require('node:path');
const { decodeServerFrame } = require('../../protocol-js/frames.js');

// Each verifier runs in its own Node process. Only acknowledge its decoded
// frames after all its field assertions have passed.
const dir = process.env.NRC_WIRE_DIR;
const decoded = new Set();
process.on('exit', code => {
  if (code === 0) for (const op of decoded) writeFileSync(join(dir, `${op}.js.checked`), '');
});
module.exports = opcode => {
  const data = readFileSync(join(dir, `${opcode}.bin`));
  const frame = decodeServerFrame(new DataView(data.buffer, data.byteOffset, data.byteLength));
  assert.equal(frame.opcode, opcode);
  decoded.add(opcode);
  return frame;
};
