import assert from 'node:assert/strict';
import { globSync } from 'node:fs';
import { DatabaseSync } from 'node:sqlite';
import { zstdDecompressSync } from 'node:zlib';

const { TMPDIR, NRC_BROWSER_TRACE: trace } = process.env;

function snapshot(workspace) {
  const key = Buffer.from(workspace);
  for (const path of globSync(`${TMPDIR}/**/workspace.sqlite3`)) {
    const db = new DatabaseSync(path,{readOnly:true});
    try {
      db.exec('BEGIN');
      const assets = db.prepare(`SELECT hex(id) id, preview,payload,payload_encoding,cast(updated_at as text) stamp
                                 FROM assets WHERE workspace=?`).all(key);
      if (!assets.length) continue;
      assert.equal(assets.length,1);
      const {id,preview,payload,payload_encoding,stamp} = assets[0];
      const data = payload_encoding ? zstdDecompressSync(payload) : Buffer.from(payload);
      const fields = [];
      const history = db.prepare('SELECT body FROM history WHERE workspace=? ORDER BY id').all(key).map(row => {
        const h = JSON.parse(Buffer.from(row.body));
        if (h.action === 'updated') fields.push(h.fields);
        return [h.entityType,h.entityId,h.action,h.actorName];
      });
      const receipts = db.prepare(`SELECT hex(operation_id) op, hex(result) result FROM operation_receipts
                                   WHERE workspace=? AND opcode=27 ORDER BY operation_id`).all(key);
      return {id:Number(BigInt('0x'+id)),preview:JSON.parse(Buffer.from(preview)),body:data.toString(),stamp,history,fields,receipts};
    } finally { db.close(); }
  }
  throw new Error(workspace);
}

async function fixture(open,workspace) {
  const pages = await Promise.all(['writer1','writer2'].map(actor => open(workspace,actor)));
  const id = await pages[0].evaluate(async () => Number((await rpc(o => NRCAssets.sendCreateAsset(
    0n,5,0,0n,JSON.stringify({title:'Plan',format:'markdown'}),'Original',0,o))).asset.assetId));
  for (const p of pages) {
    await p.waitForFunction(id => asset(BigInt(id))?.payload === 'Original',id);
    await p.evaluate(id => {
      window.noteId = BigInt(id);
      window.read = async () => (await rpc(o => NRCAssets.sendGetAsset(0n,noteId,o))).asset;
      window.baseNote = {...asset(noteId)};
      window.patches = [];
      window.events = [];
      window.results = [];
      window.fullReads = [];
      let refused;
      ws.addEventListener('message',e => {
        const v = new DataView(e.data);
        if (v.getUint16(0) === 104) {
          const f = NRCFrames.decodeServerFrame(v);
          if (f.originOpcode===27 && ['db_worker_overloaded','db_connection_overloaded'].includes(f.errorMsg)) {
            refused = f.correlationId;
          }
        }
        if (v.getUint16(0) === 137) results.push(Array.from(new Uint8Array(e.data)));
        if (v.getUint16(0) === 143) {
          const f = NRCFrames.decodeServerFrame(v);
          fullReads.push([f.correlationId,Number(f.asset.assetId),String(f.asset.updatedAt),decodeFrameAssetPayload(f.asset).payload]);
        }
        if (v.getUint16(0) === 141) {
          const f = NRCFrames.decodeServerFrame(v);
          events.push([Number(f.asset.assetId),String(f.asset.updatedAt),decodeFrameAssetPayload(f.asset).payload,f.correlationId]);
        }
      });
      const send = ws.send.bind(ws);
      ws.send = packet => {
        const v = new DataView(packet);
        if (v.getUint16(0)===81 && v.getUint16(18)===27) {
          const cid = v.getUint32(24), bytes = Array.from(new Uint8Array(packet));
          if (refused !== undefined) {
            if (cid !== refused || JSON.stringify(bytes)!==JSON.stringify(patches.at(-1)?.bytes)) throw new Error('changed overload retry');
            refused = undefined;
          } else patches.push({guard:String(v.getBigInt64(54)),cid,bytes});
          if (window.holdPatch) {
            window.releasePatch = () => { window.holdPatch = false; send(packet); };
            return;
          }
        }
        send(packet);
      };
    },id);
  }
  return pages;
}

