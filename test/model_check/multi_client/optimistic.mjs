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
  const write = (i,fresh=false) => pages[i].evaluate(async ({i,fresh}) => {
    const base = fresh ? await read() : baseNote;
    const operationId = new Uint8Array(16).fill(fresh ? 3 : i+1);
    const body = fresh ? `${base.payload} + merged` : `Draft ${i+1}`;
    return new Promise(resolve => {
      NRCTransactions.sendAssetMetadataPatch(base,null,body,{operationId,
        onSuccess:d => resolve([d.correlationId,1,Number(d.assetId)]),
        onError:d => resolve([d.correlationId,0,d.failedOperation,d.message])});
    });
  },{i,fresh});
  const replies = [];
  if (order === 'race') replies.push(...await Promise.all([write(0),write(1)]));
  else {
    const i = order === 'first' ? 0 : 1;
    replies[i] = await write(i);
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
  replies.push(await write(1-winner,true));
  const merged = await checkpoint();
  replies.push(await write(winner));
  const db = await checkpoint();
  const clients = [];
  for (const p of pages) {
    clients.push(await p.evaluate(async () => {
      let cid;
      const {asset:final} = await rpc(o => { cid = NRCAssets.sendGetAsset(0n,noteId,o); });
      // The RPC promise can resume before the second socket listener runs.
      await NRCEdges.requestAllEdges(0n);
      return {patches,events,results,cid,frames:fullReads.filter(r => r[0]===cid),body:final.payload,stamp:String(final.updatedAt)};
    }));
    await p.context().close();
  }
  return {order,seed,first,refused,merged,db,replies,clients,streams};
}

export async function optimistic(open,mutant) {
  if (mutant) return [await editor(open,'body',mutant)];
  const rows = [];
  for (const mode of ['body','format','metadata','late']) rows.push(await editor(open,mode));
  for (const order of ['first','second','race']) rows.push(await compete(open,order));
  for (const mode of ['delayed','typing','refresh','afterAck']) rows.push(await editor(open,mode));
  return rows;
}
