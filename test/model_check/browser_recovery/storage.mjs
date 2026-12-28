// Run from the disposable build directory created by run_browser_storage.py.
import assert from "node:assert/strict";
import { spawn, execFileSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { once } from "node:events";
import { existsSync, globSync, mkdirSync, readFileSync, rmSync, unlinkSync, writeFileSync } from "node:fs";
import net from "node:net";
import { resolve } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { chromium } from "playwright";

const [backend, port, mutant] = process.argv.slice(2);
const address = `127.0.0.1:${port}`, url = `http://${address}`;
const workspace = "operation-recovery", operation = randomBytes(16).toString("hex");
const body = Buffer.from("Shared browser upload\0\xff", "latin1");
const journal = page => page.evaluate(() => Object.entries(localStorage).filter(([key]) => key.startsWith("nrc:pending:v1:")));
const resume = dialog => dialog.getByRole("button", { name: "RESUME", exact: true }).click();

// Both hooks run in the tab. Record the response before returning it to the
// caller, and never infer its order from Playwright's network notifications.
export function installGate({ tab, slot: [key, saved], fileURL }) {
  const record = JSON.parse(saved);
  const log = window.gateLog = [];
  const fail = message => { window.gateError ??= message; };
  const fetch = window.fetch.bind(window);
  window.fetch = async (input, options) => {
    const response = await fetch(input, options);
    if (options?.method === "HEAD" && response.url === fileURL) {
      log.push([tab, response.status, Number(response.ok)]);
      if (log.length !== 1 || new Headers(options.headers).get("X-NRC-Confirm-Upload") !== "1" || response.status !== 200)
        fail("invalid upload confirmation");
      if (localStorage.getItem(key) !== saved) fail("pending upload changed at confirmation");
    }
    return response;
  };
  const send = ws.send.bind(ws);
  ws.send = packet => {
    const view = new DataView(packet);
    if (view.getUint16(0) !== 81 || ![30, 40].includes(view.getUint16(18))) return send(packet);
    const op = view.getUint16(18), release = `release${op}`;
    const stored = localStorage.getItem(key);
    log.push([tab, op, Number(stored !== null)]);
    if (window[release]) return fail(`duplicate gated send ${op}`);
    if (op === 30 && (log.length !== 2 || log[0][1] !== 200 || window.gateError))
      return fail("create before successful confirming HEAD");
    if (op === 40 && !window.release30) return fail("link before create");
    if (stored === null) return fail("premature journal cleanup");
    const expected = op === 30 ? record.create : record.link;
    if (stored !== saved || !new Uint8Array(packet, 2, 16).every((byte, i) => byte === expected[i]))
      return fail("gated operation does not match pending upload");
    window[release] = () => send(packet);
  };
}

async function gateLog(page, op) {
  await page.waitForFunction(op => window.gateError || window[`release${op}`], op);
  return page.evaluate(() => {
    if (window.gateError) throw Error(window.gateError);
    return window.gateLog;
  });
}

async function until(check, what) {
  const end = Date.now() + 45000;
  while (!await check()) {
    if (Date.now() > end) throw Error(`Timed out: ${what}`);
    await delay(30);
  }
}

async function exercise(cut, peer) {
  // Keep the other races unconstrained. In this run both RPCs still overlap
  // at the send gates, but let one reply settle before releasing the other.
  const sampled = !mutant && cut === 1 && peer === 1;
  const firstLink = !mutant && cut === 3 && peer === 1;
  const cwd = resolve(`${mutant ? "mutant" : "case"}-${cut}-${peer}`);
  mkdirSync(cwd);
  mkdirSync(`${cwd}/files`);
  mkdirSync(`${cwd}/.config/nrc`, { recursive: true });
  writeFileSync(`${cwd}/.config/nrc/config.yaml`, `server: ws://${address}/\nworkspace_id: ${workspace}\nproxy_url: ${url}\n`);
  const env = { ...process.env, HOME: cwd, NRC_JWT_SECRET: randomBytes(32).toString("hex"),
    NRC_THREAD_COUNT: "1", NRC_DISABLE_CPU_AFFINITY: "1", NRC_PORT: backend, NRC_LOG_LEVEL: "error",
    NRC_CUSTOMERS_USERS: "writer@example.com", BROWSER_CLIENT: resolve("repo/client"),
    BACKEND: `http://127.0.0.1:${backend}`, LISTEN: address };
  const children = new Set(), sends = [], errors = [];
  let context, server, proxy, company, blob;
  function run(bin, args, extra = {}, stdout = "inherit") {
    const child = spawn(resolve(bin), args, { cwd, env: { ...env, ...extra }, stdio: ["pipe", stdout, "inherit"] });
    children.add(child);
    child.on("exit", () => children.delete(child));
    return child;
  }
  async function kill(child) {
    const exit = once(child, "exit");
    assert.ok(child.kill("SIGKILL"));
    assert.equal((await exit)[1], "SIGKILL");
  }
  async function listen(child, number) {
    await until(() => {
      assert.ok(children.has(child), `server exited on ${number}`);
      const socket = net.connect(Number(number), "127.0.0.1");
      return once(socket, "connect").then(() => { socket.destroy(); return true; }, () => false);
    }, `listen ${number}`);
  }
  async function start(fault = "") {
    if (!children.has(server)) {
      server = run("server", []);
      await listen(server, backend);
    }
    proxy = run("publication-proxy", ["-test.run=^TestPublicationProxy$"], { CUT: fault });
    await listen(proxy, port);
  }
  function sweep() {
    assert.ok(!children.has(server) && !children.has(proxy));
    const out = execFileSync(resolve("server"), ["attachment-gc", "--attachments-dir", `${cwd}/files`, "--apply"], { cwd, env });
    assert.match(String(out), /attachment-gc APPLY:/);
    return String(out);
  }
  async function tab() {
    if (!context) context = await chromium.launchPersistentContext(`${cwd}/profile`, {
      serviceWorkers: "block", viewport: { width: 1440, height: 1100 } });
    const page = context.pages().find(p => p.url() === "about:blank") || await context.newPage();
    page.setDefaultTimeout(12000);
    page.on("pageerror", e => errors.push(e.message));
    page.on("websocket", socket => socket.on("framesent", ({ payload }) => {
      if (!Buffer.isBuffer(payload) || payload.readUInt16BE() !== 81) return;
      const op = payload.readUInt16BE(18);
      if (op === 40 || (op === 30 && payload.readUInt16BE(28) === 3)) sends.push([op, payload.toString("hex", 2, 18)]);
    }));
    await page.goto(`${url}/#workspace=${workspace}`);
    await page.waitForFunction(() => serverReady && NRCCustomers.isEnabled());
    return page;
  }
  async function dialog(page) {
    await page.click("#customersBtn");
    await page.click(`[data-company="${company}"]`);
    await page.locator("#customerFiles").getByRole("button", { name: "+ UPLOAD", exact: true }).click();
    return page.locator(".file-assets-dialog");
  }
  let db, record;
  function state() {
    db ??= execFileSync("python3", ["-c", `
import glob, sqlite3
path, = [p for p in glob.glob('data/sharded-*/shard_*/workspace.sqlite3')
         if sqlite3.connect('file:'+p+'?mode=ro', uri=True).execute('SELECT 1 FROM assets LIMIT 1').fetchone()]
print(path)`], { cwd, encoding: "utf8" }).trim();
    const snapshot = JSON.parse(execFileSync("python3", ["-c", `
import json, sqlite3, sys
db = sqlite3.connect('file:'+sys.argv[1]+'?mode=ro', uri=True)
db.row_factory = sqlite3.Row
db.execute('BEGIN')
row = db.execute('''SELECT
      (SELECT count(*) FROM assets WHERE asset_type=3) AS files,
      (SELECT count(*) FROM edges) AS edges,
      (SELECT count(*) FROM asset_attachments) AS attachments,
      (SELECT count(DISTINCT a.id) FROM assets a JOIN asset_attachments f ON f.asset_id=a.id
        WHERE asset_type=3 AND file_id=?) AS matching,
      (SELECT hex(id) FROM assets WHERE asset_type=3 AND preview=?) AS browser,
      (SELECT hex(id) FROM assets WHERE asset_type=3 AND preview<>?) AS cli,
      (SELECT hex(id) FROM edges WHERE source_type=1 AND source_id=? AND target_type=1
        AND relation=2 AND target_id=(SELECT id FROM assets WHERE asset_type=3 AND preview=?)) AS link''',
      (sys.argv[2].encode(), sys.argv[3].encode(), sys.argv[3].encode(), int(sys.argv[4]).to_bytes(8, 'big'), sys.argv[3].encode())).fetchone()
receipts = db.execute('SELECT lower(hex(operation_id)), opcode, hex(result) FROM operation_receipts ORDER BY operation_id')
print(json.dumps(dict(row, receipts=[list(r) for r in receipts])))`, db, blob, record.preview, company], { cwd, encoding: "utf8" }));
    for (const [key, opcode, entity] of [[record.create, 30, snapshot.browser], [record.link, 40, snapshot.link], [operation, 30, snapshot.cli]]) {
      const id = typeof key === "string" ? key : Buffer.from(key).toString("hex");
      assert.deepEqual(snapshot.receipts.filter(([k]) => k === id), entity ? [[id, opcode, entity]] : []);
    }
    assert.equal(snapshot.files, Number(!!snapshot.browser) + Number(!!snapshot.cli));
    assert.equal(snapshot.edges, Number(!!snapshot.link));
    return snapshot;
  }
  const cliArgs = ["file", "upload", "shared.bin", "--recoverable", "--operation-id", operation];
  async function download() {
    const response = await fetch(`${url}/files/${blob}`);
    assert.equal(response.status, 200);
    return Buffer.from(await response.arrayBuffer()).equals(body);
  }
  try {
    await start();
    const first = await tab();
    company = await first.evaluate(async () => String((await new Promise((onSuccess, onError) => NRCAssets.sendCreateAsset(
      currentRoomId, 8, 0, 0n, '{"version":1,"title":"Example AG"}', "", 0, { onSuccess, onError }))).asset.assetId));
    const form = await dialog(first);
    await form.locator('[name="file"]').setInputFiles({ name: "browser.bin", mimeType: "application/octet-stream", buffer: body });
    await form.locator('[name="title"]').fill("Browser file");
    await first.evaluate(([cut, firstLink]) => {
      if (cut === 1) NRCAssets.sendCreateAsset = () => { window.stopHere = true; return 1; };
      const receive = ws.onmessage;
      ws.onmessage = function(event) {
        const op = new DataView(event.data).getUint16(0);
        if (firstLink && op === 140) window.releaseFirst = () => receive.call(this, event);
        else if (op === (cut === 2 ? 140 : 150)) window.stopHere = true;
        else receive.call(this, event);
      };
    }, [cut, firstLink]);
    await form.getByRole("button", { name: "UPLOAD", exact: true }).click();
    if (firstLink) {
      await first.waitForFunction(() => !!window.releaseFirst);
      const slot = await journal(first);
      record = JSON.parse(slot[0][1]);
      blob = record.attachment.fileId;
      const created = state();
      original.push([Number(!!created.browser), created.files, created.attachments, created.edges, slot.length]);
      await first.evaluate(() => releaseFirst());
    }
    await first.waitForFunction(() => window.stopHere);
    const saved = await journal(first);
    assert.equal(saved.length, 1);
    record = JSON.parse(saved[0][1]);
    blob = record.attachment.fileId;
    assert.match(blob, /^att_[0-9a-f]{32}$/);
    const active = `${cwd}/files/${blob}`;
    assert.deepEqual(readFileSync(active), body);
    if (firstLink) {
      const linked = state();
      original.push([Number(!!linked.link), linked.edges, linked.files, saved.length]);
    }
    // Kill only after Chromium has written this journal to its profile log.
    await until(() => globSync(`${cwd}/profile/Default/Local Storage/leveldb/*.log`).some(file => readFileSync(file).includes(blob)), "journal flush");
    const session = await context.browser().newBrowserCDPSession();
    const { processInfo } = await session.send("SystemInfo.getProcessInfo");
    const pid = processInfo.find(p => p.type === "browser").id;
    assert.ok(readFileSync(`/proc/${pid}/cmdline`).includes(`--user-data-dir=${cwd}/profile`));
    const closed = new Promise(resolve => context.once("close", resolve));
    process.kill(pid, "SIGKILL");
    await closed;
    context = null;
    await kill(proxy);
    await kill(server);
    const initial = state();
    assert.equal(!!initial.browser, cut >= 2);
    assert.equal(!!initial.link, cut === 3);
    assert.equal(initial.cli, null);
    if (sampled) steps.push([initial.files, initial.edges, initial.attachments, saved.length]);
    sweep();
    const copies = globSync(`${cwd}/files/.quarantine/batch-*/${blob}`);
    for (const copy of copies) assert.deepEqual(readFileSync(copy), body);
    const row = [cut, peer, initial.files, initial.edges, saved.length, Number(existsSync(active)), copies.length];
    if (sampled) steps.push([Number(existsSync(active)), copies.length, state().attachments]);
    async function refuse(fault, expected) {
      await start(fault);
      const page = await tab(), box = await dialog(page);
      assert.deepEqual(await journal(page), saved);
      if (sampled && !fault) steps.push([Number(existsSync(active)),
        globSync(`${cwd}/files/.quarantine/batch-*/${blob}`).length, (await journal(page)).length]);
      const head = page.waitForResponse(r => r.request().method() === "HEAD" && r.url().includes(blob));
      const count = sends.length;
      await resume(box);
      const status = (await head).status();
      assert.equal(status, expected, `${fault}: expected ${expected}, got ${status}`);
      await box.getByText(/CANNOT VERIFY/).waitFor();
      assert.deepEqual(await journal(page), saved);
      assert.deepEqual(state(), initial);
      assert.equal(sends.length, count);
      if (sampled) steps.push([status, (await journal(page)).length, sends.length, Number(existsSync(active))]);
      await context.close();
      context = null;
      await kill(proxy);
      row.push(Number(status === expected));
    }
    if (cut === 1) {
      await refuse("", 404);
      await start("renamed");
      writeFileSync(`${cwd}/shared.bin`, body);
      const cli = run("nrc", cliArgs);
      await until(() => children.has(cli) && /^State:\s+T/m.test(readFileSync(`/proc/${proxy.pid}/status`, "utf8")), "replacement rename");
      await kill(cli);
      await kill(proxy);
      assert.deepEqual(readFileSync(active), body);
      if (sampled) steps.push([Number(existsSync(active)), state().files]);
      await refuse("confirm-file", 500);
      await refuse("confirm-directory", 500);
    } else {
      row.push(0, 0, 0);
      writeFileSync(`${cwd}/shared.bin`, body);
    }
    await start(peer === 1 ? "" : "hold-reply");
    const tabs = [await tab(), await tab()];
    const boxes = await Promise.all(tabs.map(dialog));
    const origin = process.hrtime.bigint(), events = [];
    const now = () => Number(process.hrtime.bigint() - origin);
    const ids = s => [s.browser, s.cli, s.link].map(id => id ? Number(BigInt(`0x${id}`)) : 0);
    function observe() {
      const start = now(), snapshot = state();
      events.push([4, start, now(), 0, ...ids(snapshot)]);
      return snapshot;
    }
    async function queue(page, i) {
      assert.deepEqual(await journal(page), saved);
      // Timestamp RPC invocation (before the send gate) and its correlated
      // success callback, not a broadcast, gate release or dialog close.
      let pending;
      await page.exposeFunction("rpcBoundary", (op, target, id, replay) => {
        const time = now();
        if (id === undefined) {
          assert.equal(pending, undefined);
          pending = [i + 1, time, 0, op, target];
        } else {
          assert.equal(pending[3], op);
          pending[2] = time;
          events.push([...pending, id, replay]);
          pending = undefined;
        }
      });
      await page.evaluate(() => {
        for (const [api, method, op, index] of [[NRCAssets, "sendCreateAsset", 30, 7], [NRCEdges, "sendCreateEdge", 40, 6]]) {
          const call = api[method];
          api[method] = function (...args) {
            const options = args[index];
            if (!options?.operationId) return call.apply(this, args);
            rpcBoundary(op, op === 40 ? Number(args[4]) : 0);
            args[index] = { ...options, onSuccess(detail) {
              const id = op === 30 ? detail.assetId ?? detail.asset.assetId : detail.edgeId ?? detail.edge.edgeId;
              rpcBoundary(op, 0, Number(id), Number(!!detail.replayed));
              options.onSuccess(detail);
            } };
            return call.apply(this, args);
          };
        }
      });
      await page.evaluate(installGate, { tab: i+1, slot: saved[0], fileURL: `${url}/files/${blob}` });
      await resume(boxes[i]);
      const log = await gateLog(page, 30);
      assert.deepEqual(log, [[i+1, 200, 1], [i+1, 30, 1]]);
      assert.ok(existsSync(active));
      if (sampled) steps.push(...log);
    }
    if (sampled) {
      for (const [i, page] of tabs.entries()) await queue(page, i);
    } else await Promise.all(tabs.map(queue));
    const cliStart = now();
    const cli = run("nrc", cut === 1 ? ["recovery", "retry", operation] : cliArgs, {}, "pipe");
    let stdout = "";
    cli.stdout.setEncoding("utf8").on("data", chunk => { stdout += chunk; });
    const exited = once(cli, "close").then(result => {
      const stop = now();
      assert.equal(result[0], 0, stdout);
      const reply = JSON.parse(stdout);
      assert.equal(reply.resource_type, "file");
      assert.equal(reply.operation, cut === 1 ? "committed" : "created");
      if (cut === 1) assert.equal(reply.details.operation_id, operation);
      events.push([3, cliStart, stop, 30, 0, reply.id, Number(!!reply.details?.replayed)]);
      return result;
    });
    if (peer === 1) assert.equal((await exited)[0], 0);
    else await until(() => existsSync(`${cwd}/reply-ready`), "CLI upload awaiting proxy response");
    async function checkpoint() {
      for (const page of tabs) assert.deepEqual(await journal(page), saved, "premature journal cleanup");
      return Number(!!observe().cli);
    }
    row.push(await checkpoint());
    if (sampled) {
      const peerState = state();
      steps.push([Number(!!peerState.cli), peerState.files, peerState.attachments]);
      for (const [i, page] of tabs.entries()) {
        await page.evaluate(() => release30());
        const log = await gateLog(page, 40);
        const created = state();
        const reply = events.find(e => e[0] === i+1 && e[3] === 30);
        assert.equal(reply[5], ids(created)[0]);
        assert.equal(reply[6], i, "expected a fresh create followed by a replay");
        steps.push([reply[0], Number(!!created.browser), created.files, created.attachments, reply[6]],
          [...log.at(-1), created.edges]);
      }
    } else await Promise.all(tabs.map(p => p.evaluate(() => release30())));
    if (cut !== 3) {
      await Promise.all(tabs.map(p => gateLog(p, 40)));
      if (peer === 3) {
        assert.equal(await checkpoint(), 0);
        proxy.stdin.end("1");
        assert.equal((await exited)[0], 0);
      }
      row.push(await checkpoint());
      if (sampled) {
        for (const [i, page] of tabs.entries()) {
          await page.evaluate(() => release40());
          await boxes[i].waitFor({ state: "detached" });
          const linked = state();
          const reply = events.find(e => e[0] === i+1 && e[3] === 40);
          assert.equal(reply[5], ids(linked)[2]);
          assert.equal(reply[6], i, "expected a fresh link followed by a replay");
          steps.push([reply[0], Number(!!linked.link), linked.edges, (await journal(page)).length, reply[6]]);
        }
      } else await Promise.all(tabs.map(p => p.evaluate(() => release40())));
    } else row.push(0); // No link barrier when the edge already exists.
    await Promise.all(boxes.map(b => b.waitFor({ state: "detached" })));
    for (const [i, page] of tabs.entries()) {
      const log = await gateLog(page, 30);
      assert.deepEqual(log.map(event => event[1]), cut === 3 ? [200, 30] : [200, 30, 40], `tab ${i+1} gates`);
    }
    if (peer === 2) {
      assert.ok(children.has(cli));
      assert.equal(observe().cli, null);
      proxy.stdin.end("1");
      assert.equal((await exited)[0], 0);
    }
    const final = state();
    histories.push({ cut, peer, company: Number(company), initial: ids(initial), final: ids(final),
      events: events.sort((a, b) => a[1] - b[1]) });
    assert.equal(final.matching, 2);
    assert.notEqual(final.browser, final.cli);
    assert.ok(final.link);
    assert.equal(readFileSync(`${cwd}/posts`).length, cut === 1 ? 3 : 2);
    for (const [op, id] of sends) {
      assert.equal(id, Buffer.from(op === 30 ? record.create : record.link).toString("hex"));
    }
    const pending = await journal(tabs[0]);
    assert.deepEqual(await journal(tabs[1]), pending);
    const downloaded = await download();
    if (sampled) steps.push([Number(downloaded), pending.length]);
    await context.close();
    context = null;
    let restored = 0;
    if (cut === 1) {
      await kill(proxy);
      await kill(server);
      // Simulate losing the active copy while retaining the original quarantine.
      assert.deepEqual(readFileSync(copies[0]), body);
      unlinkSync(active);
      if (sampled) steps.push([Number(existsSync(active)), Number(existsSync(copies[0]))]);
      const result = sweep();
      restored = Number(/restored=1\b/.test(result));
      assert.deepEqual(readFileSync(active), body);
      if (sampled) steps.push([Number(existsSync(active)), restored, state().attachments]);
      await start();
      assert.deepEqual(state(), final);
      assert.ok(await download());
    }
    assert.deepEqual(errors, []);
    return [...row, ...[30,40].map(op => sends.filter(([code]) => code === op).length),
      final.files, final.edges, final.attachments, pending.length, Number(downloaded), restored];
  } finally {
    await context?.close();
    await Promise.all([...children].map(kill));
    rmSync(cwd, { recursive: true });
  }
}

const rows = [], histories = [], steps = [], original = [];
if (process.argv[1] === import.meta.filename) {
  for (const cut of [1,2,3]) for (const peer of (cut === 3 ? [1,2] : [1,2,3])) {
    console.log("BrowserStorage", cut, peer);
    rows.push(await exercise(cut, peer));
    console.log(JSON.stringify(rows.at(-1)));
  }
  writeFileSync("rows.json", JSON.stringify(rows));
  writeFileSync("intervals.json", JSON.stringify(histories));
  writeFileSync("steps.json", JSON.stringify(steps));
  writeFileSync("original.json", JSON.stringify(original));
}