async function editor(open,mode,mutant) {
  const workspace = `optimistic-${mode}-${mutant || 'base'}`;
  const [a,b] = await fixture(open,workspace);
  const seed = snapshot(workspace);
  if (mode === 'format') {
    await a.setViewportSize({width:390,height:844});
    await a.evaluate(() => setTheme('matte-black',false));
  }
  await a.evaluate(async () => {
    NRCNotes.showNotesView();
    await NRCInspector.openEntity({type:'note',id:noteId});
  });
  await a.locator('#noteDetailEdit').click();
  await a.locator('#noteDetailContent').fill('Local draft');
  if (['late','typing','refresh','afterAck'].includes(mode)) {
    await a.evaluate(() => { window.holdPatch = true; });
    await a.locator('#noteDetailSave').click();
    await a.waitForFunction(() => !!window.releasePatch);
  }
  if (mode === 'afterAck') {
    await a.evaluate(() => {
      const get = NRCAssets.sendGetAsset;
      NRCAssets.sendGetAsset = (...args) => {
        NRCAssets.sendGetAsset = get;
        window.resumeRead = () => get(...args);
        return 1;
      };
      releasePatch();
    });
    await a.waitForFunction(() => results.length === 1 && !!window.resumeRead);
    const first = snapshot(workspace);
    assert.equal(first.body,'Local draft');
    await b.evaluate(async () => {
      const current = await read();
      await rpc(o => NRCTransactions.sendAssetMetadataPatch(current,null,'Peer text',o));
    });
    await a.evaluate(() => resumeRead());
    await a.waitForFunction(() => !noteWritesInFlight.size);
    const state = await a.locator('.detail-save-state').textContent();
    assert.equal(state,'FAILED');
    assert.equal(await a.locator('#noteDetailContent').inputValue(),'Local draft');
    assert.equal(await a.locator('#noteDetailSave.is-dirty').count(),1);
    assert.match(await a.locator('.toast').textContent(),/^Note content changed/);
    const db = snapshot(workspace);
    assert.equal(db.body,'Peer text');
    for (const p of [a,b]) await p.context().close();
    return {mode,state,first,db};
  }
  if (mode === 'typing' || mode === 'refresh') {
    if (mode === 'typing') await a.locator('#noteDetailContent').fill('Second draft');
    else await a.evaluate(() => {
      const get = NRCAssets.sendGetAsset;
      NRCAssets.sendGetAsset = (conv,id,o) => {
        NRCAssets.sendGetAsset = get;
        o.onError({message:'Injected refresh failure'});
        return 1;
      };
    });
    await a.evaluate(() => releasePatch());
    await a.waitForFunction(() => results.length === 1 && !noteWritesInFlight.size);
    const state = await a.locator('.detail-save-state').textContent();
    assert.equal(state,mode==='typing'?'UNSAVED':'FAILED');
    if (mode === 'refresh') {
      assert.equal(await a.locator('.toast').textContent(),'Injected refresh failure');
      await a.locator('#noteDetailContent').fill('Second draft');
    }
    assert.equal(await a.locator('#noteDetailContent').inputValue(),'Second draft');
    const first = snapshot(workspace);
    await a.locator('#noteDetailSave').click();
    await a.waitForFunction(() => document.querySelector('.detail-save-state')?.textContent === 'SAVED');
    const db = snapshot(workspace);
    assert.equal(first.body,'Local draft');
    assert.equal(db.body,'Second draft');
    assert.deepEqual(await a.evaluate(() => patches.map(p=>p.guard)),[seed.stamp,first.stamp]);
    for (const p of [a,b]) await p.context().close();
    return {mode,state,first,db};
  }
  if (mode === 'metadata') await a.evaluate(() => {
    const select = document.querySelector('#noteDetailFormat');
    select.value = 'html';
    select.dispatchEvent(new Event('change',{bubbles:true}));
  });
  if (mode === 'delayed') await a.evaluate(() => {
    const receive = ws.onmessage;
    ws.onmessage = function(event) {
      if (new DataView(event.data).getUint16(0) === 141) {
        held.push(() => receive.call(this,event));
      } else receive.call(this,event);
    };
  });
  await b.evaluate(async mode => {
    const preview = JSON.stringify({title:'Peer title',tags:['shared'],project:'Research',format:mode==='format'?'html':'markdown'});
    await rpc(o => NRCTransactions.sendAssetMetadataPatch(baseNote,preview,['body','late','delayed'].includes(mode)?'Peer text':null,o));
  },mode);
  if (mode === 'delayed') {
    await a.waitForFunction(() => held.length === 1);
    assert.equal(await a.evaluate(() => asset(noteId).updatedAt === baseNote.updatedAt),true);
    await a.evaluate(() => { fullReads.length = 0; });
  } else await a.waitForFunction(() => asset(noteId).updatedAt !== baseNote.updatedAt);
  const peer = snapshot(workspace);
  if (mode === 'late') await a.evaluate(() => releasePatch());
  else await a.locator('#noteDetailSave').click();
  await a.waitForFunction(() => ['FAILED','SAVED'].includes(document.querySelector('.detail-save-state')?.textContent));
  const result = await a.evaluate(() => ({status:document.querySelector('.detail-save-state').textContent,
    toast:document.querySelector('.toast')?.textContent,results,
    format:document.querySelector('#noteDetailFormat')?.value,
    draft:document.querySelector('#noteDetailContent').value,dirty:document.querySelector('#noteDetailSave').classList.contains('is-dirty'),patches}));
  const db = snapshot(workspace);
  const peerPackets = await b.evaluate(() => ({patches,results}));
  if (mode === 'delayed') {
    const reads = await a.evaluate(() => { held.shift()(); return fullReads; });
    assert.deepEqual(reads.map(r => r.slice(1)),[[peer.id,peer.stamp,peer.body]]);
  }
  await a.screenshot({path:`${trace}-${mode}.png`,animations:'disabled'});
  for (const p of [a,b]) await p.context().close();
  return {mode,seed,peer,peerPackets,result,db};
}

