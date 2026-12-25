import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import vm from "node:vm";
import NRCFrames from "./protocol-js/frames.js";
import NRCTaskWire from "./protocol-js/task-requests.js";

function harness() {
  let now = 0, serial = 0, response;
  let socket = { readyState: 1 };
  const timers = new Map(), sent = [], dispatched = [], window = { NRCFrames };
  vm.runInNewContext(fs.readFileSync(new URL("./db-retry.js", import.meta.url), "utf8"), {
    window, ArrayBuffer, DataView, performance: { now: () => now }, Math: { random: () => 0 },
    setTimeout: (fn, delay) => { timers.set(++serial, { fn, at: now + delay }); return serial; },
    clearTimeout: id => timers.delete(id),
  });
  const retry = window.NRCDBRetry.create({ getSocket: () => socket,
    send: packet => sent.push(packet), dispatch: packet => dispatched.push(packet), decode: () => response });
  const packet = new ArrayBuffer(16);
  new DataView(packet).setUint16(0, 21);
  retry.track(packet, 7);
  return { retry, packet, sent, dispatched, timers, operation: window.NRCDBRetry.operation,
    disconnect() { socket = { readyState: 1 }; },
    refusal(code = "db_connection_overloaded", originOpcode = 21, correlationId = 7) {
      response = { errorMsg: code, originOpcode, correlationId };
      const view = new DataView(new ArrayBuffer(16)); view.setUint16(0, 104);
      return retry.receive(view);
    },
    advance(ms) {
      const end = now + ms;
      for (;;) {
        const next = [...timers].filter(([, t]) => t.at <= end).sort((a, b) => a[1].at - b[1].at)[0];
        if (!next) break;
        timers.delete(next[0]); now = next[1].at; next[1].fn();
      }
      now = end;
    },
  };
}

for (const [code, base] of [["db_connection_overloaded", 50], ["db_worker_overloaded", 150]]) {
  test(`${code}: three bounded retries with copied bytes and exponential backoff`, () => {
    const h = harness(), original = h.packet.slice(0);
    new Uint8Array(h.packet)[15] = 99;
    for (let i = 0; i < 3; i++) {
      assert.equal(h.refusal(code), true);
      assert.equal(h.refusal(code), true, "duplicate refusal does not add a timer");
      h.advance(base * 2 ** i - 1);
      assert.equal(h.sent.length, i);
      h.advance(1);
      assert.deepEqual(h.sent[i], original);
    }
    assert.equal(h.refusal(code), false);
    h.advance(5000);
    assert.equal(h.sent.length, 3);
    assert.equal(h.timers.size, 0);
  });
}

test("CreateTask keeps the operation ID on refusal and explicit repeat, not a separate identical submission", () => {
  const h = harness(), packets = [];
  let correlation = 6, draws = 0;
  const source = fs.readFileSync(new URL("./tasks.js", import.meta.url), "utf8");
  const context = {
    window: { NRCTaskWire }, TextEncoder, Uint8Array, ws: { readyState: 1 }, WebSocket: { OPEN: 1 }, serverReady: true,
    MAX_TASK_TITLE_LENGTH: 256, MAX_TASK_DESCRIPTION_LENGTH: 4096, pendingTaskRpcs: new Map(),
    crypto: { getRandomValues: bytes => bytes.fill(++draws) }, getRpcCorrelationId: () => ++correlation,
    sendPacket(packet, id) { packets.push(packet); h.retry.track(packet, id); },
  };
  vm.runInNewContext(source.slice(source.indexOf("function sendCreateTask("), source.indexOf("// Sentinel values for update fields:")), context);
  const create = options => context.sendCreateTask(0n, "Same", "", 128, 0, "", 0n, [], 0, 0, "", options);
  assert.equal(create(), 7);
  assert.equal(h.refusal("db_worker_overloaded", 20, 7), true);
  h.advance(150);
  assert.deepEqual(h.sent, [packets[0]]);
  const id = packet => new Uint8Array(packet.slice(-16));
  assert.deepEqual(id(h.sent[0]), new Uint8Array(16).fill(1));
  const createSubmission = { uncertain: true };
  assert.equal(create({ operationId: id(packets[0]), createSubmission }), 8);
  assert.equal(context.pendingTaskRpcs.get(8).createSubmission, createSubmission);
  assert.equal(new DataView(packets[1]).getUint32(packets[1].byteLength - 22), 8);
  assert.deepEqual(id(packets[1]), id(packets[0]));
  assert.equal(create(), 9);
  assert.deepEqual(id(packets[2]), new Uint8Array(16).fill(2));
});

