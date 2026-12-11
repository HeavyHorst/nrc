const {readFileSync} = require('node:fs');
const {frames} = require('../../../protocol-js');

// BigInts are emitted as exact JSON integer tokens, never passed through Number.
function row(...fields) {
  console.log('[' + fields.map(x => typeof x === 'bigint' ? String(x) : JSON.stringify(x)).join(',') + ']');
}

for (const path of process.argv.slice(2)) {
  const b = readFileSync(path);
  let p;
  try { p = frames.decodeServerFrame(new DataView(b.buffer, b.byteOffset, b.byteLength)); }
  catch (e) {
    if (!(e instanceof frames.ProtocolError)) throw e;
    console.log('null');
    continue;
  }
  if (p?.kind !== 'task_page') throw Error('wrong dispatch');
  row(p.convId, p.success, p.tasks.length, p.hasMore, p.nextCursorSortAt, p.nextCursorTaskId, p.totalCount, p.error, p.correlationId);
  for (const t of p.tasks) {
    row(t.id,t.convId,t.title,t.description,t.status,t.orderIndex,t.assignee,t.priority,t.color,t.createdBy,t.createdAt,t.updatedAt,t.externalRef,t.dueAt,t.blockedBy,t.completedAt,t.completedBy,t.project,t.attachments.length);
    for (const a of t.attachments) row(a.fileId,a.filename,a.size,a.mimeType,a.uploadedAt);
  }
}
