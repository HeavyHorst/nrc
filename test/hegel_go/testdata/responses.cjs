const fs = require('node:fs');
const {frames, retained} = require('../../../protocol-js');

for (const {path, field} of JSON.parse(fs.readFileSync(0, 'utf8'))) {
  const b = fs.readFileSync(path);
  let decoded;
  try {
    decoded = frames.decodeServerFrame(new DataView(b.buffer, b.byteOffset, b.length));
  } catch (e) {
    if (!(e instanceof frames.ProtocolError || e instanceof retained.ProtocolError)) throw e;
    console.log('null');
    continue;
  }
  if (!decoded) { console.log('"unsupported"'); continue; }
  if (field === 'slice-trailers') {
    const values = [String(decoded.correlationId)];
    for (const row of decoded.slices) values.push(row.name, String(row.reviews ?? 'absent'), String(row.groupId ?? 'absent'));
    console.log(JSON.stringify(values));
    continue;
  }
  const value = field.split('.').reduce((v, k) => v[k], decoded);
  if (value === undefined) throw Error(`missing ${field} in ${decoded.kind}`);
  console.log(JSON.stringify([decoded.opcode, decoded.kind, String(value)]));
}
