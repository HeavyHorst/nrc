import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { chromium } from "playwright";

const { NRC_CUSTOMERS_TEST_URL: url, NRC_BROWSER_TRACE: trace } = process.env;
assert.equal(new URL(url).hostname, "127.0.0.1");
const profile = await fs.mkdtemp(path.join(os.tmpdir(), "nrc-tabs-"));
const workspace = `tabs-${Date.now()}`;
const log = [], errors = [], steps = [], competition = [];
let context, task;
async function launch(user) {
  context = await chromium.launchPersistentContext(profile, { serviceWorkers: "block",
    extraHTTPHeaders: { "x-nrc-test-user": user } });
  // The fixture exposes the full login separately from the socket nickname.
  await context.route("**/api/features", route => route.continue({ headers: {
    ...route.request().headers(), "x-nrc-test-user": `${user}@example.org`,
  } }));
}
async function tab(room = workspace, suspendStorage = false, actor = 1) {
  const page = await context.newPage();
  page.actor = actor;
  page.setDefaultTimeout(8000);
  if (suspendStorage) await page.addInitScript(() => window.addEventListener("storage", e => e.stopImmediatePropagation()));
  page.on("pageerror", e => errors.push(e.message));
  await page.goto(`${url}/#workspace=${room}`);
  await page.waitForFunction(() => serverReady);
  assert.equal(await page.evaluate(() => currentWorkspaceId), room);
  await page.evaluate(() => {
    const name = () => NRCRecovery.key("comment", "taskCommentInput", window.target);
    const { read, save, clear } = NRCRecovery;
    window.saved = () => read(name());
    window.slot = () => saved()?.operationId ?? null;
    NRCRecovery.read = key => {
      const record = read(key);
      if (key === name()) window.restored = record?.operationId ?? null;
      return record;
    };
    NRCRecovery.clear = async (key, record, current) => {
      const removed = await clear(key, record, current);
      window.cleanup = { key: record.operationId, removed, stored: slot() };
      return removed;
    };
    NRCRecovery.save = async (key, record, previous, current) => {
      const attempt = { key: record.operationId, expected: previous?.operationId ?? null, accepted: false };
      try {
        attempt.accepted = await save(key, record, previous, current);
        return attempt.accepted;
      } finally {
        window.attempt = { ...attempt, stored: slot() };
      }
    };
    window.replies = [];
    window.sent = [];
    const send = ws.send.bind(ws), receive = ws.onmessage;
    ws.send = packet => {
      const v = new DataView(packet);
      if (v.getUint16(0) === 81 && v.getUint16(18) === 30) {
        sent.push({ key: [...new Uint8Array(packet, 2, 16)], id: v.getUint32(v.byteLength - 4), stored: slot(), attempt });
      }
      send(packet);
    };
    ws.onmessage = function (event) {
      const v = new DataView(event.data), op = v.getUint16(0);
      const id = v.byteLength >= 4 && v.getUint32(v.byteLength - 4);
      if ([140, 186].includes(op) && sent.some(s => s.id === id)) {
        const reply = { op, id, stored: slot(), delivered: false, origin: op === 186 ? v.getUint16(2) : op - 110 };
        reply.deliver = () => { reply.delivered = true; receive.call(this, event); };
        replies.push(reply);
      } else receive.call(this, event);
    };
  });
  if (!task || room !== workspace) {
    const id = await page.evaluate(async () => String((await new Promise((onSuccess, onError) =>
      NRCTasks.sendCreateTask(0n, "Maintenance", "", 128, 0, "", 0n, [], 1, 0, "", { onSuccess, onError }))).task.id));
    task ??= id;
    assert.equal(id, task);
  }
  await page.evaluate(id => { window.target = id; }, task);
  return page;
}
async function open(page) {
  await page.evaluate(() => NRCInspector.openEntity({ roomId: 0n, type: "task", id: BigInt(target) }, { subview: "comments" }));
  await page.locator("#taskCommentInput").waitFor();
}
async function observe(page, event, operation = 0) {
  const state = await page.evaluate(async () => {
    const rows = (await NRCAssets.requestAllAssets(0n, 1, { fullContent: true })).assets;
    const entries = Object.keys(localStorage).filter(k => k.startsWith("nrc:pending:v1:"));
    const held = replies.filter(r => !r.delivered).map(r => r.id);
    const pending = sent.filter(s => !replies.some(r => r.id === s.id)).map(s => s.id);
    const { deliver, ...reply } = replies.at(-1) ?? {};
    return { draft: saved()?.draft ?? "", rows: rows.map(a => [String(a.parentId), a.payload]), user: myNickname, room: currentWorkspaceId,
      sample: { slots: entries.map(k => JSON.parse(localStorage.getItem(k)).operationId), visible: slot(),
        restored: window.restored, attempt: window.attempt, cleanup: window.cleanup, held, pending, send: sent.at(-1), reply } };
  });
  const encode = text => { const i = ["", "first", "second"].indexOf(text); assert.ok(i >= 0); return i; };
  for (const [parent] of state.rows) assert.equal(parent, task);
  const count = n => state.rows.filter(([, text]) => encode(text) === n).length;
  assert.equal(state.user, event === 6 ? "bob" : "alice");
  log.push([event, encode(state.draft), count(1), count(2), Number(state.user === "alice"), Number(state.room === workspace), page.actor, operation]);
  steps.push({ tab: page.actor, ...state.sample });
}
async function submit(page, text, index = 0) {
  if (text) await page.fill("#taskCommentInput", text);
  await page.click("#taskCommentSend");
  await page.waitForFunction(i => replies.length > i, index, { timeout: 5000 });
  return page.evaluate(i => ({ key: sent[i].key, reply: replies[i].op }), index);
}
async function deliver(page, index, expected) {
  await page.evaluate(i => replies[i].deliver(), index);
  await page.waitForFunction(value => (saved()?.draft ?? "") === value, expected, { timeout: 3000 });
}
async function hold(page, name) {
  await page.evaluate(name => {
    window.release = null;
    navigator.locks.request(name, () => new Promise(resolve => { window.release = resolve; }));
  }, name);
  await page.waitForFunction(() => !!window.release);
}
async function queued(page, name, count) {
  await page.waitForFunction(async ({ name, count }) =>
    (await navigator.locks.query()).pending.filter(l => l.name === name).length === count, { name, count });
}
try {
  await launch("alice");
  const a = await tab();
  await open(a);
  const first = await submit(a, "first");
  const old = await a.evaluate(() => saved());
  assert.deepEqual(first.key, old.operationId);
  await observe(a, first.reply, 1);
  const b = await tab(workspace, true, 2);
  await open(b);
  assert.equal(await b.inputValue("#taskCommentInput"), "first");
  await observe(b, 2, 1);
  const retry = await submit(b);
  assert.deepEqual(retry.key, first.key);
  await observe(b, retry.reply, 1);
  await deliver(a, 0, "");
  await observe(a, 3, 1);
  // Model a suspended tab with a cached retry, before its storage event runs.
  const rejected = await b.evaluate(async record => {
    try { await NRCRecovery.save(NRCRecovery.key("comment", "taskCommentInput", target), record, record); }
    catch { return true; }
    return false;
  }, old);
  assert.ok(rejected, "stale retry resurrected a confirmed comment");
  await observe(b, 4, 1);
  const second = await submit(a, "second", 1);
  assert.notDeepEqual(second.key, first.key);
  await observe(a, second.reply, 2);
  await deliver(b, 0, "second");
  await b.waitForFunction(() => window.cleanup?.removed === false, null, { timeout: 3000 });
  await observe(b, 5, 1);
  await context.close();
  await launch("bob");
  const other = await tab();
  await open(other);
  assert.equal(await other.inputValue("#taskCommentInput"), "");
  await observe(other, 6);
  await context.close();
  await launch("alice");
  const otherLogin = route => route.continue({ headers: {
    ...route.request().headers(), "x-nrc-test-user": "alice@other.org",
  } });
  await context.route("**/api/features", otherLogin);
  const alias = await tab();
  await context.unroute("**/api/features", otherLogin);
  await open(alias);
  assert.equal(await alias.evaluate(() => myNickname), "alice");
  assert.equal(await alias.evaluate(() => saved()), null);
  assert.equal(await alias.inputValue("#taskCommentInput"), "");
  await alias.close();
  const foreign = await tab(`${workspace}-other`);
  await open(foreign);
  assert.equal(await foreign.inputValue("#taskCommentInput"), "");
  await observe(foreign, 7);
  await foreign.close();
  let c = await tab();
  const d = await tab(workspace, false, 2);
  await Promise.all([open(c), open(d)]);
  for (const page of [c, d]) {
    assert.equal(await page.inputValue("#taskCommentInput"), "second");
    assert.equal(await page.evaluate(() => sent.length), 0);
    await observe(page, 8, 2);
  }
  const retries = await Promise.all([submit(c), submit(d)]);
  for (const [i, result] of retries.entries()) {
    assert.deepEqual(result.key, second.key);
    await observe([c, d][i], result.reply, 2);
  }
  await c.fill("#taskCommentInput", "local edits");
  await deliver(d, 0, "");
  await c.waitForFunction(() => document.querySelector("#taskCommentSend")?.textContent === "SEND");
  assert.equal(await c.inputValue("#taskCommentInput"), "local edits");
  await observe(d, 9, 2);
  await deliver(c, 0, "");
  assert.equal(await c.inputValue("#taskCommentInput"), "local edits");
  await observe(c, 10, 2);
  // Both fresh submissions observe an empty slot before either gets the lock.
  const name = await c.evaluate(() => NRCRecovery.key("comment", "taskCommentInput", target));
  assert.ok(name.includes(createHash("sha256").update("alice@example.org").digest("hex")));
  const contests = [];
  for (const replacing of [false, true]) {
    const pages = [c, d];
    const before = await c.evaluate(() => saved());
    const offsets = await Promise.all(pages.map(page => page.evaluate(() => sent.length)));
    if (replacing) competition.push(await c.evaluate(() => ({ stored: slot(), restored, sends: sent.length })));
    await hold(c, name);
    for (const page of pages) {
      await page.fill("#taskCommentInput", `${replacing ? "edit" : "fresh"}${page.actor}`);
      await page.click("#taskCommentSend");
      if (replacing) await page.getByRole("button", { name: "Confirm", exact: true }).click();
    }
    await queued(c, name, 2);
    await c.evaluate(() => release());
    await c.waitForFunction(n => replies.length === n, replacing ? 1 : 2);
    await d.waitForFunction(() => !document.querySelector("#taskCommentSend")?.disabled);
    const winner = await c.evaluate(() => saved());
    assert.notDeepEqual(winner.operationId, before?.operationId);
    assert.deepEqual(winner.operationId, await c.evaluate(() => sent.at(-1).key));
    assert.deepEqual(await d.evaluate(() => saved()), winner);
    assert.equal(await d.evaluate(() => sent.length), 1);
    for (const [i, page] of pages.entries()) {
      competition.push({ tab: page.actor, ...await page.evaluate(offset => ({ ...attempt,
        sends: sent.slice(offset).map(s => s.key) }), offsets[i]) });
    }
    contests.push([Number(replacing), winner.draft, await d.inputValue("#taskCommentInput")]);
    if (!replacing) {
      // Keep the losing draft, and reopen the winner in a separate tab.
      await c.close();
      await d.evaluate(() => NRCInspector.close());
      await open(d);
      assert.equal(await d.inputValue("#taskCommentInput"), "fresh2");
      c = await tab();
      await open(c);
      assert.equal(await c.inputValue("#taskCommentInput"), "fresh1");
    }
  }
  assert.deepEqual(contests, [[0,"fresh1","fresh2"],[1,"edit1","edit2"]]);
  // A local edit can land while this very tab's success waits to clear.
  await hold(d, name);
  await c.evaluate(() => replies[0].deliver());
  await queued(d, name, 1);
  await c.fill("#taskCommentInput", "edited while clearing");
  await d.evaluate(() => release());
  await c.waitForFunction(() => !saved() && !document.querySelector("#taskCommentSend").disabled);
  assert.equal(await c.inputValue("#taskCommentInput"), "edited while clearing");
  // Hold a fresh save across a real reconnect. It must not submit on the new socket.
  await hold(d, name);
  await c.click("#taskCommentSend");
  await queued(d, name, 1);
  await c.evaluate(async () => {
    window.previousSocket = ws;
    await new Promise(resolve => { ws.addEventListener("close", () => resolve(), { once: true }); ws.close(); });
    await connectWebSocket();
  });
  await c.waitForFunction(() => ws !== previousSocket && serverReady, null, { timeout: 20000 });
  await d.evaluate(() => release());
  await c.evaluate(name => navigator.locks.request(name, () => {}), name);
  assert.equal(await c.evaluate(name => localStorage.getItem(name), name), null);
  const persisted = await d.evaluate(async () => (await NRCAssets.requestAllAssets(0n, 1, { fullContent: true })).assets.map(a => a.payload).sort());
  assert.deepEqual(persisted, ["edit1", "first", "fresh1", "second"]);
  assert.deepEqual(errors, []);
  await fs.writeFile(trace, JSON.stringify({ log, contests, steps, competition }) + "\n");
} finally {
  await context?.close();
  await fs.rm(profile, { recursive: true, force: true });
}
