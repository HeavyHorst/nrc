// Use the disposable two-client fixture from page-order.mjs. Hold only responses
// to the selected read; mutations, metadata and background queries run normally.
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { chromium } from 'playwright';
import { mkdir } from 'node:fs/promises';

const browser = await chromium.launch();
const origin = 'http://127.0.0.1:18191';
const out = '.amp/in/artifacts';
await mkdir(out, { recursive: true });
async function until(fn) {
  for (let i = 0; i < 500; i++) { if (fn()) return; await new Promise(r => setTimeout(r, 10)); }
  throw new Error('Expected frame did not arrive');
}
try {
  for (const kind of process.argv.slice(2).length ? process.argv.slice(2) : ['task','note','slice']) {
    const pages = await Promise.all(['reader','writer'].map(user => browser.newPage({serviceWorkers:'block',viewport:{width:1440,height:900},extraHTTPHeaders:{'x-nrc-test-user':user}})));
    const [reader, writer] = pages;
    const ids = new Set(), held = []; let capture = false, reads = 0;
    await reader.routeWebSocket('**/*', socket => {
      const server = socket.connectToServer();
      socket.onMessage(b => {
        if (Buffer.isBuffer(b)) {
          const op = b.readUInt16BE(), scoped = kind === 'slice';
          if ((kind === 'note' ? op === 38 : op === 28 && (scoped ? b[13] === 8 && b.length === 62 : b[10] === 7))) {
            reads++; if (capture) ids.add(b.readUInt32BE(b.length - (scoped ? 12 : 4)));
          }
        }
        server.send(b);
      });
      server.onMessage(b => {
        if (Buffer.isBuffer(b) && b.readUInt16BE() === (kind === 'note' ? 145 : 138)) {
          const cid = b.readUInt32BE(kind === 'note' ? 34 : b.length - 4);
          if (ids.delete(cid)) { held.push({cid,release:()=>socket.send(b)}); return; }
        }
        socket.send(b);
      });
    });
    const url = `${origin}/#workspace=filter-${randomUUID()}`;
    await Promise.all(pages.map(async p=>{ await p.route('**/*',r=>new URL(r.request().url()).origin===origin?r.continue():r.abort()); await p.goto(url); await p.waitForFunction(()=>typeof serverReady!=='undefined'&&serverReady); }));
    const id = await writer.evaluate(kind=>new Promise((resolve,reject)=>{
      const opts={onError:reject,onSuccess:d=>resolve(String(d.task?.id ?? d.asset.assetId))};
      if(kind==='note') NRCAssets.sendCreateAsset(0n,5,0,0n,JSON.stringify({title:'Tagprobe',tags:['release']}),'',0,opts);
      else sendCreateTask(0n,'Statusprobe','',128,0,'',0n,[],0,0,'',opts);
    }),kind);
    if (kind==='note') await writer.evaluate(()=>new Promise((resolve,reject)=>NRCAssets.sendCreateAsset(0n,5,0,0n,JSON.stringify({title:'Kontrollnotiz',tags:['release']}),'',0,{onError:reject,onSuccess:()=>resolve()})));
    const ref = kind==='slice' ? await writer.evaluate(async id=>{
      const slice = await new Promise((resolve,reject)=>NRCAssets.sendCreateAsset(0n,11,0,0n,JSON.stringify({version:1,name:'Lieferung',owner:'',outcome:'',closed:false,closed_by:'',closed_at:0}),'',0,{onError:reject,onSuccess:d=>resolve(d.asset.assetId)}));
      await new Promise((resolve,reject)=>NRCEdges.sendCreateEdge(0n,2,BigInt(id),1,slice,7,{onError:reject,onSuccess:resolve})); return String(slice);
    },id) : null;
    const row = kind==='note' ? `.note-card[data-note-id="${id}"]` : kind==='slice' ? `#inspectorEntityHost [data-member-status="${id}"]` : `#taskListBody tr[data-task-id="${id}"]`;
    if(kind==='note') {
      await reader.evaluate(()=>showNotesView()); await reader.waitForFunction(()=>[...document.querySelector('#notesTagFilter').options].some(o=>o.value==='release'));
      await reader.locator('#notesTagFilter').selectOption('release',{force:true});
    } else if(kind==='task') {
      await reader.evaluate(async()=>{showKanban();setTaskGrouping('flat'); await loadTaskPage(0n,DONE_TASK_MASK); TaskViewState.filters.status='open';NRCTaskQuery.update({force:true});});
    } else {
      await reader.evaluate(ref=>NRCInspector.openEntity({roomId:0n,type:'slice',id:BigInt(ref)}),ref);
    }
    await reader.locator(row).waitFor();
    capture=true;
    await reader.evaluate(kind=>{ if(kind==='task') NRCTaskQuery.update({force:true}); else if(kind==='note') fetchNotesPage(0n,{reset:true}); else NRCSlices.setTaskSort('workOrder'); },kind);
    await until(()=>held.length>0);
    await writer.evaluate(({kind,id})=>new Promise((resolve,reject)=>{
      const opts={onSuccess:()=>resolve(),onError:reject};
      if(kind==='note') NRCAssets.sendUpdateAsset(0n,BigInt(id),JSON.stringify({title:'Tagprobe',tags:['archiv']}),'',5,0,opts);
      else sendMoveTask(0n,BigInt(id),3,opts);
    }),{kind,id});
    if (kind==='slice') {
      await until(()=>held.length>1);
      capture=false; for(const page of held.splice(1)) page.release(); ids.clear();
    }
    await reader.waitForFunction(({kind,id,row})=>kind==='note'?JSON.parse(NRCAssets.roomAssets.get(0n).get(BigInt(id))?.preview||'{}').tags?.includes('archiv'):kind==='slice'?document.querySelector(row)?.textContent==='DONE':roomTasks.get(0n)?.get(BigInt(id))?.status===3,{kind,id,row});
    await reader.evaluate(({cid,kind,row})=>{
      ws.addEventListener('message',function done({data}){
        const v=new DataView(data); if(v.getUint16(0)!==(kind==='note'?145:138) || v.getUint32(kind==='note'?34:v.byteLength-4)!==cid) return;
        const frame=NRCFrames.decodeServerFrame(v);
        window.replayed={visible:document.querySelector(row)?.innerText??null, wire:kind==='note'?frame.assets.map(a=>JSON.parse(a.preview).tags):frame.tasks.map(t=>t.status)}; ws.removeEventListener('message',done);
      });
    },{cid:held[0].cid,kind,row});
    held[0].release(); await reader.waitForFunction(()=>window.replayed);
    const replay = await reader.evaluate(()=>replayed);
    console.log(kind,'after old page',replay);
    if (process.env.BASELINE) await reader.screenshot({path:`${out}/membership-${kind}-before.png`});
    capture=false; for(const page of held.slice(1)) page.release(); ids.clear();
    if(kind==='slice') {
      await reader.waitForFunction(()=>NRCSlices.getState().members.mode==='ready' && document.querySelector('#sliceRecord')?.getAttribute('aria-busy')!=='true');
      // Allow the debounced register reload to finish its own detail read.
      await new Promise(r=>setTimeout(r,500)); const n=reads;
      await new Promise(r=>setTimeout(r,700)); assert.equal(reads,n,'slice reads did not settle');
      assert.equal(await reader.locator(row).innerText(),'DONE'); console.log('slice reads:',reads);
    }
    assert.deepEqual(replay.wire,kind==='note'?[['release'],['release']]:[0]);
    if(kind==='slice') assert.equal(replay.visible,'DONE'); else if(!process.env.BASELINE) assert.equal(replay.visible,null);
    if (!process.env.BASELINE) {
      if (kind==='note') {
        await reader.locator('#notesList .note-title').filter({hasText:'Kontrollnotiz'}).waitFor();
        assert.equal(await reader.locator('#notesTagFilter').inputValue(),'release');
        assert.deepEqual(await reader.evaluate(id=>JSON.parse(NRCAssets.roomAssets.get(0n).get(BigInt(id)).preview).tags,id),['archiv']);
      } else if(kind==='task') {
        await reader.waitForFunction(()=>NRCTaskQuery.getState().mode==='results' && NRCTaskQuery.getState().total===0);
        assert.equal(await reader.evaluate(id=>roomTasks.get(0n).get(BigInt(id)).status,id),3);
      }
      if (kind!=='slice') assert.equal(await reader.locator(row).count(),0);
      await reader.screenshot({path:`${out}/membership-${kind}-after.png`});
    }
    await Promise.all(pages.map(p=>p.close()));
  }
} finally {await browser.close();}