async function compete(open,order) {
  const workspace = `optimistic-${order}`;
  const pages = await fixture(open,workspace);
  const seed = snapshot(workspace);
  // Both contexts use the driver's clock. Stop each RPC independently, not at the join.
  const origin = process.hrtime.bigint();
  const now = () => Number(process.hrtime.bigint()-origin);
  const intervals = [];
  const measure = async (i,fn,args) => {
    const span = [i+1,now()];
    intervals.push(span);
    const result = await pages[i].evaluate(fn,args);
    span.push(now());
    return result;
  };
  const write = (i,fresh=false) => measure(i,({i,fresh}) => {
    const base = fresh ? rebaseNote : baseNote;
    const operationId = new Uint8Array(16).fill(fresh ? 3 : i+1);
    const body = fresh ? `${base.payload} + merged` : `Draft ${i+1}`;
    return new Promise(resolve => {
      NRCTransactions.sendAssetMetadataPatch(base,null,body,{operationId,
        onSuccess:d => resolve([d.correlationId,1,Number(d.assetId)]),
        onError:d => resolve([d.correlationId,0,d.failedOperation,d.message])});
    });
  },{i,fresh});
  const replies = [];
  let between = null;
  if (order === 'race') {
    replies.push(...await Promise.all([write(0),write(1)]));
    assert.equal(globSync(`${TMPDIR}/**/both-admitted`).length,1);
  }
  else {
    const i = order === 'first' ? 0 : 1;
    replies[i] = await write(i);
    between = snapshot(workspace);
    replies[1-i] = await write(1-i);
  }
  const streams = [];
  const checkpoint = async () => {
    streams.push(await Promise.all(pages.map(p => p.evaluate(async () => {
      await NRCEdges.requestAllEdges(0n);
      return events;
    }))));
    return snapshot(workspace);
  };
  const first = await checkpoint();
  assert.equal(replies[0][1]+replies[1][1],1);
  const winner = replies[0][1] ? 0 : 1;
  replies.push(await write(1-winner));
  const refused = await checkpoint();
  const rebase = await measure(1-winner,async () => {
    let cid;
    const {asset} = await rpc(o => { cid = NRCAssets.sendGetAsset(0n,noteId,o); });
    window.rebaseNote = {...asset};
    await NRCEdges.requestAllEdges(0n);
    return {body:rebaseNote.payload,stamp:String(rebaseNote.updatedAt),cid,frames:fullReads.filter(r => r[0]===cid)};
  });
  replies.push(await write(1-winner,true));
  const merged = await checkpoint();
  replies.push(await write(winner));
  const db = await checkpoint();
  const clients = [];
  for (const [i,p] of pages.entries()) {
    const readback = await measure(i,async () => {
      let cid;
      const {asset:final} = await rpc(o => { cid = NRCAssets.sendGetAsset(0n,noteId,o); });
      return {cid,body:final.payload,stamp:String(final.updatedAt)};
    });
    clients.push(await p.evaluate(async readback => {
      // The RPC promise can resume before the second socket listener runs.
      await NRCEdges.requestAllEdges(0n);
      return {patches,events,results,...readback,frames:fullReads.filter(r => r[0]===readback.cid)};
    },readback));
    await p.context().close();
  }
  return {order,seed,between,first,refused,merged,db,replies,clients,streams,intervals,rebase};
}

