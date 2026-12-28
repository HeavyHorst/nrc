import assert from 'node:assert/strict';

export async function largeComments(open) {
  const a = await open('repeat-comments','writer1');
  const b = await open('repeat-comments','writer2');
  // ServerReady can precede identity resolution. Let the initial session
  // clear its child cache before seeding the comments for the reconnect.
  await a.waitForFunction(() => serverReady && !NRCRecovery.unavailable());
  const doomed = await a.evaluate(async () => {
    const root = (await task('Kept')).task.id;
    const doomed = (await task('Gone')).task.id;
    window.bodies = new Map();
    // Seed 43 produces a valid 36,046-byte frame that zstd-js 1.0.3
    // failed to decode. Keep the multi-page history reproducible.
    const codec = await NRCAssets.initAssets();
    if (!codec) throw Error('Missing Zstd codec');
    const checked = Uint8Array.of(40,181,47,253,36,1,9,0,0,120,35,17,4,131);
    const read = () => decodeFrameAssetPayload({assetId:1n, convId:0n, payloadEncoding:1, payloadRawLen:1, payload:checked}).payload;
    if (read() !== 'x') throw Error('Valid Zstd checksum rejected');
    checked[checked.length - 1] ^= 1;
    if (read() !== null) throw Error('Invalid Zstd checksum accepted');
    for (let seed = 43; seed < 48; seed++) {
      let x = seed;
      const bytes = Uint8Array.from({length:36000}, () => {
        x ^= x << 13;
        x ^= x >>> 17;
        x ^= x << 5;
        return x;
      });
      const text = btoa(String.fromCharCode(...bytes));
      if (seed === 43) {
        // Pin the historical frame, not just its uncompressed text.
        const frame = NRCAssetWire.encodeAssetPayloadForWire(text, codec).payloadBytes;
        const hash = new Uint8Array(await crypto.subtle.digest('SHA-256', frame));
        if (hash.toHex() !== '1dc4d5eaf18456616c240173815f6657d761de23c3ffec5399c17b04c6a51e4f') {
          throw Error('Seed 43 no longer exercises the original Zstd frame');
        }
      }
      const {asset} = await rpc(o => NRCAssets.sendCreateComment(0n,root,text,o));
      if (asset.payloadEncoding !== 1 || asset.payload !== text) throw Error(`Comment round trip failed: ${seed}`);
      bodies.set(asset.assetId,text);
    }
    window.removed = (await rpc(o => NRCAssets.sendCreateComment(0n,doomed,'Deleted',o))).asset.assetId;
    window.countFull = () => [...bodies].filter(([id,text]) => asset(id)?.payload === text).length;
    return doomed;
  });
  assert.equal(await a.evaluate(() => countFull()),5);
  await a.evaluate(() => ws.close());
  await a.waitForFunction(() => !serverReady);
  await b.evaluate(id => rpc(o => NRCTasks.sendDeleteTask(0n,id,o)).then(() => true),doomed);
  await a.evaluate(async () => {
    window.pages = [];
    await connectWebSocket();
    ws.addEventListener('message',event => {
      const view = new DataView(event.data);
      if (view.getUint16(0) !== Opcode.S_AssetListPage) return;
      const page = NRCFrames.decodeServerFrame(view);
      if (page.fullContent && page.assets.some(a => bodies.has(a.assetId))) pages.push(page.assets.length);
    });
  });
  // ServerReady can precede session initialization. The old cache already
  // contains five bodies, so wait for the new socket's full-content pages.
  await a.waitForFunction(() => serverReady && pages.length > 1 && countFull() === 5).catch(async error => {
    console.error(await a.evaluate(() => ({pages,full:countFull(),cached:[...bodies.keys()].filter(id => asset(id)).length})));
    throw error;
  });
  const state = await a.evaluate(() => ({pages,full:countFull(),deleted:!asset(removed)}));
  assert.ok(state.pages.length > 1 && state.deleted);
  return state;
}

// Stop dispatch, not the server: record the suffix already on the wire, then
// discard it when the socket closes. Never inject an old frame into a new socket.
async function prepare(page, ids) {
  await page.evaluate(ids => {
    [window.root,window.docId,window.peer] = ids.map(BigInt);
    window.snapshot = () => {
      const comments = NRCAssets.getCommentsForAsset(0n,docId);
      return [Number(asset(docId)?.preview ?? 0), ...[1,2].map(n => comments.filter(a => a.preview === `reply${n}`).length)];
    };
    window.fence = () => rpc(o => NRCAssets.sendGetAsset(0n,peer,o)).then(() => snapshot());
    window.retryQueued = () => Number(childRefreshIds.has(docId));
    window.outcomes = () => ({pending:[...pendingAssetRpcByCorrelation.keys()], replies:replies.slice()});
    window.finish = async () => {
      await fence();
      const assets = [...NRCAssets.roomAssets.get(0n).values()].map(a =>
        [Number(a.assetId),a.assetType,a.parentType,Number(a.parentId),a.preview]);
      return {state:snapshot(),retry:retryQueued(),assets:assets.sort((a,b) => a[0]-b[0]),frames};
    };
    window.observeSocket = (cut,interrupt) => {
      const socket = ws, receive = socket.onmessage;
      window.frames = [];
      window.blockedRead = [];
      socket.onmessage = event => {
        const view = new DataView(event.data), op = view.getUint16(0);
        if (op === Opcode.S_ServerReady) {
          receive.call(socket,event);
          return;
        }
        const dispatch = !interrupt && frames.length < cut;
        if (dispatch) receive.call(socket,event);
        if (interrupt && op === Opcode.S_AssetListPage) {
          const page = NRCFrames.decodeServerFrame(view);
          for (const asset of page.assets) if (asset.assetId === docId) blockedRead.push(asset.preview);
        }
        if (![140,141,142,132].includes(op)) return;
        const f = NRCFrames.decodeServerFrame(view);
        frames.push({op,id:Number(f.asset?.assetId ?? f.assetId ?? f.taskId),cid:f.correlationId,
          value:f.asset?.preview,dispatch,state:snapshot(),...outcomes()});
      };
    };
    window.edit = (value,options) => NRCAssets.sendUpdateAsset(0n,docId,String(value),String(value),2,0,options);
    window.confirmWrite = async send => {
      let sent;
      const reply = await rpc(o => { sent = send(o); });
      if (!sent || reply.correlationId !== sent) throw new Error('wrong peer acknowledgment');
      return sent;
    };
    window.rejoin = async (cut,interrupt) => {
      await connectWebSocket();
      watchStartup(() => ({state:snapshot(),retry:retryQueued()}));
      observeSocket(cut,interrupt);
    };
  },ids);
  await page.waitForFunction(() => asset(docId) && asset(peer));
  assert.deepEqual(await page.evaluate(() => fence()),[1,0,0]);
}

