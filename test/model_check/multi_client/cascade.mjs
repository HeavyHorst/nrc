// Only run against browser_fixture.local_server. Each workspace has two independent sockets.
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { writeFile } from 'node:fs/promises';
import { chromium } from 'playwright';

const { NRC_TEST_HTTP_PORT: port, NRC_BROWSER_TRACE: trace, NRC_TEST_CLI: cli, NRC_MUTANT: mutant, TMPDIR } = process.env;
assert.match(port, /^\d+$/);
const browser = await chromium.launch();
const errors = [];
const url = `http://127.0.0.1:${port}`;

async function open(workspace, actor, route) {
  const context = await browser.newContext({ serviceWorkers: 'block', extraHTTPHeaders: { 'x-nrc-test-user': actor } });
  const p = await context.newPage();
  if (route) await p.routeWebSocket('**/*', route);
  p.setDefaultTimeout(12000);
  p.on('pageerror', e => errors.push(e.message));
  await p.goto(`${url}/#workspace=${workspace}`);
  await p.waitForFunction(() => serverReady);
  await p.evaluate(() => {
    window.rpc = send => new Promise((onSuccess,onError) => send({onSuccess,onError}));
    window.task = title => rpc(o => NRCTasks.sendCreateTask(0n,title,'',128,0,'',0n,[],1,0,'',o));
    window.asset = id => NRCAssets.roomAssets.get(0n)?.get(id);
    window.getTaskRow = id => NRCTasks.roomTasks.get(0n)?.get(id);
    window.deliveries = []; window.held = []; window.replies = [];
    window.watchStartup = read => {
      const socket = ws, start = initializeSession;
      window.atReady = window.readyView = null;
      socket.addEventListener('message', event => {
        if (NRCFrames.opcode(new DataView(event.data)) === Opcode.S_ServerReady) window.atReady = read();
      }, {capture:true});
      // ServerReady can precede identity resolution. Sample the synchronous
      // startup work before any of its read responses can reach the client.
      window.initializeSession = function() {
        window.initializeSession = start;
        if (socket !== ws || !serverReady || !window.atReady) throw new Error('unexpected session start');
        const pending = start();
        window.readyView = read();
        return pending;
      };
    };
    window.observe = () => {
      const member = (key,id) => NRCEdges.roomEdgesByEntity.get(0n)?.get(key)?.has(id);
      return [!!getTaskRow(root),!!asset(parentId),!!asset(child),!!NRCEdges.getEdge(0n,direct),!!NRCEdges.getEdge(0n,deep),
        !!asset(peer),!!getTaskRow(control),getTaskRow(control)?.title === 'Changed',
        !!member(`task:${root}`,direct),!!member(`asset:${peer}`,direct),!!member(`asset:${peer}`,deep),!!member(`asset:${child}`,deep),
        NRCAssets.getCommentCount(0n,root),NRCAssets.getAssetCommentCount(0n,parentId),!!asset(docId),
        asset(parentId)?.preview === 'Edited',NRCAssets.getAssetCommentCount(0n,docId)].map(Number);
    };
    window.refreshGraph = async () => {
      await Promise.all([NRCTasks.requestTasksByIds(0n,[root,control]),
        NRCAssets.requestAssetsByIds(0n,[parentId,child,peer,docId],{force:true}),NRCEdges.requestAllEdges(0n)]);
      return observe();
    };
    window.watch = () => {
      const socket = ws, receive = socket.onmessage;
      socket.onmessage = function(event) {
        const view = new DataView(event.data), op = view.getUint16(0);
        if (window.stopped) return;
        if (![131,132,140,141,142,150,151].includes(op)) return receive.call(this,event);
        const f = NRCFrames.decodeServerFrame(view);
        const id = f.task?.id ?? f.taskId ?? f.asset?.assetId ?? f.assetId ?? f.edge?.edgeId ?? f.edgeId;
        const apply = () => {
          const before = observe();
          receive.call(socket,event);
          const state = observe();
          deliveries.push({op,id:Number(id),cid:f.correlationId,before,state});
          return state;
        };
        if (window.delay && f.correlationId && [140,141,150].includes(op)) {
          held.push({op,id,cid:f.correlationId,apply});
          return;
        }
        apply();
        if (deliveries.length === window.cut) {
          window.closingView = observe();
          window.stopped = true;
          socket.close();
        }
      };
    };
  });
  assert.equal(await p.evaluate(() => myNickname), actor);
  return p;
}

