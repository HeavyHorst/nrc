import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import vm from "node:vm";
import NRCAssetWire from "./protocol-js/asset-requests.js";
import NRCGraphRequests from './protocol-js/graph-requests.js';

const enc = new TextEncoder();
const quiet = { log() {}, warn() {}, error() {} };

function customEvent() {
  return class CustomEvent { constructor(type, init = {}) { this.type = type; this.detail = init.detail; } };
}

function load(file) {
  const packets = [];
  let correlation = 100;
  const window = { zstdCodec: null, NRCAssetWire, NRCGraphRequests };
  window.NRCAssets = { generateCorrelationId: () => ++correlation };
  const context = vm.createContext({
    window, console: quiet, TextEncoder, TextDecoder, Uint8Array, ArrayBuffer, DataView, BigInt,
    WebSocket: { OPEN: 1 }, ws: { readyState: 1 }, serverReady: true, currentRoomId: 1n,
    currentWorkspaceId: 'test', myNickname: 'alice',
    sendPacket: packet => packets.push(packet), updateAgendaDisplay() {}, logMessage() {},
    CustomEvent: customEvent(), document: { dispatchEvent() {}, addEventListener() {}, removeEventListener() {} },
    Opcode: {
      C_CreateAsset: 30, C_UpdateAsset: 31, C_DeleteAsset: 32, C_GetAsset: 33,
      C_ListAssets: 34, C_ListAssetsPaged: 35, C_CreateEdge: 40, C_DeleteEdge: 41,
      C_ListEdges: 42, C_ListAllEdges: 43, C_GraphQuery: 44, C_GraphShortestPath: 45,
      C_GraphDegree: 46, C_GraphCommonNeighbors: 47, C_ListAllEdgesPaged: 53,
      C_ListEdgesPaged: 54, C_SearchCustomers: 55, C_GetAssetsByIDs: 61,
      C_QueryTickets: 63,
    },
  });
  vm.runInContext(fs.readFileSync(new URL("protocol-js/protocol.js", import.meta.url), "utf8"), context, { filename: "protocol-js/protocol.js" });
  vm.runInContext(fs.readFileSync(new URL("protocol-js/frames.js", import.meta.url), "utf8"), context, { filename: "protocol-js/frames.js" });
  vm.runInContext(fs.readFileSync(new URL(file, import.meta.url), "utf8"), context, { filename: file });
  return { api: file === "assets.js" ? window.NRCAssets : window.NRCEdges, packets, context };
}

test("newer asset headers invalidate old payloads instead of blessing them with a new version", () => {
  const { context } = load("assets.js");
  vm.runInContext(`
    storeAsset({ convId: 1n, assetId: 9n, updatedAt: 10n, payload: "old" });
    storeAsset({ convId: 1n, assetId: 9n, updatedAt: 11n, payload: null });
  `, context);
  assert.equal(vm.runInContext("roomAssets.get(1n).get(9n).payload", context), null);
  vm.runInContext(`
    storeAsset({ convId: 1n, assetId: 9n, updatedAt: 11n, payload: "" });
    storeAsset({ convId: 1n, assetId: 9n, updatedAt: 11n, payload: null });
  `, context);
  assert.equal(vm.runInContext("roomAssets.get(1n).get(9n).payload", context), "");
});

function writer() {
  const parts = [];
  return {
    u8: n => parts.push(Uint8Array.of(n)),
    u16(n) { const b = new Uint8Array(2); new DataView(b.buffer).setUint16(0, n); parts.push(b); },
    u32(n) { const b = new Uint8Array(4); new DataView(b.buffer).setUint32(0, n); parts.push(b); },
    u64(n) { const b = new Uint8Array(8); new DataView(b.buffer).setBigUint64(0, BigInt(n)); parts.push(b); },
    i64(n) { const b = new Uint8Array(8); new DataView(b.buffer).setBigInt64(0, BigInt(n)); parts.push(b); },
    text(s) { const b = enc.encode(s); this.u16(b.length); parts.push(b); },
    bytes(b) { parts.push(b); },
    done() { const n = parts.reduce((v, p) => v + p.length, 0); const out = new Uint8Array(n); let o = 0; for (const p of parts) { out.set(p, o); o += p.length; } return new DataView(out.buffer); },
  };
}

function assetBytes({ type = 8, id, room = 0n, preview = `asset-${id}`, updated = id }, includeAttachments = true) {
  const w = writer(); w.u16(type); w.u64(id); w.u16(0); w.u64(0); w.text("owner");
  w.i64(1); w.i64(updated); w.u64(room); w.u8(0); w.u32(0); w.text(preview);
  if (includeAttachments) w.u16(0);
  return new Uint8Array(w.done().buffer);
}