async function run(open,workspace,cuts,order,remove) {
  const [a,b] = await Promise.all(['writer1','writer2'].map(name => open(workspace,name)));
  const ids = await a.evaluate(async () => {
    const root = (await task('Root')).task.id;
    const doc = (await rpc(o => NRCAssets.sendCreateAsset(0n,2,1,root,'1','1',0,o))).asset.assetId;
    const peer = (await rpc(o => NRCAssets.sendCreateAsset(0n,5,0,0n,'{"title":"Peer"}','Peer',0,o))).asset.assetId;
    return [root,doc,peer].map(Number);
  });
  await Promise.all([prepare(a,ids),prepare(b,ids)]);
  await b.evaluate(() => observeSocket(Infinity,false));
  await a.evaluate(cut => observeSocket(cut,false),cuts[0]);
  const rounds = [];
  const erase = () => b.evaluate(() => confirmWrite(o => NRCTasks.sendDeleteTask(0n,root,o)));
  let deletion = 0;
  for (const n of [1,2]) {
    const interrupt = n === 2 && cuts[1] === 0;
    const round = {};
    if (n === 2) {
      await a.evaluate(([cut,interrupt]) => rejoin(cut,interrupt),[cuts[1],interrupt]);
      await a.waitForFunction(() => window.readyView !== null);
      [round.atReady, round.ready, round.queued] = await a.evaluate(() => [atReady.state,readyView.state,readyView.retry]);
      assert.deepEqual(round.atReady, rounds[0].offline.state);
      if (interrupt) await a.waitForFunction(() => blockedRead.length > 0);
      else await a.evaluate(() => fence());
    }
    [round.start,round.retry] = await a.evaluate(() => [snapshot(),retryQueued()]);
    const local = (which = [0,1]) => a.evaluate(([n,which]) => {
      return which.map(i => {
        const options = {
          onSuccess:d => replies.push([n,i,d.correlationId,1,Number(d.asset.assetId),d.asset.preview]),
          onError:d => replies.push([n,i,d.correlationId,0,d.message]),
        };
        return i ? NRCAssets.sendCreateAssetComment(0n,docId,`reply${n}`,options) : edit(2*n,options);
      });
    },[n,which]);
    const remote = () => b.evaluate(n => confirmWrite(o => edit(2*n+1,o)),n);
    if (order === 'race') [round.sent,round.remote] = await Promise.all([local(),remote()]);
    else if (order === 'middle') {
      round.sent = await local([0]);
      await b.waitForFunction(n => frames.length === 3*n-2,n);
      round.remote = await remote();
      round.sent.push(...await local([1]));
    } else if ((order === 'first') === (n === 1)) {
      round.remote = await remote();
      round.sent = await local();
    } else {
      round.sent = await local();
      await b.waitForFunction(n => frames.length === 3*n-1,n);
      round.remote = await remote();
    }
    await b.waitForFunction(n => frames.length >= 3*n,n);
    await a.waitForFunction(() => frames.length >= 3);
    if (n === 2 && cuts[1] > 3) {
      deletion = await erase();
      await a.waitForFunction(() => frames.length >= 7);
    }
    round.before = await a.evaluate(() => ({frames,blockedRead,replies}));
    await a.evaluate(() => ws.close());
    await a.waitForFunction(() => !serverReady && ws.readyState === WebSocket.CLOSED);
    round.offline = await a.evaluate(() => ({state:snapshot(),...outcomes()}));
    rounds.push(round);
  }
  if (remove && !deletion) deletion = await erase();
  await a.evaluate(() => rejoin(Infinity,false));
  await a.waitForFunction(() => window.readyView !== null);
  const final = await a.evaluate(async () => ({...await finish(),atReady:atReady.state,ready:readyView.state,queued:readyView.retry,replies}));
  assert.deepEqual(final.atReady, rounds[1].offline.state);
  const other = await b.evaluate(() => finish());
  await Promise.all([a.context().close(),b.context().close()]);
  return {workspace,ids,cuts,order,remove,rounds,deletion,final,other};
}

export async function repeat(open,mutant) {
  const rows = [];
  for (const remove of [false,true]) {
    for (const [cuts,order] of [[[0,0],'first'],[[1,2],'last'],[[2,1],'first'],[[3,3],'last'],[[1,0],'race'],[[0,2],'race'],[[2,remove ? 4 : 2],'middle']]) {
      rows.push(await run(open,`repeat-${mutant || 'base'}-${rows.length}`,cuts,order,remove));
      if (mutant) return rows;
    }
  }
  return rows;
}