test("a version guard survives refusal and cannot silently become an unconditional write", () => {
  for (const opcode of [21, 23, 31]) {
    const h = harness(), operationId = new Uint8Array(16).fill(9);
    new DataView(h.packet).setUint16(0, opcode);
    const wrapped = h.operation(h.packet, { operationId, ifUpdatedAt: 1234567890123456789n });
    assert.equal(new DataView(wrapped).getBigInt64(20), 1234567890123456789n);
    h.retry.track(wrapped, 7);
    assert.equal(h.refusal(undefined, opcode), true);
    h.advance(50);
    assert.deepEqual(h.sent, [wrapped]);
    assert.equal(h.refusal("Version conflict", opcode), false);
    assert.equal(h.timers.size, 0);
    assert.throws(() => h.operation(h.packet, { operationId, ifUpdatedAt: undefined }), /revision/);
    assert.equal(new DataView(h.operation(h.packet, { operationId })).getUint16(18), opcode);
  }
});

test("wrapped writes retry identical bytes by inner opcode and stop on replay or transaction result", () => {
  for (const opcode of [21, 22, 23, 27, 30, 31, 32, 40, 41]) {
    const h = harness();
    new DataView(h.packet).setUint16(0, opcode);
    const wrapped = NRCFrames.encodeOperation(h.packet, new Uint8Array(16).fill(3));
    h.retry.track(wrapped, 7);
    assert.equal(h.refusal(undefined, 81), false);
    assert.equal(h.refusal(undefined, opcode), true);
    h.advance(50);
    assert.deepEqual(h.sent, [wrapped]);
    assert.equal(h.refusal(undefined, opcode), true);
    const ack = new DataView(new ArrayBuffer(16));
    if (opcode === 27) {
      ack.setUint16(0, 137); ack.setUint32(4, 7);
    } else {
      ack.setUint16(0, 186); ack.setUint16(2, opcode); ack.setBigUint64(4, 49n); ack.setUint32(12, 7);
    }
    assert.equal(h.retry.receive(ack), false);
    h.advance(2000);
    assert.deepEqual(h.sent, [wrapped]);
  }
});

test("only matching explicit refusals retry; success and terminal errors cancel retries", () => {
  const h = harness();
  assert.equal(h.refusal(undefined, 22), false);
  assert.equal(h.refusal(undefined, 21, 8), false);
  h.advance(100);
  assert.equal(h.sent.length, 0);
  assert.equal(h.refusal(), true);
  const success = new DataView(new ArrayBuffer(2048));
  success.setUint16(0, 131); success.setUint32(2044, 7);
  assert.equal(h.retry.receive(success), false);
  h.advance(5000);
  assert.equal(h.sent.length, 0);
  assert.equal(h.refusal(), false);
  const other = harness();
  assert.equal(other.refusal("not authorized"), false);
  assert.equal(other.refusal(), false);
});

test("no timeout replay, no replay after socket replacement, clear cancels scheduled retries", () => {
  for (const action of [h => h.advance(2000), h => h.disconnect(), h => h.retry.clear()]) {
    const h = harness(); action(h);
    assert.equal(h.refusal(), false);
    h.advance(5000); assert.equal(h.sent.length, 0);
  }
  const h = harness(); h.refusal(); h.retry.clear(); h.advance(5000);
  assert.equal(h.sent.length, 0);
});

test("tracking memory is bounded; expiry does not retry unknown outcomes", () => {
  const h = harness();
  for (let i = 1; i <= 129; i++) h.retry.track(h.packet, i);
  assert.equal(h.refusal(undefined, 21, 129), false);
  h.advance(2000);
  assert.equal(h.sent.length, 0);
  assert.equal(h.timers.size, 0);
  h.retry.track(new ArrayBuffer(8 * 1024 * 1024 + 1), 7);
  assert.equal(h.refusal(), false);
});

test("task mutation refusals use the legacy task-list error envelope", () => {
  const window = {};
  const context = { window, ArrayBuffer, DataView, Uint8Array, TextDecoder, TextEncoder,
    performance, setTimeout, clearTimeout, console };
  for (const file of ["protocol-js/protocol.js", "protocol-js/frames.js", "db-retry.js"]) {
    vm.runInNewContext(fs.readFileSync(new URL(file, import.meta.url), "utf8"), context);
  }
  const socket = { readyState: 1 };
  const retry = window.NRCDBRetry.create({ getSocket: () => socket, send() {}, dispatch() {}, decode: window.NRCFrames.decodeServerFrame });
  try {
    const packet = new ArrayBuffer(8); new DataView(packet).setUint16(0, 20);
    retry.track(packet, 73);
    const code = new TextEncoder().encode("db_connection_overloaded");
    const response = new DataView(new ArrayBuffer(19 + code.length));
    response.setUint16(0, 134); response.setUint16(13, code.length);
    new Uint8Array(response.buffer, 15, code.length).set(code);
    response.setUint32(15 + code.length, 73);
    assert.equal(retry.receive(response), true);
  } finally { retry.clear(); }
});