test('large ticket read snapshots are chunked, acknowledged and rebuilt after reconnect', async () => {
  const f = load('assets.js');
  const read = Object.fromEntries(Array.from({ length: 3000 }, (_, i) => [String(9007199254740993n + BigInt(i)), '9007199254749999']));
  assert.ok(enc.encode(JSON.stringify(read)).length > 65532);
  const received = {};
  let snapshot = 0, uploads = 0, queries = 0;
  f.context.sendPacket = buffer => {
    const view = new DataView(buffer), correlation = view.getUint32(2);
    assert.ok(buffer.byteLength <= 65538);
    const query = JSON.parse(new TextDecoder().decode(new Uint8Array(buffer, 6)));
    if (query.mode === 'read') {
      uploads++;
      if (query.read_start) { for (const key of Object.keys(received)) delete received[key]; snapshot = 0; }
      Object.assign(received, query.read);
      if (query.read_end) snapshot = query.read_snapshot;
    } else {
      queries++;
      assert.equal(query.read_snapshot, snapshot);
      assert.deepEqual(received, read);
      assert.equal(query.read, undefined);
    }
    const metadata = enc.encode(JSON.stringify({ activity: [], total_count: 0, has_more: false, cursor: {} }));
    const w = writer(); w.u16(169); w.u32(correlation); w.u32(metadata.length); w.bytes(metadata); w.u16(0); w.u8(0);
    f.api.handleTicketPage(w.done());
  };
  await f.api.requestTicketPage({ read, status: 'closed', sort: 'activity' });
  assert.equal(uploads, 6);
  await f.api.requestTicketPage({ read, mode: 'attention' });
  assert.equal(uploads, 6, 'same connection snapshot is reused');
  f.api.invalidateTicketReadSnapshot();
  await f.api.requestTicketPage({ read, mode: 'attention' });
  assert.equal(uploads, 12, 'closing a ticket revalidates even an unchanged set of markers');
  f.context.ws = { readyState: 1 };
  await f.api.requestTicketPage({ read, status: 'open' });
  assert.equal(uploads, 18, 'a replacement connection cannot reuse the previous server snapshot');
  assert.equal(queries, 4);
});

function assetPage(correlation, assets, { room = 0n, more = false, cursorTime = 0n, cursorId = 0n } = {}) {
  const w = writer(); w.u16(145); w.u64(room); w.u8(0); w.u8(more ? 1 : 0); w.i64(cursorTime);
  w.u64(cursorId); w.u32(assets.length); w.u16(assets.length); w.u32(correlation);
  for (const a of assets) w.bytes(assetBytes({ room, ...a })); return w.done();
}

function fullAsset(opcode, correlation, asset, deleted = false) {
  const w = writer(); w.u16(opcode);
  if (deleted) { w.u64(asset.room ?? 0n); w.u64(asset.id); w.u32(correlation); return w.done(); }
  const payload = asset.payload ?? asset.preview ?? `asset-${asset.id}`;
  w.bytes(assetBytes(asset, false)); w.text(payload); w.u16(0); w.u32(correlation);
  return w.done();
}

function edgeBytes({ id, room = 0n, sourceType = 1, sourceId, targetType = 1, targetId }) {
  const w = writer(); w.u64(id); w.u64(room); w.u16(sourceType); w.u64(sourceId); w.u16(targetType);
  w.u64(targetId); w.u16(1); w.i64(1); w.text("owner"); return new Uint8Array(w.done().buffer);
}

test("ID batches merge streamed subsets, coalesce overlaps and retain unrelated cache records", async () => {
  const f = load("assets.js");
  const high = 9007199254740999n;
  f.api.handleAssetListPage(assetPage(0, [{ id: 99n }]));
  const first = f.api.requestAssetsByIds(0n, [high, 2n, high, 3n]);
  const overlap = f.api.requestAssetsByIds(0n, [2n, high]);
  assert.equal(f.packets.length, 1);
  const wire = new DataView(f.packets[0]);
  assert.equal(wire.getUint16(0), 61);
  assert.equal(wire.getUint16(15), 3);
  assert.equal(wire.getBigUint64(17), high);
  const cid = wire.getUint32(10);
  let finished = false;
  first.then(() => { finished = true; });
  f.api.handleAssetListPage(assetPage(cid, [{ id: 2n }], { more: true }));
  await Promise.resolve();
  assert.equal(finished, false, "intermediate chunk must not complete the read");
  f.api.handleAssetListPage(assetPage(cid, [{ id: high }]));
  assert.equal((await first).map(a => a.assetId).join(","), `${high},2`);
  assert.equal((await overlap).map(a => a.assetId).join(","), `2,${high}`);
  assert.equal(f.api.roomAssets.get(0n).has(99n), true);
  await f.api.requestAssetsByIds(0n, [high, 99n]);
  assert.equal(f.packets.length, 1, "warm previews cause no requests");
  const full = f.api.requestAssetsByIds(0n, [high], { fullContent: true });
  assert.equal(f.packets.length, 2, "preview cache does not satisfy a full read");
  assert.equal(new DataView(f.packets[1]).getUint8(14), 1);
  f.api.handleAssetErrorResponse(61, new DataView(f.packets[1]).getUint32(10), "unavailable");
  await assert.rejects(full, error => error.message === "unavailable");
});

test("ID batches bound requests at 64 and release pending reads on disconnect for retry", async () => {
  const f = load("assets.js");
  const ids = Array.from({ length: 65 }, (_, i) => BigInt(i + 1));
  const pending = f.api.requestAssetsByIds(0n, ids);
  assert.equal(f.packets.length, 2);
  assert.equal(new DataView(f.packets[0]).getUint16(15), 64);
  assert.equal(new DataView(f.packets[1]).getUint16(15), 1);
  f.api.clearPendingAssetRpc();
  await assert.rejects(pending);
  const retry = f.api.requestAssetsByIds(0n, [1n]);
  assert.equal(f.packets.length, 3);
  f.api.handleAssetListPage(assetPage(new DataView(f.packets[2]).getUint32(10), []));
  assert.equal((await retry).length, 0);
});

