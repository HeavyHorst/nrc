// Disposable browser fixture only. Delay handler dispatch, never socket bytes.
import assert from 'node:assert/strict';
import { globSync } from 'node:fs';
import { writeFile } from 'node:fs/promises';
import { DatabaseSync } from 'node:sqlite';
import { chromium } from 'playwright';

const { NRC_TEST_HTTP_PORT: port, NRC_BROWSER_TRACE: trace, NRC_MUTANT: mutant } = process.env;
assert.match(port, /^\d+$/);
const browser = await chromium.launch();
const errors = [];

// One snapshot after both handlers and before releasing any later ACKs.
// The surviving second note identifies the shard even after a delete.
function remoteStore(workspace, ids) {
  const keys = ids.map(id => {
    const key = Buffer.alloc(8);
    key.writeBigUInt64BE(BigInt(id));
    return key;
  });
  for (const path of globSync(`${process.env.TMPDIR}/**/workspace.sqlite3`)) {
    const db = new DatabaseSync(path,{readOnly:true});
    try {
      const row = db.prepare(`SELECT CAST(root.preview AS TEXT) AS preview,
          child.id IS NOT NULL AS child, link.id IS NOT NULL AS edge
        FROM assets other
        LEFT JOIN assets root ON root.workspace=other.workspace AND root.id=?
        LEFT JOIN assets child ON child.workspace=other.workspace AND child.id=?
        LEFT JOIN edges link ON link.workspace=other.workspace AND link.id=?
        WHERE other.workspace=? AND other.id=?`).get(keys[0],keys[2],keys[3],Buffer.from(workspace),keys[1]);
      if (row) return row;
    } finally { db.close(); }
  }
  throw Error(`Missing graph ${workspace}`);
}

async function open(workspace, actor) {
  const context = await browser.newContext({ serviceWorkers: 'block', extraHTTPHeaders: { 'x-nrc-test-user':actor } });
  const page = await context.newPage();
  page.setDefaultTimeout(12000);
  page.on('pageerror', e => errors.push(e.message));
  await page.goto(`http://127.0.0.1:${port}/#workspace=${workspace}`);
  await page.waitForFunction(() => serverReady);
  await page.evaluate(() => {
    window.rpc = send => new Promise((resolve,reject) => send({ onSuccess:resolve, onError:reject }));
    window.note = title => rpc(o => NRCAssets.sendCreateAsset(0n,5,0,0n,JSON.stringify({title}),title,0,o));
    window.edit = (title,o) => NRCAssets.sendUpdateAsset(0n,rootId,JSON.stringify({title}),title,5,0,o);
    window.record = id => NRCAssets.roomAssets.get(0n)?.get(id);
    window.logFrames = []; window.held = []; window.answers = [];
    const receive = ws.onmessage;
    ws.onmessage = function(event) {
      const view = new DataView(event.data), op = view.getUint16(0);
      if (op === 143 && window.readCid) {
        const {asset,correlationId} = NRCFrames.decodeServerFrame(view);
        if (correlationId === readCid) {
          const start = snapshot();
          receive.call(this,event);
          window.readSample = {start,end:snapshot(),frame:[op,Number(asset.assetId),correlationId],
            answer:window.readAnswer,pending:pendingAssetRpcByCorrelation.has(correlationId)};
          return;
        }
      }
      if (window.deferredReads && [143,144,145].includes(op)) {
        deferredReads.push(() => receive.call(this,event));
        return;
      }
      if (![140,141,142,150,151].includes(op)) return receive.call(this,event);
      const f = NRCFrames.decodeServerFrame(view);
      const id = f.asset?.assetId ?? f.assetId ?? f.edge?.edgeId ?? f.edgeId;
      const frame = [op,Number(id),f.correlationId];
      const apply = () => {
        const remote = window.remoteFrames;
        const start = remote && snapshot();
        receive.call(this,event);
        logFrames.push(frame);
        if (remote) remote.push({frame,start,end:snapshot(),dead:[rootId,childId].map(id =>
          Number(!!assetMutationVersions.get(assetMutationKey(0n,id))?.deleted)).concat(Number(deletedEdges.has(`0:${linkId}`)))});
        if (window.linkId && id === rootId && !window.pauseGraph && f.correlationId) window.immediate = snapshot();
      };
      if (window.pauseGraph && f.correlationId) held.push({ frame, apply });
      else apply();
    };
    window.snapshot = () => {
      const root = record(rootId), child = record(childId);
      const linked = id => NRCEdges.roomEdgesByEntity.get(0n)?.get(`asset:${id}`)?.has(linkId) ?? false;
      return [root ? Number(JSON.parse(root.preview).title.slice(3)) : 0,Number(!!child),
        NRCAssets.getAssetCommentCount(0n,rootId),Number(!!NRCEdges.getEdge(0n,linkId)),
        Number(linked(rootId)),Number(linked(otherId)),Number(!!record(otherId))];
    };
  });
  assert.equal(await page.evaluate(() => myNickname),actor);
  return page;
}

