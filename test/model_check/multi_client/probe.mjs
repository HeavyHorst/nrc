// Run only via run_multi_client.py against its disposable NRC fixture.
import assert from "node:assert/strict";
import { execFile, spawn } from "node:child_process";
import { once } from "node:events";
import { globSync } from "node:fs";
import { writeFile } from "node:fs/promises";
import { DatabaseSync } from "node:sqlite";
import { promisify } from "node:util";
import { chromium } from "playwright";

const { NRC_TEST_HTTP_PORT: port, NRC_TEST_CLI: binary, NRC_BROWSER_TRACE: trace } = process.env;
assert.match(port, /^\d+$/);
const url = `http://127.0.0.1:${port}`;
const env = { HOME: process.env.TMPDIR, XDG_CONFIG_HOME: `${process.env.TMPDIR}/.config` };
const cli = async (...args) => JSON.parse((await promisify(execFile)(binary, args, { env, timeout: 15000 })).stdout);
const browser = await chromium.launch();
const errors = [];

// Concurrent writes can share a transaction. Polling tasks after each frame
// would miss intermediate versions. Journal OLD/NEW on the disposable shard
// in the same transaction, so a rollback leaves no observable row.
function watchRace(workspace, id) {
  const key = Buffer.from(workspace), target = Buffer.alloc(8);
  target.writeBigUInt64BE(BigInt(id));
  const path = globSync(`${process.env.TMPDIR}/**/workspace.sqlite3`).find(path => {
    const db = new DatabaseSync(path, { readOnly: true });
    try { return db.prepare('SELECT 1 FROM tasks WHERE workspace=? AND id=?').get(key,target); }
    finally { db.close(); }
  });
  assert.ok(path);
  const db = new DatabaseSync(path);
  db.exec(`CREATE TABLE probe_writes(rank INTEGER PRIMARY KEY, workspace, target, prior, previous, title, stamp);
    CREATE TRIGGER probe_update AFTER UPDATE ON tasks BEGIN
      INSERT INTO probe_writes(workspace,target,prior,previous,title,stamp)
      VALUES(NEW.workspace,NEW.id,OLD.title,OLD.updated_at,NEW.title,NEW.updated_at);
    END`);
  return () => {
    try {
      const rows = db.prepare(`SELECT rank,cast(workspace AS TEXT) workspace,hex(target) target,
        cast(prior AS TEXT) prior,cast(previous AS TEXT) previous,cast(title AS TEXT) title,
        cast(stamp AS TEXT) stamp FROM probe_writes ORDER BY rank`).all();
      db.exec('DROP TRIGGER probe_update; DROP TABLE probe_writes');
      return rows;
    } finally { db.close(); }
  };
}