test("a batch joining an exact read omits its missing target rather than failing the set", async () => {
  const f = load("assets.js");
  let exactFailed = false;
  f.api.requestAsset(0n, 42n, { onError: () => { exactFailed = true; } });
  const batch = f.api.requestAssetsByIds(0n, [42n, 43n]);
  assert.equal(f.packets.length, 2, "the in-flight exact ID is not requested again");
  f.api.handleAssetErrorResponse(33, new DataView(f.packets[0]).getUint32(18), "Asset not found");
  f.api.handleAssetListPage(assetPage(new DataView(f.packets[1]).getUint32(10), [{ id: 43n }]));
  assert.equal(exactFailed, true, "the single read retains its not-found error");
  assert.equal((await batch).map(asset => asset.assetId).join(","), "43");
});

test("slice ID batches bypass legacy previews and a late legacy GET cannot replace the stored preview", async () => {
  const f = load("assets.js");
  const v1 = { type: 11, id: 42n, payload: "", preview: '{"version":1,"name":"One"}' };
  const v2 = { ...v1, preview: '{"version":2,"name":"One","group_id":"7"}' };
  const reply = (packet, asset) => {
    const request = new DataView(packet);
    if (request.getUint16(0) === 33) {
      assert.equal(request.byteLength, 22, "pre-group servers require the original GET length");
      f.api.handleAssetFull(fullAsset(143, request.getUint32(18), asset));
    } else {
      assert.equal(request.getUint16(0), 61);
      assert.equal(request.getUint8(14), 1);
      const w = writer(); w.u16(145); w.u64(0); w.u8(1); w.u8(0);
      w.i64(0); w.u64(0); w.u32(1); w.u16(1); w.u32(request.getUint32(10));
      w.bytes(new Uint8Array(fullAsset(143, 0, asset).buffer).slice(2, -4));
      f.api.handleAssetListPage(w.done());
    }
  };
  f.api.requestAsset(0n, 42n, { force: true });
  const joining = f.api.requestAssetsByIds(0n, [42n], { fullContent: true });
  reply(f.packets[0], v1);
  const cached = f.api.requestAssetsByIds(0n, [42n], { fullContent: true });
  f.api.requestAsset(0n, 42n, { force: true });
  assert.equal(f.packets.length, 2, "the ID batch is shared despite the cached legacy preview");
  await Promise.resolve();
  reply(f.packets[1], v2);
  assert.equal((await joining)[0].preview, v2.preview);
  assert.equal((await cached)[0].preview, v2.preview);
  f.api.sendGetAsset(0n, 42n);
  reply(f.packets[2], v1);
  assert.equal((await f.api.requestAssetsByIds(0n, [42n], { fullContent: true }))[0].preview, v2.preview);
  assert.equal(f.packets.length, 3, "late legacy read did not invalidate the canonical cache");

  f.context.ws = { readyState: 1 };
  const rolledBack = new Promise((resolve, reject) => f.api.requestAsset(0n, 42n, {
    storedPreview: true, force: true, onSuccess: ({ asset }) => resolve(asset), onError: reject,
  }));
  reply(f.packets[3], v1);
  assert.equal((await rolledBack).preview, v1.preview, "the same batch request accepts a pre-group server response");
});

test("full ID batches reject undecodable bodies for bulk and exact readers, ignoring late chunks", async () => {
  const f = load("assets.js");
  const page = (cid, preview, more = false) => {
    const w = writer(); w.u16(145); w.u64(0); w.u8(1); w.u8(more ? 1 : 0);
    w.i64(0); w.u64(0); w.u32(1); w.u16(1); w.u32(cid);
    const full = fullAsset(143, 0, { id: 42n, preview });
    w.bytes(new Uint8Array(full.buffer).slice(2, -4));
    return w.done();
  };
  const batch = f.api.requestAssetsByIds(0n, [42n], { fullContent: true });
  const exact = new Promise((resolve, reject) => f.api.requestAsset(0n, 42n, {
    onSuccess: resolve, onError: reject,
  }));
  const failures = [batch, exact].map(p => assert.rejects(p, e => e.message === "Failed to decode asset payload"));
  const cid = new DataView(f.packets[0]).getUint32(10);
  // The plain body has nonzero wire length but advertises raw length zero.
  f.api.handleAssetListPage(page(cid, "invalid", true));
  await Promise.all(failures);
  assert.equal(f.api.roomAssets.get(0n).has(42n), false);
  const retry = f.api.requestAssetsByIds(0n, [42n], { fullContent: true });
  assert.equal(f.packets.length, 2, "failure releases the ID for a new request");
  f.api.handleAssetListPage(page(cid, ""));
  assert.equal(f.api.roomAssets.get(0n).has(42n), false, "late chunks cannot cache a failed read");
  f.api.handleAssetListPage(page(new DataView(f.packets[1]).getUint32(10), ""));
  assert.equal((await retry)[0].payload, "", "empty bodies are valid full content");
});