function batch(workspace, ids, rollback) {
  const options = {env:{ HOME:TMPDIR, XDG_CONFIG_HOME:`${TMPDIR}/.config` },encoding:'utf8',timeout:15000};
  execFileSync(cli,['config','set','server',`ws://127.0.0.1:${port}/`],options);
  execFileSync(cli,['config','set','workspace',workspace],options);
  const operations = [{op:'task.update',id:ids[1],title:'Changed'},{op:'task.delete',id:ids[0]}];
  const result = spawnSync(cli,['batch','apply','--atomic'],{...options,input:JSON.stringify({operations})});
  assert.equal(result.status,Number(rollback),result.stderr + result.stdout);
  const reply = JSON.parse(result.stdout);
  assert.equal(reply.atomic,true);
  assert.equal(reply.committed,!rollback);
  assert.deepEqual(reply.results.map(r => [r.index,r.op,r.ok]),[[0,'task.update',!rollback],[1,'task.delete',!rollback]]);
  if (rollback) {
    assert.equal(reply.failed_operation,1);
    assert.equal(reply.results[0].skipped,true);
    assert.equal(reply.results[1].error.code,'transaction_rejected');
  } else assert.deepEqual(reply.results.map(r => r.id),[ids[1],ids[0]]);
  return reply;
}

async function survivingInspector() {
  const a = await open('cascade-survivor','writer1');
  const b = await open('cascade-survivor','writer2');
  const root = await a.evaluate(async () => {
    const doomed = (await task('Doomed')).task.id, kept = (await task('Kept')).task.id;
    const note = async (parent,title) => (await rpc(o => NRCAssets.sendCreateAsset(0n,5,parent ? 1 : 0,parent,JSON.stringify({title}),title,0,o))).asset.assetId;
    const peer = await note(0n,'Inspector');
    window.keptNote = await note(kept,'Kept note');
    window.goneNote = await note(doomed,'Gone note');
    const link = async id => (await rpc(o => NRCEdges.sendCreateEdge(0n,2,id,1,peer,2,o))).edge.edgeId;
    window.keptEdge = await link(kept);
    window.goneEdge = await link(doomed);
    NRCNotes.showNotesView();
    await NRCInspector.openEntity({type:'note',id:peer});
    window.rendered = () => ({
      links:[...document.querySelectorAll('#noteLinksList [data-edge-id]')].map(e => e.dataset.edgeId).sort(),
      kept:document.querySelector('#notesList').textContent.includes('Kept note'),
      gone:document.querySelector('#notesList').textContent.includes('Gone note'),
    });
    return [doomed,kept];
  });
  await a.waitForFunction(() => rendered().links.length === 2 && rendered().kept && rendered().gone);
  await a.evaluate(() => ws.close());
  await a.waitForFunction(() => !serverReady);
  await b.evaluate(id => rpc(o => NRCTasks.sendDeleteTask(0n,id,o)).then(() => true),root[0]);
  await a.evaluate(() => connectWebSocket());
  await a.waitForFunction(() => serverReady && asset(keptNote) && !asset(goneNote) && rendered().kept && !rendered().gone && rendered().links.length === 1);
  const state = await a.evaluate(() => ({...rendered(),expected:String(keptEdge),hashRoute:!!parseInspectorRouteFromHash()}));
  assert.deepEqual(state.links,[state.expected]);
  assert.equal(state.hashRoute,false);
  await a.evaluate(() => NRCInspector.openEntity({type:'note',id:keptNote}));
  await a.waitForFunction(() => NRCNotes.getCurrentNote()?.assetId === keptNote && NRCInspector.current()?.id === keptNote);
  await a.evaluate(() => ws.close());
  await a.waitForFunction(() => !serverReady);
  await b.evaluate(id => rpc(o => NRCTasks.sendDeleteTask(0n,id,o)).then(() => true),root[1]);
  await a.evaluate(() => connectWebSocket());
  await a.waitForFunction(() => serverReady && !asset(keptNote) && !rendered().kept &&
    NRCNotes.getCurrentNote()?.assetId !== keptNote && NRCInspector.current()?.id !== keptNote);
  state.selectedChildRemoved = true;
  assert.deepEqual(errors,[]);
  await writeFile(trace,JSON.stringify(state));
}

