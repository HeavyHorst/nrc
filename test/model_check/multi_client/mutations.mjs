// The CLI commits before the browser send, after its ACK, or while the ACK is held.
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { globSync } from 'node:fs';
import { writeFile } from 'node:fs/promises';
import { DatabaseSync } from 'node:sqlite';
import { chromium } from 'playwright';

const { NRC_TEST_HTTP_PORT: port, NRC_TEST_CLI: binary, NRC_BROWSER_TRACE: trace, TMPDIR } = process.env;
assert.match(port, /^\d+$/);
const workspace = `mixed-${process.env.NRC_MUTANT || 'base'}`;
const env = { HOME: TMPDIR, XDG_CONFIG_HOME: `${TMPDIR}/.config` };
const cli = async (...args) => JSON.parse((await promisify(execFile)(binary, args, { env, timeout: 15000 })).stdout);
await cli('config', 'set', 'server', `ws://127.0.0.1:${port}/`);
await cli('config', 'set', 'workspace', workspace);
const browser = await chromium.launch();
const errors = [];
function persisted(id) {
  const target = Buffer.alloc(8);
  target.writeBigUInt64BE(BigInt(id));
  for (const path of globSync(`${TMPDIR}/**/workspace.sqlite3`)) {
    const db = new DatabaseSync(path,{readOnly:true});
    try {
      const row = db.prepare(`SELECT cast(workspace AS TEXT) workspace,hex(id) target,
        cast(title AS TEXT) title,status,cast(updated_at AS TEXT) stamp FROM tasks WHERE workspace=? AND id=?`)
        .get(Buffer.from(workspace),target);
      if (row) return row;
    } finally { db.close(); }
  }
  throw Error(`Missing task ${id}`);
}
async function open(actor) {
  const context = await browser.newContext({ serviceWorkers: 'block', viewport: { width: 1600, height: 1000 },
    extraHTTPHeaders: { 'x-nrc-test-user': actor } });
  const page = await context.newPage();
  page.setDefaultTimeout(10000);
  page.on('pageerror', e => errors.push(e.message));
  await page.goto(`http://127.0.0.1:${port}/#workspace=${workspace}`);
  await page.waitForFunction(() => serverReady);
  await page.evaluate(() => {
    NRCTasks.showKanban(); setTaskGrouping('flat');
    window.task = () => NRCTasks.roomTasks.get(0n)?.get(target);
    window.row = () => document.querySelector(`#taskListBody tr[data-task-id="${target}"]`);
    window.code = t => t ? Number(t.title.slice(3))*10 + t.status + 1 : 0;
    window.drawn = () => {
      const t = task(), tr = row();
      if (!t) return !tr;
      const title = tr?.querySelector('.col-title > nrc-inline-field .inline-field-value');
      const status = tr?.querySelector('.task-row-status');
      return title?.checkVisibility() && title.innerText.trim() === t.title &&
        status?.checkVisibility() && status.textContent === NRCTasks.TaskStatusNames[t.status];
    };
    // Exact reads have no originOpcode in pendingTaskRpcs. Join each entry
    // to the actual request on the wire, not just its position in the map.
    const sentReads = new Map(), send = ws.send.bind(ws);
    ws.send = packet => {
      const view = new DataView(packet);
      if (view.getUint16(0) === Opcode.C_GetTask) {
        sentReads.set(view.getUint32(18), {op:view.getUint16(0), target:view.getBigUint64(10)});
      }
      send(packet);
    };
    const receive = ws.onmessage;
    ws.onmessage = function(event) {
      const view = new DataView(event.data), op = view.getUint16(0);
      if (window.deferred && [Opcode.S_TaskQueryPage,Opcode.S_TaskListPage,Opcode.S_TaskListResponse].includes(op)) {
        deferred.push(() => receive.call(this,event));
        return;
      }
      if ([131,132,133,136].includes(op)) {
        const f = NRCFrames.decodeServerFrame(view);
        if (window.target && (f.taskId ?? f.task?.id) === target) {
          const entry = [op, f.correlationId, f.task ? code(f.task) : f.status ?? 0];
          arrived.push(entry);
          const apply = () => {
            const previous = new Set(pendingTaskRpcs.keys());
            const before = code(task()), stamp = f.task && String(f.task.updatedAt);
            receive.call(this,event);
            const reads = [...pendingTaskRpcs].filter(([cid,r]) => !previous.has(cid) && r.taskId === target);
            const pending = [];
            for (const [cid,r] of pendingTaskRpcs) {
              const wire = sentReads.get(cid);
              if (r.taskId === target || wire?.target === target) {
                pending.push([cid,String(r.taskId),r.originOpcode ?? wire?.op,String(wire?.target ?? r.taskId)]);
              }
            }
            samples.push({frame:entry, before, stamp, revision:String(task()?.updatedAt), cache:code(task()),
              reads:reads.map(([cid]) => cid), pending, results:results.slice()});
            dispatched.push(entry);
          };
          if (window.deferred && op === 136) { deferred.push(apply); return; }
          if (f.correlationId && op === window.hold) { window.release = apply; return; }
          return apply();
        }
      }
      receive.call(this,event);
    };
  });
  assert.equal(await page.evaluate(() => myNickname),actor);
  return page;
}