test("only the current open socket can acquire recovery scope and initialize after a delayed feature reply", async () => {
  const replies = [], initialized = [], timers = [];
  const noop = () => {};
  const context = {
    window: {}, currentWorkspaceId: "blue", myNickname: "alex", AbortSignal,
    WebSocket: class { static OPEN = 1; readyState = 0; open() { this.readyState = 1; this.onopen(); } },
    fetch: () => new Promise(resolve => replies.push(scope => resolve({ ok: true, headers: { get: () => scope } }))),
    reconnectTimer: null, reconnectAttempts: 0, maxReconnectAttempts: 5, baseReconnectDelay: 100, maxReconnectDelay: 500,
    setTimeout: fn => timers.push(fn), initialConnection: true, totalReconnects: 0, reconnectHistory: [],
    getWsUrl: noop, logSystem: noop, updateConnectionStatus: noop, updateConnectionStatsDisplay: noop,
    startUptimeTimer: noop, startRetransmissionLoop: noop, stopUptimeTimer: noop, stopPresenceReconciliation: noop,
    stopPingInterval: noop, clearPendingOptimisticDMs: noop, dbRetries: { clear: noop }, pendingMessages: new Map(),
    retainedRoomStates: new Map(), retainedSubscriptionRequests: new Map(), retainedHistoryRequests: new Map(),
    retainedHistoryStarted: new Set(), retainedOperations: new Map(), initializeSession: () => initialized.push(context.ws),
    parseNoteShareRouteFromHash: noop, parseSullivanShareRouteFromHash: noop, parseInspectorRouteFromHash: noop,
    document: { querySelectorAll: () => [] }, resolveMarkdownReference: noop,
  };
  const app = fs.readFileSync(new URL("./app.js", import.meta.url), "utf8");
  vm.runInNewContext(fs.readFileSync(new URL("./db-retry.js", import.meta.url), "utf8"), context);
  vm.runInNewContext(app.slice(app.indexOf("async function connectWebSocket("), app.indexOf("const dbRetries =")) +
    app.slice(app.indexOf("function attemptReconnection("), app.indexOf("function resetReconnection(")), context);
  const journal = context.window.NRCRecovery;
  const connecting = context.connectWebSocket();
  assert.equal(replies.length, 0, "no pre-handshake lookup");
  await connecting;
  const first = context.ws;
  first.open();
  const earlyReady = context.pendingInitialization();
  assert.equal(journal.unavailable(), true);
  assert.equal(await journal.save(journal.key("comment"), {}), false);
  first.readyState = 3;
  first.onclose({ target: first, wasClean: false });
  assert.equal(timers.length, 1);
  timers.shift()();
  const second = context.ws;
  assert.notEqual(second, first);
  assert.equal(replies.length, 1);
  second.open();
  const ready = context.pendingInitialization();
  assert.equal(journal.key("comment"), null);
  replies[1]("b".repeat(64));
  await ready;
  replies[0]("a".repeat(64));
  await earlyReady;
  first.onclose({ target: first, wasClean: false });
  assert.deepEqual(initialized, [second]);
  assert.ok(journal.key("comment").includes("b".repeat(64)));
  second.readyState = 3;
  second.onclose({ target: second, wasClean: true });
  assert.equal(journal.unavailable(), true);
  assert.equal(journal.key("comment"), null);
  assert.equal(timers.length, 0);
});

test("pending submissions stay with the full login and target, and late cleanup cannot erase a replacement", async () => {
  const data = new Map();
  let scope = "a".repeat(64);
  const context = { window: {}, currentWorkspaceId: "blue", myNickname: "alex", AbortSignal,
    ws: { readyState: 1 }, WebSocket: { OPEN: 1 },
    navigator: { locks: { request: async (_, apply) => apply() } },
    fetch: async () => ({ ok: true, headers: { get: () => scope } }),
    localStorage: { getItem: k => data.get(k) ?? null, setItem: (k, v) => data.set(k, v), removeItem: k => data.delete(k) } };
  vm.runInNewContext(fs.readFileSync(new URL("./db-retry.js", import.meta.url), "utf8"), context);
  const journal = context.window.NRCRecovery;
  const name = () => journal.key("comment", "taskCommentInput", "17");
  assert.equal(name(), null);
  await journal.identify();
  const first = name();
  const original = { draft: "one" }, next = { draft: "two" };
  await journal.save(first, original);
  await journal.save(first, original, original);
  await assert.rejects(journal.save(first, next), /Cannot save/);
  assert.equal(journal.read(journal.key("comment", "noteCommentInput", "17")), null);
  context.currentWorkspaceId = "green";
  assert.equal(journal.read(name()), null);
  context.currentWorkspaceId = "blue";
  scope = "b".repeat(64);
  await journal.identify();
  assert.equal(journal.read(name()), null);
  scope = null;
  await journal.identify();
  assert.equal(name(), null);
  await journal.clear(first, original);
  await assert.rejects(journal.save(first, original, original), /Cannot save/);
  await journal.save(first, next);
  await journal.clear(first, original);
  assert.equal(journal.read(first).draft, "two");
  context.localStorage.setItem = () => { throw new Error("quota"); };
  await assert.rejects(journal.save("another", original), /Cannot save/);
});