async function run(action, cut) {
  const workspace = `graph-${mutant || 'base'}-${action}-${cut}`;
  const pages = await Promise.all(['writer1','writer2'].map(actor => open(workspace,actor)));
  const [a,b] = pages;
  const ids = await a.evaluate(async () => [Number((await note('Rev1')).asset.assetId),Number((await note('Rev9')).asset.assetId)]);
  for (const p of pages) {
    await p.evaluate(ids => { [window.rootId,window.otherId] = ids.map(BigInt); },ids);
    await p.waitForFunction(() => record(rootId) && record(otherId) && logFrames.length === 2);
  }
  const sent = await a.evaluate(cut => {
    window.pauseGraph = true;
    if (cut === 1) window.deferredReads = [];
    const options = { onSuccess: d => answers.push([d.correlationId, d.asset?.preview ?? '', Number(d.edge?.edgeId ?? 0)]),
      onError: d => answers.push([d.correlationId,d.message]) };
    return [edit('Rev2',options), NRCAssets.sendCreateAssetComment(0n,rootId,'reply',options),
      NRCEdges.sendCreateEdge(0n,1,rootId,1,otherId,2,options)];
  },cut);
  await a.waitForFunction(() => held.length === 3);
  await b.waitForFunction(() => logFrames.length === 5);
  const pending = await a.evaluate(() => held.map(h => h.frame));
  assert.deepEqual(pending.map(f => f[0]),[141,140,150]);
  assert.deepEqual(pending.map(f => f[2]),sent);
  assert.equal(pending[0][1],ids[0]);
  ids.push(pending[1][1],pending[2][1]);
  for (const p of pages) await p.evaluate(ids => { [window.childId,window.linkId] = ids.slice(2).map(BigInt); },ids);
  assert.deepEqual(await b.evaluate(() => snapshot()),[2,1,1,1,1,1,1]);
  const release = n => a.evaluate(({n,sent}) => held.splice(0,n).map(h => {
    const start = snapshot();
    const count = answers.length;
    h.apply();
    if (answers.length !== count + 1 || answers[count][0] !== h.frame[2]) throw Error('missing synchronous graph callback');
    // Sample the production RPC tables, not the harness's held-frame queue.
    const pending = sent.map((cid,i) => Number((i === 2 ? pendingEdgeRpcByCorrelation : pendingAssetRpcByCorrelation).has(cid)));
    return { start, end:snapshot(), pending, answer:answers[count] };
  }),{n,sent});
  const steps = await release(cut);
  if (action === 3) {
    // Both sockets have the complete graph. Compete for the same edge,
    // directly and through deletion of its endpoint.
    await a.evaluate(() => { window.pauseGraph = false; });
    const origin = process.hrtime.bigint(), intervals = [];
    const measure = async (i,fn) => {
      const span = [i+1,Number(process.hrtime.bigint()-origin)];
      intervals.push(span);
      const result = await pages[i].evaluate(fn);
      span.push(Number(process.hrtime.bigint()-origin));
      return result;
    };
    const replies = await Promise.all([
      measure(0,() => rpc(o => NRCEdges.sendDeleteEdge(0n,linkId,o))
        .then(d => [d.correlationId,Number(d.edgeId)],d => [d.correlationId,0,d.message])),
      measure(1,() => rpc(o => NRCAssets.sendDeleteAsset(0n,rootId,o)).then(d => [d.correlationId,Number(d.assetId)])),
    ]);
    const reads = await Promise.all(pages.map((_,i) => measure(i,async () => {
      const {edges} = await NRCEdges.requestAllEdges(0n);
      return [edges.length,...snapshot()];
    })));
    assert.deepEqual(errors,[]);
    await Promise.all(pages.map(p => p.context().close()));
    return {workspace,ids,action,cut,intervals,replies,reads};
  }
  // Ask for the child while its creation ACK is still held. Sample only
  // the matching full-asset dispatch, not an inferred background read.
  let read;
  if (cut === 1) {
    await a.evaluate(() => {
      window.readCid = NRCAssets.sendGetAsset(0n,childId,{onSuccess:d => {
        window.readAnswer = [d.correlationId,Number(d.asset.assetId),d.asset.preview];
      }});
    });
    await a.waitForFunction(() => window.readSample);
    read = await a.evaluate(() => {
      const queue = deferredReads;
      window.deferredReads = null;
      queue.forEach(apply => apply());
      return {cid:readCid,...readSample};
    });
  }
  for (const p of pages) await p.evaluate(() => { window.remoteFrames = []; });
  const remoteCid = await b.evaluate(action => rpc(o => action === 1 ? edit('Rev3',o) : NRCAssets.sendDeleteAsset(0n,rootId,o)).then(d => d.correlationId),action);
  await a.waitForFunction(action => logFrames.some(([op,id]) => op === (action === 1 ? 141 : 142) && id === Number(rootId) &&
    logFrames.some(([kind,,corr]) => kind === op && !corr)),action);
  const remoteSamples = await Promise.all(pages.map(p => p.evaluate(() => {
    const frames = remoteFrames;
    window.remoteFrames = null;
    return frames;
  })));
  const before = await a.evaluate(() => snapshot());
  const remoteDb = remoteStore(workspace,ids);
  steps.push(...await release(3-cut));
  const [writer,peer] = await Promise.all(pages.map(p => p.evaluate(() => ({ state:snapshot(), frames:logFrames, answers, immediate:window.immediate }))));
  const gone = action === 2;
  const final = gone ? [0,0,0,0,0,0,1] : [3,1,1,1,1,1,1];
  assert.deepEqual(peer.immediate,final,'peer retained stale graph state');
  if (gone && !cut) assert.deepEqual(steps[0].end,final,'late graph ACK restored deleted records');
  assert.deepEqual(writer.state,final);
  assert.deepEqual(peer.state,final);
  const [root,other,child,link] = ids;
  const setup = [[140,root],[140,other]];
  const remote = gone ? [[151,link],[142,child],[142,root]] : [[141,root]];
  const broadcast = pair => [...pair,0];
  assert.deepEqual(writer.frames.slice(2),[...pending.slice(0,cut),...remote.map(broadcast),...pending.slice(cut)]);
  assert.deepEqual(peer.frames.slice(0,-1),[...setup,...pending.map(f => f.slice(0,2)),...remote.slice(gone ? 1 : 0,-1)].map(broadcast));
  assert.deepEqual(peer.frames.at(-1).slice(0,2),remote.at(-1));
  assert.ok(peer.frames.at(-1)[2]);
  const success = [[JSON.stringify({title: !cut && !gone ? 'Rev3' : 'Rev2'}),0],['reply',0],['',link]];
  assert.deepEqual(writer.answers,sent.map((cid,i) => [cid,...(gone && i >= cut ?
    [i === 2 ? 'Edge no longer exists' : 'Asset no longer exists'] : success[i])]));
  assert.deepEqual(errors,[]);
  await Promise.all(pages.map(p => p.context().close()));
  return {workspace,ids,action,cut,before,steps,writer,peer,sent,read,remoteCid,remoteSamples,remoteDb};
}
try {
  const rows = [];
  for (const action of [2,1]) for (const cut of [0,1,2,3]) rows.push(await run(action,cut));
  rows.push(await run(3,3));
  await writeFile(trace,JSON.stringify(rows)+'\n');
} finally { await browser.close(); }