try {
  const pages = await Promise.all(['writer1','writer2'].map(open));
  const [a,b] = pages;
  const rows = [];
  const cases = [131,133].flatMap(l => [132,133,131].flatMap(r => [1,0,2].map(m => [l,r,m,false])));
  cases.push([131,133,1,true]);
  for (const [local,remote,mode,partial] of cases) {
    const { id } = await cli('task','create','Rev1');
    await Promise.all(pages.map(async page => {
      await page.evaluate(id => {
        window.target = BigInt(id); window.arrived = []; window.dispatched = []; window.samples = [];
        window.hold = 0; window.release = null; window.results = [];
      },id);
      await page.waitForFunction(() => code(task()) === 11 && drawn());
    }));
    if (partial) await Promise.all(pages.map(page => page.evaluate(hold => new Promise((resolve,reject) => {
      // A loaded active window keeps the old title when a move changes only status.
      NRCTasks.sendListTasksPaged(0n,7,100,null,null,{
        onSuccess() { if (hold) window.deferred = []; resolve(); }, onError: reject,
      });
    }),page === a)));
    const seed = partial ? persisted(id) : undefined;
    const corr = await a.evaluate(([local,mode]) => {
      if (mode === 1) window.hold = local;
      if (mode === 2) {
        const send = ws.send.bind(ws);
        ws.send = packet => {
          if (new DataView(packet).getUint16(0) !== 81) return send(packet);
          ws.send = send; window.release = () => send(packet);
        };
      }
      const options = {
        onSuccess: f => results.push([f.correlationId, local === 131 ? code(f.task) : f.status+1]),
        onError: f => results.push([f.correlationId, 0, f.message]),
      };
      return local === 131 ? NRCTasks.sendUpdateTask(0n,target,'Rev2','',255,'',255,255,'',0n,0n,[],'',options)
        : NRCTasks.sendMoveTask(0n,target,1,options);
    },[local,mode]);
    assert.ok(corr);
    if (mode !== 0) await a.waitForFunction(() => !!window.release);
    if (mode === 0) await a.waitForFunction(() => results.length === 1);
    if (mode !== 2) await b.waitForFunction(op => dispatched.some(f => f[0] === op),local);
    // No CLI move yet: bind the intermediate SQLite row to the held ACK,
    // the still-pending local request and the peer's first dispatch.
    const commit = partial ? {seed, db:persisted(id), corr, held:await a.evaluate(cid => ({
      arrived, dispatched, cache:code(task()), revision:String(task()?.updatedAt),
      target:String(pendingTaskRpcs.get(cid)?.taskId), opcode:pendingTaskRpcs.get(cid)?.originOpcode,
    }),corr)} : undefined;
    const args = remote === 132 ? ['delete',String(id)] : remote === 133 ? ['move',String(id),'progress']
      : ['update',String(id),'--title','Rev3','--status','progress'];
    await cli('task',...args);
    await a.waitForFunction(op => dispatched.some(f => f[0] === op && !f[1]),remote);
    if (remote === 133) await a.waitForFunction(() => task()?.status === 2);
    if (local === 131 && remote === 133 && mode === 1 && !partial) {
      await a.waitForFunction(() => dispatched.some(([op,,v]) => op === 136 && v === 23));
    }
    const [before,after] = await a.evaluate(mode => {
      const before = code(task());
      if (mode !== 0) { window.hold = 0; release(); }
      return [before,code(task())];
    },mode);
    if (mode === 1 && remote === 132) assert.equal(after,0,'late ACK resurrected deleted task');
    if (mode === 1 && remote !== 132) assert.equal(after % 10,3,'late ACK regressed status');
    if (partial) {
      assert.deepEqual([before,after],[13,13]);
      await a.evaluate(() => {
        const queue = deferred; window.deferred = null;
        for (const apply of queue) apply();
      });
    }
    await a.waitForFunction(() => results.length === 1);
    const rejected = mode === 2 && remote === 132;
    const order = rejected ? [remote] : mode === 2 ? [remote,local] : [local,remote];
    await b.waitForFunction(n => dispatched.filter(f => f[0] !== 136).length >= n,order.length);
    const states = await Promise.all(pages.map(async page => {
      await page.waitForFunction(deleted => !!task() !== deleted && drawn(),remote === 132);
      return page.evaluate(() => ({ value: code(task()), arrived, dispatched, results, samples }));
    }));
    const peer = states[1].dispatched.filter(f => f[0] !== 136);
    const mine = [local,0,local === 133 ? 1 : mode === 2 ? 23 : 21];
    const theirs = [remote,0,remote === 131 ? 33 : remote === 133 ? 2 : 0];
    assert.deepEqual(peer,rejected ? [theirs] : mode === 2 ? [theirs,mine] : [mine,theirs]);
    const mutations = frames => frames.filter(f => f[0] !== 136).map(f => f.slice(0,2));
    const frames = rejected ? [[remote,0]] : [[local,corr],[remote,0]];
    assert.deepEqual(mutations(states[0].arrived),mode === 2 ? frames.toReversed() : frames);
    assert.deepEqual(mutations(states[0].dispatched),mode === 0 ? frames : frames.toReversed());
    assert.equal(states[0].results.length,1);
    const [[reply,value,error]] = states[0].results;
    assert.equal(reply,corr);
    if (!value) assert.match(error,/task not found/i);
    assert.deepEqual(errors,[]);
    rows.push({ workspace,id,local,remote,mode,partial,commit,before,after,states,value,peer:peer.map(f => f[2]) });
  }
  await writeFile(trace, JSON.stringify(rows)+'\n');
} finally { await browser.close(); }