async function run(mode, cut = 0) {
  const workspace = `cascade-${mutant || 'base'}-${mode}-${cut}`;
  const pages = await Promise.all(['writer1','writer2'].map(actor => open(workspace,actor)));
  const [a,b] = pages;
  const ids = await a.evaluate(async () => {
    const root = (await task('Root')).task.id, control = (await task('Original')).task.id;
    const peer = (await rpc(o => NRCAssets.sendCreateAsset(0n,5,0,0n,'{"title":"Peer"}','Peer',0,o))).asset.assetId;
    const parent = (await rpc(o => NRCAssets.sendCreateComment(0n,root,'Parent',o))).asset.assetId;
    const direct = (await rpc(o => NRCEdges.sendCreateEdge(0n,2,root,1,peer,2,o))).edge.edgeId;
    const child = (await rpc(o => NRCAssets.sendCreateAssetComment(0n,parent,'Child',o))).asset.assetId;
    const deep = (await rpc(o => NRCEdges.sendCreateEdge(0n,1,peer,1,child,2,o))).edge.edgeId;
    const doc = (await rpc(o => NRCAssets.sendCreateAsset(0n,2,2,child,'Document','Body',0,o))).asset.assetId;
    return [root,control,peer,parent,direct,child,deep,doc].map(Number);
  });
  for (const p of pages) {
    await p.evaluate(ids => { [window.root,window.control,window.peer,window.parentId,window.direct,window.child,window.deep,window.docId] = ids.map(BigInt); },ids);
    await p.waitForFunction(() => asset(docId));
    assert.deepEqual(await p.evaluate(() => observe()),[1,1,1,1,1,1,1,0,1,1,1,1,1,1,1,0,0]);
    await p.evaluate(() => watch());
  }
  const row = {workspace,mode,cut,ids};
  if (cut) await a.evaluate(n => { window.cut = n; },cut);
  const write = which => a.evaluate(which => {
    const options = { onSuccess:d => replies.push([d.correlationId,1]),onError:d => replies.push([d.correlationId,0,d.message]) };
    return which.map(i => i === 0 ? NRCAssets.sendUpdateAsset(0n,parentId,'Edited','Edited',1,0,options)
      : NRCAssets.sendCreateAssetComment(0n,docId,'Grandchild',options));
  },which);
  const remove = () => b.evaluate(() => rpc(o => NRCTasks.sendDeleteTask(0n,root,o)).then(d => d.correlationId));
  if (mode === 'late') {
    await a.evaluate(() => { window.delay = true; });
    row.sent = await write([0,1]);
    await a.waitForFunction(() => held.length === 2);
    await b.waitForFunction(() => deliveries.length === 2);
    row.extra = await a.evaluate(() => Number(held[1].id));
  }
  if (mode === 'commit' || mode === 'rollback') {
    row.batch = batch(workspace,ids,mode === 'rollback');
  } else if (mode === 'pipeline') {
    [row.sent,row.deleteCid] = await Promise.all([write([0,1]),remove()]);
  } else if (mode === 'race') {
    const origin = process.hrtime.bigint();
    row.intervals = [];
    const measure = async (owner,call) => {
      const span = [owner,Number(process.hrtime.bigint()-origin)];
      row.intervals.push(span);
      const result = await call();
      span.push(Number(process.hrtime.bigint()-origin));
      return result;
    };
    // Wait for each callback separately, not just sendPacket or the join.
    const edit = i => measure(1,() => a.evaluate(i => new Promise(resolve => {
      const finish = reply => { replies.push(reply); resolve(cid); };
      const options = {onSuccess:d => finish([d.correlationId,1]),onError:d => finish([d.correlationId,0,d.message])};
      const cid = i === 0 ? NRCAssets.sendUpdateAsset(0n,parentId,'Edited','Edited',1,0,options)
        : NRCAssets.sendCreateAssetComment(0n,docId,'Grandchild',options);
    }),i));
    const edits = async () => [await edit(0),await edit(1)];
    [row.sent,row.deleteCid] = await Promise.all([edits(),measure(2,remove)]);
    row.reads = await Promise.all(pages.map((p,i) => measure(i+1,() => p.evaluate(() => refreshGraph()))));
  } else {
    if (mode === 'split') {
      row.sent = await write([0]);
      await a.waitForFunction(() => replies.length === 1);
    }
    row.deleteCid = await remove();
    if (mode === 'split') row.sent.push(...await write([1]));
    if (mode === 'after') row.sent = await write([0,1]);
  }
  if (cut || mode === 'rollback') {
    if (!cut) await a.evaluate(async () => {
      await rpc(o => NRCAssets.sendGetAsset(0n,peer,o));
      window.closingView = observe();
      window.stopped = true; ws.close();
    });
    await a.waitForFunction(() => window.stopped && !serverReady && ws.readyState === WebSocket.CLOSED);
    [row.closing, row.offline, row.socket] = await a.evaluate(() => [closingView,observe(),[ws.readyState,serverReady]]);
    await a.evaluate(async () => {
      window.stopped = false;
      await connectWebSocket();
      watchStartup(observe);
    });
    await a.waitForFunction(() => window.readyView !== null);
    [row.atReady, row.initial] = await a.evaluate(() => [atReady, readyView]);
    assert.deepEqual(row.atReady, row.offline);
    row.reloaded = await a.evaluate(() => refreshGraph());
    if (cut) {
      const expected = [0,0,0,0,0,1,1,Number(mode === 'commit'),0,0,0,0,0,0,0,0,0];
      assert.deepEqual(row.reloaded.with(14,0),expected);
      assert.equal(row.reloaded[14],0,`${mode}/${cut}: reconnect retained deleted document`);
    }
  } else if (mode !== 'rollback') {
    for (const p of pages) await p.waitForFunction(() => deliveries.some(f => f.op === 132));
  }
  if (mode === 'late') {
    row.late = await a.evaluate(extra => held.splice(0).map(h => {
      h.apply(); return [h.cid,Number(!!asset(parentId)),Number(!!asset(BigInt(extra))),NRCAssets.getAssetCommentCount(0n,docId)];
    }),row.extra);
  }
  if (row.sent) {
    await a.waitForFunction(() => replies.length >= 2);
    row.extra = await b.evaluate(() => deliveries.find(f => f.op === 140)?.id);
  }
  for (const [i,p] of pages.entries()) {
    // A response on the same workspace socket fences earlier published frames, including a failed batch.
    await p.evaluate(() => rpc(o => NRCAssets.sendGetAsset(0n,peer,o)).then(() => true));
    row[i ? 'b' : 'a'] = await p.evaluate(() => ({frames:deliveries,state:observe()}));
    if (!i) row.replies = await p.evaluate(() => replies);
    await p.context().close();
  }
  assert.deepEqual(errors,[]);
  return row;
}