test("offline bulk reads reject without joining queued exact reads, which still retry on reconnect", async () => {
  const f = load("assets.js");
  f.api.handleAssetListPage(assetPage(0, [{ id: 99n }]));
  vm.runInContext("serverReady = false", f.context);
  let exactResult;
  f.api.requestAsset(0n, 42n, { onSuccess: detail => { exactResult = detail.asset; } });
  const batch = f.api.requestAssetsByIds(0n, [42n, 43n]);
  await Promise.race([
    assert.rejects(batch, e => e.message === "Asset transport unavailable"),
    new Promise((_, reject) => setTimeout(() => reject(new Error("offline batch hung")), 100)),
  ]);
  f.api.clearPendingAssetRpc();
  assert.equal((await f.api.requestAssetsByIds(0n, [99n]))[0].assetId, 99n);
  assert.equal(f.packets.length, 0);
  vm.runInContext("serverReady = true", f.context);
  f.api.retryPendingAssetRequests();
  assert.equal(f.packets.length, 1, "queued exact read survives; bulk adds no reconnect requests");
  f.api.handleAssetFull(fullAsset(143, new DataView(f.packets[0]).getUint32(18), { id: 42n, preview: "" }));
  assert.equal(exactResult.assetId, 42n);
  assert.equal((await f.api.requestAssetsByIds(0n, [42n]))[0].assetId, 42n);
});

function edgePage(correlation, edges, { room = 0n, more = false, next = 0n } = {}) {
  const w = writer(); w.u16(161); w.u64(room); w.u8(more ? 1 : 0); w.u64(next); w.u32(edges.length);
  w.u16(edges.length); w.u32(correlation); for (const e of edges) w.bytes(edgeBytes({ room, ...e })); return w.done();
}

function edgeEvent(opcode, correlation, edge, deleted = false) {
  const w = writer(); w.u16(opcode);
  if (deleted) { w.u64(edge.room ?? 0n); w.u64(edge.id); w.u32(correlation); }
  else { w.bytes(edgeBytes(edge)); w.u32(correlation); }
  return w.done();
}

function scopedEdges(correlation, endpoint, edges, room = 0n) {
  const w = writer(); w.u16(152); w.u64(room); w.u16(endpoint.type); w.u64(endpoint.id); w.u16(edges.length);
  for (const e of edges) w.bytes(edgeBytes({ room, ...e })); w.u32(correlation); return w.done();
}

function assetCorrelation(packet) { const v = new DataView(packet); return v.getUint8(15) ? v.getUint32(32) : v.getUint32(16); }
function edgeCorrelation(packet) { return new DataView(packet).getUint32(20); }

function incidentPage(correlation, edges, { more = false, next = 0n } = {}) {
  const w = writer(); w.u16(162); w.u64(0); w.u16(1); w.u64(10); w.u8(more ? 1 : 0);
  w.u64(next); w.u32(3); w.u16(edges.length); w.u32(correlation);
  for (const e of edges) w.bytes(edgeBytes(e)); return w.done();
}

test("incident pages prune only covered endpoint IDs and preserve live changes", async () => {
  const f = load("edges.js");
  const stale = { id: 1n, sourceId: 10n, targetId: 20n };
  const future = { id: 9n, sourceId: 30n, targetId: 10n };
  const unrelated = { id: 2n, sourceId: 40n, targetId: 50n };
  for (const e of [stale, future, unrelated]) f.api.handleEdgeCreated(edgeEvent(150, 0, e));
  let promise = f.api.requestEdgePage(7n, 1, 10n);
  const packet = new DataView(f.packets.at(-1));
  assert.equal(packet.byteLength, 34); assert.equal(packet.getUint16(0), 54);
  assert.equal(packet.getBigUint64(12), 10n); assert.equal(packet.getBigUint64(22), 0n);
  f.api.handleEdgeListPage(incidentPage(packet.getUint32(30), [{ id: 4n, sourceId: 10n, targetId: 60n }], { more: true, next: 4n }));
  const first = await promise;
  assert.equal(f.api.getEdgesForRoom(0n).map(e => e.edgeId).sort().join(","), "2,4,9");
  assert.equal(f.packets.length, 1, "a short page does not automatically drain");
  promise = f.api.requestEdgePage(7n, 1, 10n, { session: first.session });
  f.api.handleEdgeDeleted(edgeEvent(151, 0, future, true));
  f.api.handleEdgeCreated(edgeEvent(150, 0, { id: 11n, sourceId: 10n, targetId: 80n }));
  f.api.handleEdgeListPage(incidentPage(new DataView(f.packets.at(-1)).getUint32(30), [future]));
  assert.equal((await promise).edges.length, 0, 'a removed edge must not escape to the caller');
  assert.equal(f.api.getEdgesForRoom(0n).map(e => e.edgeId).sort().join(","), "11,2,4");
});