async function deleteControl(open, kind, stale) {
  const workspace = `delete-${kind}-${Number(stale)}`;
  const [a,b] = await Promise.all(['writer1','writer2'].map(actor => open(workspace,actor)));
  const task = kind === 'task';
  const id = await a.evaluate(async taskKind => {
    const record = taskKind ? (await task('Original')).task : (await rpc(o => NRCAssets.sendCreateAsset(
      0n,5,0,0n,JSON.stringify({title:'Plan',format:'markdown'}),'Original',0,o))).asset;
    return record.id ?? record.assetId;
  },task);
  for (const p of [a,b]) {
    await p.waitForFunction(({task,id}) => (task ? getTaskRow(id) : asset(id))?.updatedAt,{task,id});
  }
  const stamp = await a.evaluate(async ({kind,id}) => {
    const revision = (kind==='task' ? getTaskRow(id) : asset(id)).updatedAt;
    if (kind==='task') NRCTasks.showKanban(); else NRCNotes.showNotesView();
    await NRCInspector.openEntity({type:kind,id});
    ws.addEventListener('message',e => {
      const view = new DataView(e.data);
      if (view.getUint16(0)===137) window.outcome = NRCFrames.decodeTransactionResult(view);
    });
    return revision;
  },{kind,id});
  await a.locator(task?'#taskDetailToggleFocus':'#noteDetailEdit').click();
  const input = a.locator(task?'#taskDetailDesc':'#noteDetailContent');
  await input.fill('Local draft');
  await a.locator(`#${kind}DetailDelete`).click();
  const confirm = a.getByRole('button',{name:task?'Delete Task':'Delete Note',exact:true});
  await confirm.waitFor();
  if (!stale && task) {
    await a.evaluate(async id => {
      const parent = (await rpc(o => NRCAssets.sendCreateComment(0n,id,'Parent',o))).asset.assetId;
      window.child = (await rpc(o => NRCAssets.sendCreateAssetComment(0n,parent,'Child',o))).asset.assetId;
      window.peer = (await rpc(o => NRCAssets.sendCreateAsset(0n,5,0,0n,'{"title":"Keep"}','Keep',0,o))).asset.assetId;
      window.deep = (await rpc(o => NRCEdges.sendCreateEdge(0n,1,peer,1,parent,2,o))).edge.edgeId;
      NRCAssets.roomAssets.get(0n).delete(parent);
    },id);
    assert.equal(await a.evaluate(() => !!asset(child) && !!NRCEdges.getEdge(0n,deep)),true);
  } else if (!stale) {
    await a.evaluate(id => {
      getNotesPaginationState(0n).totalCount = 3;
      NRCAssets.roomAssets.get(0n).delete(id);
    },id);
  }
  if (stale) {
    await b.evaluate(({task,id}) => task ? rpc(o => NRCTasks.sendUpdateTask(0n,id,'Peer','',255,'',255,255,'',0n,0n,null,'',o))
      : rpc(o => NRCTransactions.sendAssetMetadataPatch(asset(id),null,'Peer',o)),{task,id});
    await a.waitForFunction(({task,id,stamp}) => (task ? getTaskRow(id) : asset(id))?.updatedAt > stamp,{task,id,stamp});
  }
  await confirm.click();
  await a.waitForFunction(() => !!window.outcome);
  const result = await a.evaluate(() => outcome);
  assert.equal(result.status,Number(stale));
  if (stale) {
    assert.equal(result.failedOperation,0);
    assert.equal(await input.inputValue(),'Local draft');
    await a.getByText(/Delete rejected/).waitFor();
    await a.waitForFunction(() => getComputedStyle(document.querySelector('.toast')).opacity==='1');
    await a.screenshot({path:`${trace}-${kind}-conflict.png`});
  } else {
    assert.deepEqual(result.operations,[{type:task?6:7,entityId:id}]);
    await input.waitFor({state:'detached'});
    if (task) await a.waitForFunction(() => asset(peer) && !asset(child) && !NRCEdges.getEdge(0n,deep));
    else assert.equal(await a.evaluate(() => getNotesPaginationState(0n).totalCount),2);
    for (const p of [a,b]) await p.waitForFunction(({task,id}) => !(task ? getTaskRow(id) : asset(id)),{task,id});
  }
  for (const p of [a,b]) await p.context().close();
  return {kind,stale,status:result.status};
}