if (process.argv[2] === 'unversioned') {
  try {
    const { unversioned } = await import('./unversioned.mjs');
    const rows = await unversioned(open,mutant);
    assert.deepEqual(errors,[]);
    await writeFile(trace,JSON.stringify(rows)+'\n');
  } finally { await browser.close(); }
} else if (process.argv[2] === 'optimistic') {
  try {
    const { optimistic } = await import('./optimistic.mjs');
    const rows = await optimistic(open,mutant);
    assert.deepEqual(errors,[]);
    await writeFile(trace,JSON.stringify(rows)+'\n');
  } finally { await browser.close(); }
} else if (process.argv[2] === 'boundary') {
  try {
    const { boundaries } = await import('./boundary.mjs');
    const rows = await boundaries(open,mutant);
    assert.deepEqual(errors,[]);
    await writeFile(trace,JSON.stringify(rows)+'\n');
  } finally { await browser.close(); }
} else if (process.argv[2] === 'repeat' || process.argv[2] === 'large') {
  try {
    const { repeat, largeComments } = await import('./repeat.mjs');
    const rows = process.argv[2] === 'large' ? await largeComments(open) : await repeat(open,mutant);
    assert.deepEqual(errors,[]);
    await writeFile(trace,JSON.stringify(rows)+'\n');
  } finally { await browser.close(); }
} else if (process.argv[2] === 'survivor') {
  try { await survivingInspector(); } finally { await browser.close(); }
} else try {
  const rows = [];
  for (const cut of [1,2,3,4,5,0]) rows.push(await run('delete',cut));
  for (const mode of ['late','after','split','race','commit','rollback']) rows.push(await run(mode));
  rows.push(await run('commit',1));
  rows.push(await run('pipeline'));
  await writeFile(trace,JSON.stringify(rows)+'\n');
} finally { await browser.close(); }