async function run(readFirst, ackFirst) {
  const workspace = `clients-${process.env.NRC_MUTANT || 'base'}-${Number(readFirst)}${Number(ackFirst)}`;
  await cli("config", "set", "server", `ws://127.0.0.1:${port}/`);
  await cli("config", "set", "workspace", workspace);
  const { id } = await cli("task", "create", "Rev0");
  const events = [], snapshots = [], marks = [];
  async function open(actor) {
    const context = await browser.newContext({ serviceWorkers: "block", viewport: { width: 1600, height: 1000 },
      extraHTTPHeaders: { "x-nrc-test-user": `writer${actor}` } });
    const page = await context.newPage();
    page.setDefaultTimeout(10000);
    page.on("pageerror", e => errors.push(e.message));
    await page.goto(`${url}/#workspace=${workspace}`);
    await page.waitForFunction(() => serverReady);
    await page.evaluate(id => {
      NRCTasks.showKanban(); setTaskGrouping("flat");
      window.record = () => NRCTasks.roomTasks.get(0n)?.get(BigInt(id));
      window.cell = () => document.querySelector(`#taskListBody tr[data-task-id="${id}"] .col-title`);
      window.inbox = []; window.acks = []; window.held = [];
      window.delivered = []; window.refreshes = [];
      window.merges = [];
      window.revision = () => record() ? String(record().updatedAt) : null;
      window.submit = n => NRCTasks.sendUpdateTask(0n, BigInt(id), `Rev${n}`, "", 255, "", 255, 255, "", 0n, 0n, [], "", {
        onSuccess: ({ task }) => acks.push(task.title), onError: error => { throw Error(error.message); },
      });
      const receive = ws.onmessage;
      ws.onmessage = function (event) {
        const view = new DataView(event.data), op = view.getUint16(0);
        if (window.deferRefresh && [Opcode.S_TaskQueryPage, Opcode.S_TaskListPage, Opcode.S_TaskListResponse].includes(op)) {
          refreshes.push(() => receive.call(this, event));
          return;
        }
        if ([131,136].includes(op)) {
          const { task, correlationId } = NRCFrames.decodeServerFrame(view);
          if (task?.id === BigInt(id)) {
            const row = [op, Number(task.title.slice(3)), String(task.updatedAt), correlationId];
            inbox.push(row);
            const dispatch = () => {
              const before = revision();
              receive.call(this, event);
              merges.push({ frame: row, before, revision: revision(), title: record()?.title });
              delivered.push(row);
            };
            if (window.pause === op && correlationId) {
              held.push(dispatch);
              return;
            }
            return dispatch();
          }
        }
        receive.call(this, event);
      };
    }, id);
    await page.waitForFunction(() => cell()?.title === "Rev0" && record()?.title === "Rev0");
    assert.equal(await page.evaluate(() => myNickname), `writer${actor}`);
    return page;
  }
  const [a,b] = await Promise.all([open(1),open(2)]);
  const pages = [a,b];
  const journal = !readFirst && !ackFirst && !process.env.NRC_MUTANT ? watchRace(workspace,id) : null;
  async function snapshot(page, event) {
    await page.waitForFunction(() => cell()?.checkVisibility() && cell().title === record()?.title);
    const state = await page.evaluate(() => [record().title, String(record().updatedAt), cell().title, cell().innerText]);
    assert.ok(state[3].includes(state[0]), JSON.stringify(state));
    snapshots.push({ event, actor: page === a ? "A" : "B", state });
    return Number(state[0].slice(3));
  }
  async function mark(event) {
    const [left,right] = await Promise.all(pages.map(page => page.evaluate(() => ({
      revision: revision(), ready: serverReady,
    }))));
    marks.push({event,left,right});
    if (!right.ready) {
      assert.equal(right.revision,null);
      events.push([event,await snapshot(a,event),0]);
      return;
    }
    const state = await Promise.all(pages.map(page => snapshot(page, event)));
    events.push([event, ...state]);
  }
  async function update(n) {
    const result = await cli("task", "update", String(id), "--title", `Rev${n}`);
    assert.equal(result.operation, "updated");
  }
  const seen = (page,n) => page.waitForFunction(n => record()?.title === `Rev${n}` &&
    delivered.some(([op, rev,, corr]) => op === 131 && rev === n && (n === 7 ? corr !== 0 : corr === 0)), n);
  const release = page => page.evaluate(() => { window.pause = 0; held.shift()(); });
  // All three clients have connected and prepared their updates before release.
  await Promise.all(pages.map((p,i) => p.evaluate(i => {
    const send = ws.send.bind(ws);
    ws.send = packet => {
      const v = new DataView(packet);
      if (v.getUint16(0) === 81 && v.getUint16(18) === 21) {
        window.go = () => { ws.send = send; send(packet); };
      } else send(packet);
    };
    window.corr = submit(i+1);
    if (!window.go) throw Error("Missing browser update");
  }, i)));
  const proc = spawn(binary, ["task","update",String(id),"--title","Rev3"], { env: { ...env, NRC_TEST_GATE: "1" } });
  const done = once(proc, "close");
  let result = "";
  proc.stdout.on("data", buf => result += buf);
  try {
    const [ready] = await Promise.race([once(proc.stderr,"data"), done.then(() => { throw Error(result); })]);
    assert.equal(ready.toString().trim(), "ready");
    const sends = pages.map(p => p.evaluate(() => go()));
    proc.stdin.end("g");
    await Promise.all(sends);
    assert.equal((await done)[0], 0, result);
    assert.equal(JSON.parse(result).operation, "updated");
  } finally { proc.stdin.end(); }
  const orders = await Promise.all(pages.map(async (page,i) => {
    await page.waitForFunction(() => inbox.filter(f => f[0] === 131).length === 3 && acks.length === 1);
    const { rows, own, ack } = await page.evaluate(() => ({ rows: inbox.filter(f => f[0] === 131), own: corr, ack: acks[0] }));
    assert.equal(ack, `Rev${i+1}`);
    for (const [,n,,correlation] of rows) assert.equal(correlation, n === i+1 ? own : 0);
    return rows.map(([,n,stamp]) => [n,stamp]);
  }));
  assert.deepEqual(orders[0], orders[1]);
  const order = orders[0].map(r => r[0]);
  assert.deepEqual([...order].sort(), [1,2,3]);
  const commits = journal?.();
  await mark(10);
  // Delay an exact read across a broadcast, or use the opposite order.
  await a.evaluate(id => {
    window.pause = 136;
    window.readId = NRCTasks.sendGetTask(0n, BigInt(id), { onSuccess: ({ task }) => { window.readTitle = task.title; } });
  }, id);
  await a.waitForFunction(() => held.length === 1);
  assert.deepEqual(await a.evaluate(() => inbox.at(-1).slice(0,2)), [136,order.at(-1)]);
  assert.ok(await a.evaluate(() => readId === inbox.at(-1)[3]));
  const read = async () => { await release(a); await mark(11); assert.equal(await a.evaluate(() => readTitle), `Rev${events.at(-1)[1]}`); };
  if (readFirst) await read();
  await update(4); await Promise.all(pages.map(p => seen(p,4))); await mark(12);
  if (!readFirst) await read();
  // Delay only application dispatch, never reorder bytes on the socket.
  await a.evaluate(() => { window.deferRefresh = true; window.pause = 131; window.fifth = submit(5); });
  await a.waitForFunction(() => held.length === 1 && inbox.at(-1)[3] === fifth);
  await seen(b,5); await mark(13);
  const resumeRefresh = () => a.evaluate(() => {
    window.deferRefresh = false;
    for (const deliver of refreshes.splice(0)) deliver();
  });
  const ack = async () => {
    const immediate = await a.evaluate(() => {
      const before = record().title;
      window.pause = 0; held.shift()();
      return [before, record().title, acks.length, acks.at(-1)];
    });
    assert.equal(immediate[0], ackFirst ? "Rev4" : "Rev6");
    assert.equal(immediate[1], ackFirst ? "Rev5" : "Rev6", "late ACK regressed cache");
    assert.deepEqual(immediate.slice(2), [2, immediate[1]]);
    if (ackFirst) await resumeRefresh();
    await mark(14);
  };
  if (ackFirst) await ack();
  await update(6);
  await Promise.all(pages.map(p => seen(p,6)));
  if (!ackFirst) await resumeRefresh();
  await mark(15);
  if (!ackFirst) await ack();
  const dispatch = await a.evaluate(() => delivered.slice());
  const readFrame = dispatch.findIndex(f => f[0] === 136);
  const index = n => dispatch.findIndex(f => f[0] === 131 && f[1] === n);
  assert.ok(readFrame >= 0 && index(4) >= 0 && index(5) >= 0 && index(6) >= 0);
  assert.equal(readFrame < index(4), readFirst);
  assert.equal(index(5) < index(6), ackFirst);
  assert.equal(events.at(-1)[1], 6, "late ACK regressed cache");
  const merges = await Promise.all(pages.map(page => page.evaluate(() => merges)));
  await b.evaluate(() => new Promise(resolve => { ws.addEventListener("close", () => resolve(), { once: true }); ws.close(); }));
  await b.waitForFunction(() => !serverReady && !record());
  await mark(16);
  await a.evaluate(() => submit(7)); await seen(a,7);
  await update(8); await seen(a,8);
  assert.ok(await b.evaluate(() => !serverReady && !record() && !inbox.some(f => f[1] >= 7)));
  await mark(17);
  await b.evaluate(() => connectWebSocket());
  await b.waitForFunction(() => serverReady && record()?.title === "Rev8" && cell()?.title === "Rev8");
  await mark(18);
  const current = await cli("task","get",String(id));
  assert.equal(current.id,id);
  assert.deepEqual(errors, []);
  const writes = await a.evaluate(() => inbox.filter(f => f[0] === 131));
  assert.deepEqual(writes.map(f => f[1]), [...order,4,5,6,7,8]);
  for (let i=1; i<writes.length; i++) assert.ok(BigInt(writes[i][2]) > BigInt(writes[i-1][2]));
  for (const { state: [title,stamp] } of snapshots) assert.ok(writes.some(f => `Rev${f[1]}` === title && f[2] === stamp));
  await Promise.all(pages.map(p => p.context().close()));
  return { workspace, id, events, writes, commits, dispatch, snapshots, marks, merges, cli: current.title };
}
try {
  const rows = [];
  for (const readFirst of [false,true]) {
    for (const ackFirst of [false,true]) rows.push(await run(readFirst, ackFirst));
  }
  await writeFile(trace, JSON.stringify(rows)+"\n");
} finally { await browser.close(); }