test("uncached edge deletion still invalidates listeners and paged reads reject correlated errors", async () => {
  const f = load("edges.js");
  const events = [];
  f.api.addEdgeChangeListener((detail, kind, correlationId) => events.push([detail.convId, detail.edgeId, kind, correlationId]));
  f.api.handleEdgeDeleted(edgeEvent(151, 0, { id: 123n }, true));
  assert.deepEqual(events, [[0n, 123n, "deleted", 0]], "listeners can distinguish broadcasts from local acknowledgements");
  const p = f.api.requestEdgePage(7n, 1, 10n);
  f.api.handleEdgeErrorResponse(54, new DataView(f.packets.at(-1)).getUint32(30), "denied");
  await assert.rejects(p, /denied/);
  const assets = load("assets.js");
  const search = assets.api.requestCustomerPage(7n);
  assets.api.handleAssetErrorResponse(55, new DataView(assets.packets.at(-1)).getUint32(23), "denied");
  await assert.rejects(search, /denied/);
});

test("customer search wire uses UTF-8 bytes and stale results do not populate caches", async () => {
  const f = load("assets.js");
  let cancelled = false;
  const promise = f.api.requestCustomerPage(7n, { query: "Müller", afterId: 99n, includeArchived: true, isCancelled: () => cancelled });
  const packet = new DataView(f.packets.at(-1));
  assert.equal(packet.byteLength, 34); assert.equal(packet.getUint16(0), 55);
  assert.equal(packet.getBigUint64(12), 99n); assert.equal(packet.getUint8(20), 1);
  assert.equal(packet.getUint16(21), 7);
  const w = writer(); w.u16(163); w.u64(0); w.u8(0); w.u64(101); w.u32(1); w.u16(1); w.u32(packet.getUint32(30));
  w.bytes(assetBytes({ id: 101n }));
  cancelled = true;
  f.api.handleCustomerSearchPage(w.done());
  await assert.rejects(promise, /cancelled/);
  assert.equal(f.api.roomAssets.get(0n)?.size ?? 0, 0);
  await assert.rejects(f.api.requestCustomerPage(7n, { query: "ü".repeat(129) }), /256/);
  const disconnected = f.api.requestCustomerPage(7n);
  f.api.clearPendingAssetRpc();
  await assert.rejects(disconnected, /Connection closed/);
});

test("asset paging follows hasMore on short pages and accumulates customer 8/9/10 caches", async () => {
  const f = load("assets.js");
  for (const type of [8, 9, 10]) {
    const promise = f.api.requestAllAssets(7n, type, { limit: 50 });
    assert.equal(new DataView(f.packets.at(-1)).getUint16(10), type);
    f.api.handleAssetListPage(assetPage(assetCorrelation(f.packets.at(-1)), [{ type, id: BigInt(type * 10) }], { more: true, cursorTime: 2n, cursorId: BigInt(type * 10) }));
    assert.equal(f.packets.length, (type - 7) * 2, "short page with hasMore must send another request");
    f.api.handleAssetListPage(assetPage(assetCorrelation(f.packets.at(-1)), [{ type, id: BigInt(type * 10 + 1) }]));
    assert.equal((await promise).assets.map(a => a.assetId).join(","), `${type * 10},${type * 10 + 1}`);
  }
  assert.equal(f.api.roomAssets.get(0n).size, 6);
});

test("note pages cannot replace a live revision or restore a deleted note", () => {
  for (const method of ['sendListAssetsPaged', 'sendListAssetsPagedByProject', 'sendListAssetsPagedByTag']) {
    for (const pageFirst of [false, true]) {
      const { api } = load('assets.js');
      const old = { type: 5, id: 9n, updated: 1n, preview: 'old' };
      const next = { ...old, preview: 'edited', payload: '', updated: 2n };
      let result;
      const args = method === 'sendListAssetsPaged' ? [] : ['release'];
      const id = api[method](0n, 5, ...args, false, 50, null, null, { onSuccess: detail => result = detail.assets });
      const page = () => api.handleAssetListPage(assetPage(id, [old, { ...old, id: 10n }]));
      const live = () => {
        api.handleAssetUpdated(fullAsset(141, 0, next));
        api.handleAssetDeleted(fullAsset(142, 0, { id: 10n }, true));
      };
      for (const deliver of pageFirst ? [page, live] : [live, page]) deliver();
      const cache = api.roomAssets.get(0n);
      assert.equal(cache.get(9n).payload, '');
      assert.equal(cache.get(9n).preview, 'edited');
      assert.equal(cache.has(10n), false);
      if (!pageFirst) { assert.equal(result.length, 1); assert.equal(result[0], cache.get(9n)); }
    }
  }
});

test("exact, list and streamed asset reads do not return a concurrently deleted record", async () => {
  for (const path of ['exact', 'list', 'batch']) {
    const { api, packets } = load('assets.js');
    const row = { type: 5, id: 8n, payload: '' };
    let answer, reply;
    if (path === 'batch') {
      answer = api.requestAssetsByIds(0n, [8n, 9n]);
      const id = new DataView(packets[0]).getUint32(10);
      api.handleAssetListPage(assetPage(id, [row], { more: true }));
      reply = () => api.handleAssetListPage(assetPage(id, [{ ...row, id: 9n }]));
    } else if (path === 'exact') {
      const id = api.sendGetAsset(0n, 8n, { onError: error => answer = error.message });
      reply = () => api.handleAssetFull(fullAsset(143, id, row));
    } else {
      const id = api.sendListAssets(0n, 5, false, { onSuccess: page => answer = page.assets });
      const w = writer(); w.u16(144); w.u64(0n); w.u8(0); w.u16(1); w.u32(id); w.bytes(assetBytes(row));
      reply = () => api.handleAssetList(w.done());
    }
    api.handleAssetDeleted(fullAsset(142, 0, row, true));
    reply();
    assert.ok(!api.roomAssets.get(0n)?.has(8n));
    if (path === 'exact') assert.equal(answer, 'Asset not found');
    else assert.equal((await answer).map(asset => asset.assetId).join(','), path === 'batch' ? '9' : '');
  }
});

