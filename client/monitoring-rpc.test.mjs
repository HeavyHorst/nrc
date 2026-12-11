import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';
import NRCFrames from './protocol-js/frames.js';
import NRCWorkspaceRequests from './protocol-js/workspace-requests.js';

test('workspace monitor filters do not depend on the representation of zero', () => {
  const encode = id => Buffer.from(NRCWorkspaceRequests.encodeMonitorStatus(id, null, false, 'healthy', 'disk', 7));
  assert.deepEqual(encode(0n), encode('0'));
});

test('incident cursor integers cannot wrap to a different valid request', () => {
  const encode = (at, id) => NRCWorkspaceRequests.encodeIncidents({cursor_opened_at: at, cursor_id: id}, 16, 7);
  assert.throws(() => encode(1n << 64n | 1n, 1n), RangeError);
  assert.throws(() => encode(1n, 1n << 64n | 1n), RangeError);
  assert.throws(() => encode(1n, -1n), RangeError);
});

test('open incident paging registers each retry correlation and ignores late pages', async () => {
  const packets = [];
  const window = { NRCWorkspaceRequests };
  vm.runInNewContext(readFileSync(new URL('./monitoring.js', import.meta.url), 'utf8'), {
    window, NRCFrames, serverReady: true, ws: {readyState: 1}, WebSocket: {OPEN: 1},
    getRpcCorrelationId: () => packets.length + 1, setTimeout, clearTimeout,
    sendPacket: (buffer, retryId) => packets.push({view: new DataView(buffer), retryId}),
  });
  const api = window.NRCMonitoring;
  const read = api.readOpenIncidents();
  const cursor = '9007199254740993';
  function reply(id, more, rows) {
    const data = new TextEncoder().encode(JSON.stringify({version: 1, cursor_id: cursor, has_more: more, rows}));
    const view = new DataView(new ArrayBuffer(data.length + 6));
    view.setUint16(0, 181); view.setUint32(2, id); new Uint8Array(view.buffer, 6).set(data);
    api.handlePage(view);
  }
  const first = packets[0];
  assert.equal(first.view.getUint32(2), first.retryId);
  assert.equal(first.view.getBigUint64(6), 0n);
  reply(first.retryId, true, [{id: cursor, preview: 'first'}]);
  await new Promise(resolve => setImmediate(resolve));
  const second = packets[1];
  assert.equal(second.view.getUint32(2), second.retryId);
  assert.notEqual(first.retryId, second.retryId);
  assert.equal(second.view.getBigUint64(6), BigInt(cursor));
  reply(first.retryId, false, [{id: '3', preview: 'late'}]);
  reply(second.retryId, false, []);
  const {assets} = await read;
  assert.equal(assets.length, 1);
  assert.equal(assets[0].assetId, BigInt(cursor));
});
