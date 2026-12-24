// Hold an already encoded browser mutation across an independent CLI commit.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { globSync } from 'node:fs';
import { DatabaseSync } from 'node:sqlite';
import { zstdDecompressSync } from 'node:zlib';

const { TMPDIR, NRC_TEST_HTTP_PORT: port, NRC_TEST_CLI: binary } = process.env;
const cli = (args,input) => JSON.parse(execFileSync(binary,args,{
  env:{HOME:TMPDIR,XDG_CONFIG_HOME:`${TMPDIR}/.config`},input,timeout:20000,encoding:'utf8',
}));

function snapshot(workspace,doc,id) {
  const key = Buffer.from(workspace), target = Buffer.alloc(8);
  target.writeBigUInt64BE(BigInt(id));
  for (const path of globSync(`${TMPDIR}/**/workspace.sqlite3`)) {
    const db = new DatabaseSync(path,{readOnly:true});
    try {
      db.exec('BEGIN');
      const history = db.prepare('SELECT body FROM history WHERE workspace=? AND entity_id=? ORDER BY id')
        .all(key,target).map(r => JSON.parse(Buffer.from(r.body)));
      if (!history.length) continue;
      const select = doc ? 'preview,payload,payload_encoding FROM assets' : 'title,description,color,priority,status FROM tasks';
      const r = db.prepare(`SELECT cast(updated_at as text) stamp,${select} WHERE workspace=? AND id=?`).get(key,target);
      const fields = !r ? null : doc ? [Buffer.from(r.preview).toString(),
        (r.payload_encoding ? zstdDecompressSync(r.payload) : Buffer.from(r.payload)).toString()] :
        [Buffer.from(r.title).toString(),Buffer.from(r.description).toString(),r.color,r.priority,r.status];
      const receipts = db.prepare('SELECT opcode,hex(operation_id) op FROM operation_receipts WHERE workspace=? ORDER BY operation_id').all(key);
      return {fields,stamp:r?.stamp,history:history.map(h => [h.entityType,h.entityId,h.actorName,h.action,h.fields]),receipts};
    } finally { db.close(); }
  }
  throw new Error(workspace);
}

async function run(open,mode,webFirst,mutant) {
  const workspace = `blind-${mode}-${Number(webFirst)}-${mutant || 'base'}`;
  cli(['config','set','workspace',workspace]);
  const page = await open(workspace,'writer1');
  const doc = [7,8,10,11].includes(mode);
  const id = await page.evaluate(async ({doc,mode}) => {
    NRCTasks.showKanban(); setTaskGrouping('flat');
    const item = doc ? (await rpc(o => NRCAssets.sendCreateAsset(0n,2,0,0n,'Original','Seed',0,o))).asset.assetId :
      (await rpc(o => NRCTasks.sendCreateTask(0n,'Original','Seed',128,3,'',0n,[],0,0,'',o))).task.id;
    window.itemId = item;
    if (mode===3) window.anchorId = (await rpc(o => NRCTasks.sendCreateTask(0n,'Anchor','',200,0,'',0n,[],0,0,'',o))).task.id;
    return Number(item);
  },{doc,mode});
  if (mode===3) await page.waitForFunction(() => [itemId,anchorId].every(i => document.querySelector(`#taskListBody tr[data-task-id="${i}"]`)));
  const read = () => snapshot(workspace,doc,id);
  const seed = read();
  const packet = await page.evaluate(mode => {
    const send = ws.send.bind(ws);
    window.frames = [];
    ws.addEventListener('message',e => {
      const view = new DataView(e.data), op = view.getUint16(0);
      if (![104,131,132,133,134,141,142].includes(op)) return;
      const f = NRCFrames.decodeServerFrame(view);
      if (op===134 && f.success) return;
      frames.push([op,f.correlationId,Number(f.task?.id ?? f.taskId ?? f.asset?.assetId ?? f.assetId ?? 0),f.errorMsg ?? f.error ?? '']);
    });
    let heldPacket;
    ws.send = packet => {
      if (new DataView(packet).getUint16(0)!==81) return send(packet);
      ws.send = send;
      heldPacket = Array.from(new Uint8Array(packet));
      window.releaseWrite = () => send(packet);
    };
    if (mode===3) {
      const row = id => document.querySelector(`#taskListBody tr[data-task-id="${id}"]`);
      const source = row(itemId), target = row(anchorId);
      const dataTransfer = new DataTransfer();
      source.dispatchEvent(new DragEvent('dragstart',{dataTransfer}));
      target.dispatchEvent(new DragEvent('drop',{dataTransfer,clientY:target.getBoundingClientRect().top}));
      source.dispatchEvent(new DragEvent('dragend',{dataTransfer}));
    } else if (mode===5) NRCTasks.sendMoveTask(0n,itemId,1);
    else if (mode===6) NRCTasks.sendDeleteTask(0n,itemId);
    else if (mode===8) NRCAssets.sendDeleteAsset(0n,itemId);
    else if ([7,10,11].includes(mode)) NRCAssets.sendUpdateAsset(0n,itemId,'Original','Browser',2);
    else NRCTasks.sendUpdateTask(0n,itemId,mode<=2?'':'Browser','',255,'',255,mode<=2?4:255,'',0n,0n,null,'');
    return heldPacket;
  },mode);
  assert.ok(packet,workspace);
  const browserWrite = async () => {
    await page.evaluate(() => releaseWrite());
    try {
      await page.waitForFunction(() => frames.some(f => f[1]!==0));
    } catch (error) {
      console.error(workspace,await page.evaluate(() => frames),read());
      throw error;
    }
  };
  const cliWrite = () => {
    if ([2,7,8,10].includes(mode)) {
      const op = mode===2 ? {op:'task.update',id,title:'CLI'} : mode===10 ? {op:'asset.delete',id} : {op:'asset.update',id,preview:'CLI'};
      return cli(['batch','apply'],JSON.stringify({operations:[op]}));
    }
    if (mode===9) return cli(['task','delete',String(id)]);
    if (mode===11) return cli(['asset','update',String(id),'CLI']);
    if (mode===5) return cli(['task','move',String(id),'progress']);
    return cli(['task','update',String(id),'--title','CLI']);
  };
  let reply;
  if (webFirst) await browserWrite(); else reply = cliWrite();
  const middle = read();
  if (webFirst) reply = cliWrite(); else await browserWrite();
  const end = read();
  await page.waitForFunction(() => frames.length>=2);
  await page.evaluate(() => NRCEdges.requestAllEdges(0n));
  const frames = await page.evaluate(() => frames);
  await page.context().close();
  return {mode,webFirst,id,seed,packet,reply,middle,end,frames};
}

export async function unversioned(open,mutant) {
  cli(['config','set','server',`ws://127.0.0.1:${port}/`]);
  const rows = [];
  const modes = mutant==='priority' ? [3] : mutant==='color' ? [1,2] : [1,2,3,4,5,6,7,8,9,10,11];
  for (const mode of modes) {
    for (const first of (mutant ? [mode!==3] : mode===6 || mode===8 ? [false] : [false,true])) {
      rows.push(await run(open,mode,first,mutant));
    }
  }
  return rows;
}