test("reconnect invalidates descendants and both edge indexes only after offline reads", async () => {
  const { api: assets, packets } = load('assets.js');
  const { api: edges } = load('edges.js');
  const room = new Map([[1n, { parentType: 0 }], [2n, { parentType: 1 }], [3n, { parentType: 2 }]]);
  assets.roomAssets.set(0n, room);
  edges.handleEdgeCreated(edgeEvent(150, 0, { id: 4n, sourceId: 1n, targetId: 3n }));
  assets.clearPendingAssetRpc();
  edges.clearPendingEdgeRpc();
  assert.equal(room.size, 3);
  assert.equal(edges.getEdgesForRoom(0n).length, 1);
  const refresh = assets.refreshChildAssets();
  edges.resetEdgeCache();
  assert.deepEqual([...room.keys()], [1n]);
  assert.equal(edges.roomEdges.size, 0);
  assert.equal(edges.roomEdgesByEntity.size, 0);
  assets.handleAssetListPage(assetPage(new DataView(packets[0]).getUint32(10), [{ id: 3n }]));
  await refresh;
  assert.deepEqual([...room.keys()], [1n, 3n]);
});

test("late asset mutations and unsolicited reads respect deletion until disconnect", () => {
  const { api } = load('assets.js');
  const row = { type: 5, id: 8n, updated: 2n, payload: '' };
  api.handleAssetUpdated(fullAsset(141, 0, { ...row, updated: 3n }));
  api.handleAssetUpdated(fullAsset(141, 0, row));
  assert.equal(api.roomAssets.get(0n).get(8n).updatedAt, 3n);
  api.handleAssetDeleted(fullAsset(142, 0, row, true));
  api.handleAssetCreated(fullAsset(140, 0, row));
  api.handleAssetFull(fullAsset(143, 0, row));
  assert.equal(api.roomAssets.get(0n).has(8n), false);
  api.clearPendingAssetRpc();
  api.handleAssetCreated(fullAsset(140, 0, row));
  assert.equal(api.roomAssets.get(0n).has(8n), true);
});

test("a delayed create acknowledges the current note once and a missing replay clears links", () => {
  const { api, context, packets } = load('assets.js');
  const created = [], removed = [];
  context.window.NRCDBRetry = { operation: packet => packet };
  context.window.NRCEdges = { removeAssetLinks: (room, id) => removed.push([room, id]) };
  context.document.dispatchEvent = e => {
    if (e.type === 'nrc:asset-created') created.push([e.detail.correlationId, e.detail.asset.updatedAt]);
  };
  const row = { type: 5, id: 8n, updated: 2n, payload: '' };
  const cid = api.sendCreateAsset(0n, 5, 0, 0n, 'note', 'body');
  api.handleAssetUpdated(fullAsset(141, 0, { ...row, updated: 3n }));
  for (let i = 0; i < 2; i++) api.handleAssetCreated(fullAsset(140, cid, row));
  assert.deepEqual(created, [[cid, 3n]]);
  const retry = api.sendCreateAsset(0n, 5, 0, 0n, 'note', 'body');
  api.handleAssetReplay({ originOpcode: 30, entityId: 8n, correlationId: retry });
  api.handleAssetErrorResponse(33, new DataView(packets.at(-1)).getUint32(18), 'Asset not found');
  assert.deepEqual(removed, [[0n, 8n]]);
  assert.equal(api.roomAssets.get(0n).has(8n), false);
});

test("a full read cannot deliver a newer header as a complete asset", async () => {
  for (const batch of [false, true]) {
    const { api, packets } = load('assets.js');
    const read = batch ? api.requestAssetsByIds(0n, [8n], { fullContent: true }) :
      new Promise((resolve, reject) => api.requestAsset(0n, 8n, { onSuccess: resolve, onError: reject }));
    const request = new DataView(packets[0]);
    const cid = request.getUint32(batch ? 10 : 18);
    api.handleAssetListPage(assetPage(0, [{ id: 8n, updated: 2n }]));
    const old = fullAsset(143, cid, { id: 8n, updated: 1n, payload: '' });
    if (batch) {
      const w = writer(); w.u16(145); w.u64(0); w.u8(1); w.u8(0); w.i64(0); w.u64(0); w.u32(1); w.u16(1); w.u32(cid);
      w.bytes(new Uint8Array(old.buffer).slice(2, -4)); api.handleAssetListPage(w.done());
    } else api.handleAssetFull(old);
    await assert.rejects(read, e => e.message === 'Asset changed during full read');
    assert.equal(api.roomAssets.get(0n).get(8n).updatedAt, 2n);
    const retry = new Promise((resolve, reject) => api.requestAsset(0n, 8n, { onSuccess: resolve, onError: reject }));
    api.handleAssetFull(fullAsset(143, new DataView(packets.at(-1)).getUint32(18), { id: 8n, updated: 2n, payload: '' }));
    assert.equal((await retry).asset.payload, '');
  }
});

