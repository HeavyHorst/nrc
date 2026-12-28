import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';
import { setTimeout as sleep } from 'node:timers/promises';
import { zstdDecompressSync } from 'node:zlib';

const { TMPDIR, NRC_GATE_LOG, PYTHON } = process.env;

async function until(test, label) {
  for (let i=0; i<500; i++) {
    if (test()) return;
    await sleep(10);
  }
  throw new Error(label);
}

async function run(open, cut, order, mutant) {
  const workspace = `${cut}-${order}-${mutant || 'base'}`;
  const snapshot = () => {
    const state = JSON.parse(execFileSync(PYTHON,['-B','test/run_boundary_model.py','snapshot',TMPDIR,workspace]));
    const bytes = Buffer.from(state.payload,'hex');
    state.body = (state.encoding === 1 ? zstdDecompressSync(bytes) : bytes).toString();
    return state;
  };
  const log = () => readFileSync(NRC_GATE_LOG,'utf8').split('\n').filter(l => l.split(' ')[1] === workspace);
  const sent = [];
  let release, readId;
  const a = await open(workspace,'writer1', socket => {
    const server = socket.connectToServer();
    let replay = false;
    server.onMessage(packet => {
      const op = packet.readUInt16BE();
      if (op === 104 && packet.readUInt16BE(2) === 31) {
        const code = packet.subarray(6,-4).toString();
        if (['db_connection_overloaded','db_worker_overloaded'].includes(code)) {
          sent.push({code,cid:packet.readUInt32BE(packet.length-4)});
        }
      }
      if (op === 186) replay = true;
      if (op === 143 && order === 'stale' && packet.readUInt32BE(packet.length-4) === readId) {
        release = () => socket.send(packet);
        return;
      }
      socket.send(packet);
    });
    socket.onMessage(packet => {
      if (replay && packet.readUInt16BE() === 33) {
        readId = packet.readUInt32BE(packet.length-4);
        if (order === 'middle') {
          release = () => server.send(packet);
          return;
        }
      }
      if (Buffer.isBuffer(packet) && packet.readUInt16BE() === 81 && packet.readUInt16BE(18) === 31) {
        sent.push(packet.toString('hex'));
        if (cut === 'lost' && sent.length === 1) return;
      }
      server.send(packet);
    });
  });
  const b = await open(workspace,'writer2');
  const id = await a.evaluate(async () => {
    const root = (await task('Root')).task.id;
    return Number((await rpc(o => NRCAssets.sendCreateAsset(0n,2,1,root,'1','body-1',0,o))).asset.assetId);
  });
  for (const p of [a,b]) {
    await p.waitForFunction(id => asset(BigInt(id)),id);
    await p.evaluate(id => {
      window.docId = BigInt(id);
      window.frames = [];
      window.listen = () => ws.addEventListener('message',event => {
        const view = new DataView(event.data), op = view.getUint16(0);
        if (![141,143,186].includes(op)) return;
        const f = NRCFrames.decodeServerFrame(view);
        if (op === 143 && (!frames.some(frame => frame[0] === 186) || f.asset.assetId !== docId)) return;
        if (f.asset && decodeFrameAssetPayload(f.asset).payload !== `body-${f.asset.preview}`) throw new Error('wrong frame body');
        frames.push([op,f.correlationId,Number(f.entityId ?? f.asset.assetId),f.originOpcode ?? Number(f.asset.preview)]);
      });
      listen();
      window.write = (cid,value,key) => {
        const operationId = new Uint8Array(16);
        operationId[0] = key;
        const sent = NRCAssets.sendUpdateAsset(0n,docId,value,`body-${value}`,2,cid,{
          operationId,
          onSuccess:d => {
            if (d.asset?.payload !== `body-${d.asset?.preview}`) throw new Error('wrong callback body');
            replies.push([d.correlationId,d.replayed ? 2 : 1,Number(d.asset.assetId),Number(d.asset.preview)]);
          },
          onError:d => replies.push([d.correlationId,0,d.message]),
        });
        if (sent !== cid) throw new Error('send failed');
      };
      window.result = () => ({frames,replies,value:Number(asset(docId)?.preview),body:asset(docId)?.payload});
    },id);
  }
  await a.evaluate(() => write(7101,'2',42));
  if (cut === 'normal') await a.waitForFunction(() => replies.length === 1);
  else {
    if (cut === 'lost') await until(() => sent.length === 1,'operation not sent');
    else await until(() => log().includes(`gate ${workspace}`),workspace);
    await a.evaluate(() => ws.close());
    await until(() => log().includes(`detached ${workspace}`),'detach '+workspace);
    await a.waitForFunction(() => !serverReady && replies.length === 1);
  }
  const boundary = snapshot();
  const first = await a.evaluate(() => result());
  if (cut === 'normal') await b.waitForFunction(() => frames.length === 1);
  const atCut = await b.evaluate(() => result());
  if (cut === 'inside' || cut === 'after') writeFileSync(`${TMPDIR}/${workspace}.release`,'');
  if (cut !== 'lost') await b.waitForFunction(() => frames.length === 1);
  const published = snapshot();
  const checkpoints = {};
  const peer = () => b.evaluate(() => write(7201,'3',43));
  if (order === 'early') {
    checkpoints.complete = await b.evaluate(() => result());
    await peer();
    await b.waitForFunction(() => replies.length === 1);
    checkpoints.peer = {db:snapshot(), b:await b.evaluate(() => result())};
  }
  if (cut !== 'normal') {
    await a.evaluate(async () => { await connectWebSocket(); listen(); });
    await a.waitForFunction(() => serverReady);
    // Drain login reads before testing a write, not admission backoff.
    await a.evaluate(() => NRCEdges.requestAllEdges(0n).then(() => true));
  }
  const retry = () => a.evaluate(() => write(7102,'2',42));
  if (order === 'race') await Promise.all([retry(),peer()]);
  else await retry();
  if (order === 'middle' || order === 'stale') {
    await until(() => release,'held refresh');
    await peer();
    await a.waitForFunction(() => asset(docId)?.preview === '3');
    release();
  }
  await a.waitForFunction(() => replies.length === 2);
  if (order === 'late') await peer();
  await b.waitForFunction(() => replies.length === 1);
  if (order === 'early') {
    if (cut === 'lost') await b.waitForFunction(() => frames.length === 2);
    checkpoints.retry = {db:snapshot(), a:await a.evaluate(() => result()), b:await b.evaluate(() => result())};
  }
  await a.evaluate(() => write(7103,'4',42));
  await a.waitForFunction(() => replies.length === 3);
  // Fence both sockets without reading the document into either cache.
  for (const p of [a,b]) await p.evaluate(() => NRCEdges.requestAllEdges(0n).then(() => true));
  const row = {workspace,id,cut,order,boundary,first,atCut,published,checkpoints,sent,readId,log:log(),
    a:await a.evaluate(() => result()),b:await b.evaluate(() => result()),db:snapshot()};
  for (const p of [a,b]) await p.context().close();
  return row;
}

export async function boundaries(open,mutant) {
  if (mutant) return [await run(open,'after','early',mutant)];
  const rows = [];
  for (const cut of ['lost','inside','after','normal']) {
    for (const order of ['early','late','race']) rows.push(await run(open,cut,order));
  }
  for (const order of ['middle','stale']) rows.push(await run(open,'after',order));
  assert.equal(rows.length,14);
  return rows;
}