async function checkbox(open, stale) {
  const workspace = `checkbox-${Number(stale)}`;
  const [a,b] = await fixture(open,workspace);
  const seed = snapshot(workspace);
  await a.evaluate(() => {
    window.holdPatch = true;
    queueNoteMarkdownUpdate(baseNote,'- [x] Done');
  });
  await a.waitForFunction(() => !!window.releasePatch);
  if (stale) {
    await b.evaluate(() => rpc(o => NRCTransactions.sendAssetMetadataPatch(baseNote,null,'Peer text',o)));
    await a.waitForFunction(() => asset(noteId)?.payload==='Peer text');
    await a.evaluate(() => {
      selectedNoteId = noteId;
      selectedNoteConvId = 0n;
      currentDetailNote = asset(noteId);
      return confirmDeleteSelectedNote();
    });
    await a.getByText(/Wait for the checkbox update/).waitFor();
  }
  const before = snapshot(workspace);
  await a.evaluate(() => releasePatch());
  await a.waitForFunction(() => results.length && !noteMarkdownUpdates.size);
  await a.waitForFunction(text => asset(noteId)?.payload === text,stale ? 'Peer text' : '- [x] Done');
  const result = await a.evaluate(() => ({patches,results}));
  const db = snapshot(workspace);
  for (const p of [a,b]) await p.context().close();
  return {mode:stale?'staleCheckbox':'checkbox',seed,before,result,db};
}

async function evictedInspector(open) {
  const page = await open('guard-evicted','writer1');
  await page.evaluate(async () => {
    window.root = (await task('Parent')).task.id;
    window.noteId = (await rpc(o => NRCAssets.sendCreateAsset(0n,5,1,root,'{"title":"Child"}','Text',0,o))).asset.assetId;
    NRCNotes.showNotesView();
    await NRCInspector.openEntity({type:'note',id:noteId});
  });
  await page.locator('#noteDetailEdit').waitFor();
  await page.evaluate(() => deleteTaskFromPalette(String(root)));
  const confirm = page.getByRole('button',{name:'Delete Task',exact:true});
  await confirm.waitFor();
  await page.evaluate(() => NRCAssets.roomAssets.get(0n).delete(noteId));
  await confirm.click();
  await page.waitForFunction(() => !getTaskRow(root) && !NRCInspector.hasEntity());
  await page.context().close();
}

export async function optimistic(open,mutant) {
  if (mutant) return [await editor(open,'body',mutant)];
  await evictedInspector(open);
  const rows = [];
  for (const mode of ['body','format','metadata','late']) rows.push(await editor(open,mode));
  for (const order of ['first','second','race']) rows.push(await compete(open,order));
  for (const mode of ['delayed','typing','refresh','afterAck']) rows.push(await editor(open,mode));
  for (const stale of [false,true]) rows.push(await checkbox(open,stale));
  for (const kind of ['task','note']) for (const stale of [false,true]) rows.push(await deleteControl(open,kind,stale));
  return rows;
}