test("asset batch omits warm and first-chunk records deleted before the last chunk", async () => {
  const { api, packets } = load('assets.js');
  api.handleAssetListPage(assetPage(0, [{ id: 1n }]));
  const read = api.requestAssetsByIds(0n, Array.from({ length: 66 }, (_, i) => BigInt(i + 1)));
  api.handleAssetListPage(assetPage(new DataView(packets[0]).getUint32(10), [{ id: 2n }]));
  for (const id of [1n, 2n]) api.handleAssetDeleted(fullAsset(142, 0, { id }, true));
  api.handleAssetListPage(assetPage(new DataView(packets[1]).getUint32(10), [{ id: 66n }]));
  assert.deepEqual(Array.from(await read, a => a.assetId), [66n]);
});

test("asset snapshot does not lose create/delete/update mutations received while loading", async () => {
  const f = load("assets.js");
  f.api.handleAssetListPage(assetPage(0, [{ id: 1n }, { id: 2n }]));
  const promise = f.api.requestAllAssets(7n, 8);
  const cid = assetCorrelation(f.packets.at(-1));
  f.api.handleAssetCreated(fullAsset(140, 0, { type: 8, id: 3n, preview: "live-create" }));
  f.api.handleAssetUpdated(fullAsset(141, 0, { type: 8, id: 1n, preview: "live-update" }));
  f.api.handleAssetDeleted(fullAsset(142, 0, { id: 2n }, true));
  f.api.handleAssetListPage(assetPage(cid, [{ id: 1n, preview: "stale" }, { id: 2n, preview: "stale" }]));
  const result = await promise;
  assert.equal(f.api.roomAssets.get(0n).get(1n).preview, "live-update");
  assert.equal(f.api.roomAssets.get(0n).has(2n), false);
  assert.equal(f.api.roomAssets.get(0n).get(3n).preview, "live-create");
  assert.equal(result.assets.map(a => a.assetId).sort().join(","), "1,3");
});

test("cancelled and failed generic note prefetches preserve the preloaded Notes cache", async () => {
  for (const outcome of ["cancelled", "failed"]) {
    const f = load("assets.js");
    const noteChanges = [];
    f.api.setOnNoteChanged((asset, action) => noteChanges.push([asset.convId, action]));
    f.api.handleAssetListPage(assetPage(0, [{ type: 5, id: 1n, preview: "preloaded" }]));

    let cancelled = false;
    const promise = f.api.requestAllAssets(7n, 5, { reset: true, isCancelled: () => cancelled });
    f.api.handleAssetListPage(assetPage(assetCorrelation(f.packets.at(-1)), [{ type: 5, id: 2n }], {
      more: true, cursorTime: 2n, cursorId: 2n,
    }));
    assert.equal(f.api.roomAssets.get(0n).has(1n), true, "the initial generic page must not clear Notes");

    const nextCid = assetCorrelation(f.packets.at(-1));
    if (outcome === "cancelled") {
      cancelled = true;
      f.api.handleAssetListPage(assetPage(nextCid, []));
      await assert.rejects(promise, /cancelled/);
    } else {
      f.api.handleAssetErrorResponse(35, nextCid, "prefetch failed");
      await assert.rejects(promise, /prefetch failed/);
    }

    assert.equal(f.api.roomAssets.get(0n).has(1n), true, `${outcome} prefetch must retain preloaded Notes`);
    assert.deepEqual(noteChanges.map(([, action]) => action),
      outcome === "cancelled" ? ["cache", "cache"] : ["cache"],
      "each received page invalidates the Notes cache view");
  }
});

test("generic note prefetch invalidates the Notes view without emitting paging events", async () => {
  const f = load("assets.js");
  const changes = [];
  f.api.setOnNoteChanged((asset, action) => changes.push({ convId: asset.convId, action }));
  const promise = f.api.requestAllAssets(7n, 5, { reset: true });
  f.api.handleAssetListPage(assetPage(assetCorrelation(f.packets.at(-1)), [{ type: 5, id: 1n }], {
    more: true, cursorTime: 1n, cursorId: 1n,
  }));
  f.api.handleAssetListPage(assetPage(assetCorrelation(f.packets.at(-1)), [{ type: 5, id: 2n }]));
  await promise;

  assert.deepEqual(changes.map(({ action }) => action), ["cache", "cache", "cache"]);
  assert.equal(changes.every(({ convId }) => convId === 0n), true);
  assert.equal(changes.some(({ action }) => action === "list_page"), false,
    "generic prefetch must leave Notes pagination state untouched");
});

test("endpoint deletion covers unseen links, preserves equal task IDs and expires on disconnect", () => {
  const { api } = load('edges.js');
  const edge = { id: 1n, sourceId: 10n, targetId: 20n };
  const task = { ...edge, id: 2n, targetType: 2 };
  const unseen = { ...edge, id: 3n };
  for (const e of [edge, task]) api.handleEdgeCreated(edgeEvent(150, 0, e));
  api.removeAssetLinks(0n, 20n);
  api.handleEdgeCreated(edgeEvent(150, 0, unseen));
  api.handleEdgeList(scopedEdges(0, { type: 1, id: 10n }, [edge, task, unseen]));
  assert.equal(api.getEdgesForEntity(0n, 1, 10n).map(e => e.edgeId).join(), '2');
  assert.equal(api.getEdgesForEntity(0n, 1, 20n).length, 0);
  api.handleEdgeDeleted(edgeEvent(151, 0, task, true));
  api.handleEdgeCreated(edgeEvent(150, 0, task));
  assert.equal(api.getEdgesForRoom(0n).length, 0);
  api.clearPendingEdgeRpc();
  for (const e of [edge, task]) api.handleEdgeCreated(edgeEvent(150, 0, e));
  assert.equal(api.getEdgesForRoom(0n).length, 2);
});

