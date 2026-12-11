const {workspace} = require('../../../protocol-js');
const inputs = JSON.parse(require('node:fs').readFileSync(0, 'utf8'));
for (const [correlation, at, id, limit, priority] of inputs) {
  const cursor = {cursor_opened_at: at, cursor_id: id, cursor_priority: priority};
  try { console.log(Buffer.from(workspace.encodeIncidents(cursor, limit, correlation)).toString('hex')); }
  catch (e) { if (!(e instanceof RangeError)) throw e; console.log('invalid'); }
}