test("full and scoped edge snapshots remove stale edges from map and both endpoint indexes", async () => {
  const f = load("edges.js");
  const old = { id: 1n, sourceId: 10n, targetId: 20n };
  f.api.handleEdgeCreated(edgeEvent(150, 0, old));
  const all = f.api.requestAllEdges(7n); f.api.handleAllEdgeListPage(edgePage(edgeCorrelation(f.packets.at(-1)), [])); await all;
  assert.equal(f.api.roomEdges.get(0n).has(1n), false);
  assert.equal(f.api.getEdgesForEntity(0n, 1, 10n).length, 0);
  assert.equal(f.api.getEdgesForEntity(0n, 1, 20n).length, 0);
  f.api.handleEdgeCreated(edgeEvent(150, 0, old));
  f.api.sendListEdges(7n, 1, 10n); const request = new DataView(f.packets.at(-1));
  f.api.handleEdgeList(scopedEdges(request.getUint32(20), { type: 1, id: 10n }, []));
  assert.equal(f.api.roomEdges.get(0n).has(1n), false);
  assert.equal(f.api.getEdgesForEntity(0n, 1, 10n).length, 0);
  assert.equal(f.api.getEdgesForEntity(0n, 1, 20n).length, 0);
});

test("scoped edge snapshot cannot remove a live create or resurrect a live delete", () => {
  const f = load("edges.js");
  const endpoint = { type: 1, id: 10n };
  const deleted = { id: 1n, sourceId: 10n, targetId: 20n };
  f.api.handleEdgeCreated(edgeEvent(150, 0, deleted));
  f.api.sendListEdges(7n, endpoint.type, endpoint.id);
  const cid = new DataView(f.packets.at(-1)).getUint32(20);
  f.api.handleEdgeDeleted(edgeEvent(151, 0, deleted, true));
  const created = { id: 2n, sourceId: 10n, targetId: 30n };
  f.api.handleEdgeCreated(edgeEvent(150, 0, created));
  f.api.handleEdgeList(scopedEdges(cid, endpoint, [deleted]));
  assert.equal(f.api.roomEdges.get(0n).has(1n), false);
  assert.equal(f.api.roomEdges.get(0n).has(2n), true);
  assert.equal(f.api.getEdgesForEntity(0n, 1, 30n)[0].edgeId, 2n);
});

test("edge pagination honors hasMore and live create/delete are not lost or resurrected", async () => {
  const f = load("edges.js");
  const stale = { id: 1n, sourceId: 10n, targetId: 20n };
  f.api.handleEdgeCreated(edgeEvent(150, 0, stale));
  const promise = f.api.requestAllEdges(7n, { limit: 100 });
  f.api.handleAllEdgeListPage(edgePage(edgeCorrelation(f.packets.at(-1)), [stale], { more: true, next: 1n }));
  assert.equal(f.packets.length, 2);
  f.api.handleEdgeDeleted(edgeEvent(151, 0, stale, true));
  const live = { id: 3n, sourceId: 30n, targetId: 40n };
  f.api.handleEdgeCreated(edgeEvent(150, 0, live));
  f.api.handleAllEdgeListPage(edgePage(edgeCorrelation(f.packets.at(-1)), [stale]));
  const ids = (await promise).edges.map(e => e.edgeId).sort();
  assert.equal(ids.join(","), "3");
});

test("paging failures, cancellation, and disconnect reject rather than resolve", async () => {
  for (const file of ["assets.js", "edges.js"]) {
    const f = load(file); const asset = file === "assets.js";
    const start = () => asset ? f.api.requestAllAssets(7n, 8) : f.api.requestAllEdges(7n);
    let p = start(); const packet = f.packets.at(-1); const cid = asset ? assetCorrelation(packet) : edgeCorrelation(packet);
    (asset ? f.api.handleAssetErrorResponse : f.api.handleEdgeErrorResponse)(asset ? 35 : 53, cid, "denied");
    await assert.rejects(p, /denied/);
    let cancelled = false; p = asset ? f.api.requestAllAssets(7n, 8, { isCancelled: () => cancelled }) : f.api.requestAllEdges(7n, { isCancelled: () => cancelled });
    cancelled = true; const cid2 = asset ? assetCorrelation(f.packets.at(-1)) : edgeCorrelation(f.packets.at(-1));
    if (asset) f.api.handleAssetListPage(assetPage(cid2, [])); else f.api.handleAllEdgeListPage(edgePage(cid2, []));
    await assert.rejects(p, /cancelled/);
    p = start(); (asset ? f.api.clearPendingAssetRpc : f.api.clearPendingEdgeRpc)();
    await assert.rejects(p, /Connection closed/);
  }
});
