// Two real clients on the disposable fixture used by page-order.mjs.
import {chromium} from 'playwright';
import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {execFileSync} from 'node:child_process';
const browser = await chromium.launch();
try {
  for (const pageFirst of [true, false]) {
    const origin = 'http://127.0.0.1:18191';
    const url = `${origin}/#workspace=notes-${randomUUID()}`;
    const pages = await Promise.all(['writer','reader'].map(name => browser.newPage({serviceWorkers:'block', viewport:{width:1440,height:900},extraHTTPHeaders:{'x-nrc-test-user':name}})));
    const [a,b] = pages;
    b.on('pageerror', error => console.error(error.message));
    let capture = false;
    const gates = new Map();
    await b.routeWebSocket('**/*', socket => {
      const upstream = socket.connectToServer();
      let pageId;
      socket.onMessage(bytes => {
        if (capture && Buffer.isBuffer(bytes) && bytes.readUInt16BE() === 35 && bytes.readUInt16BE(10) === 5) pageId = bytes.readUInt32BE(bytes[15] ? 32 : 16);
        upstream.send(bytes);
      });
      upstream.onMessage(bytes => {
        const op = Buffer.isBuffer(bytes) && bytes.readUInt16BE();
        if (capture && (op === 141 || op === 145 && bytes.readUInt32BE(34) === pageId)) { assert.ok(!gates.has(op)); gates.set(op, () => socket.send(bytes)); }
        else socket.send(bytes);
      });
    });
    await Promise.all(pages.map(async p => {await p.route('**/*', r=>{
      const u = new URL(r.request().url());
      if (process.env.BASELINE_ASSETS && u.origin===origin && u.pathname==='/assets.js') return r.fulfill({path:process.env.BASELINE_ASSETS,contentType:'text/javascript'});
      if (u.hostname==='cdn.jsdelivr.net' && /\/(marked\.umd|purify\.min)\.js$/.test(u.pathname)) return r.fulfill({body:execFileSync('curl',['-fsSL',u.href]),contentType:'text/javascript'});
      return u.origin===origin?r.continue():r.abort();
    }); await p.goto(url); await p.waitForFunction(()=>typeof serverReady!=='undefined' && serverReady);}));
    const write = id => a.evaluate(id => new Promise((resolve,reject)=>{
      const text = id ? 'Plan freigegeben' : 'Plan in Prüfung';
      const args = [JSON.stringify({title:text}),text,0,{onSuccess:({asset})=>resolve(String(asset.assetId)),onError:reject}];
      if (!id) NRCAssets.sendCreateAsset(0n,5,0,0n,...args);
      else NRCAssets.sendUpdateAsset(0n,BigInt(id),args[0],text,5,0,args[3]);
    }), id);
    const id = await write(null);
    await b.evaluate(()=>showNotesView());
    const row = b.locator(`.note-card[data-note-id="${id}"] .note-title`);
    await row.waitFor(); await b.locator(`.note-card[data-note-id="${id}"] .note-id`).click();
    const body = b.locator('#notePreviewBody:visible'); await body.filter({hasText:'Plan in Prüfung'}).waitFor();
    await b.locator('#notesSearch').fill('Plan');
    capture = true;
    const arrived = async op => {for(let i=0;!gates.has(op);i++){assert.ok(i<500,`missing ${op}`);await new Promise(r=>setTimeout(r,10));}};
    await b.evaluate(()=>fetchNotesPage(0n,{reset:true}));
    await arrived(145); await write(id); await arrived(141); capture=false;
    for(const op of pageFirst?[145,141]:[141,145]) { gates.get(op)(); if(op===145) await b.waitForFunction(()=>!getNotesPaginationState(0n).loading); else await body.filter({hasText:'Plan freigegeben'}).waitFor(); }
    const result = {pageFirst,cache:await b.evaluate(id=>{const n=NRCAssets.roomAssets.get(0n).get(BigInt(id));return {title:JSON.parse(n.preview).title,body:n.payload};},id),list:await row.innerText(),detail:await body.innerText()};
    console.log(JSON.stringify(result));
    if (!pageFirst) await b.screenshot({path:`.amp/in/artifacts/notes-order-${process.env.PROBE_BASELINE?'before':'after'}.png`});
    if(process.env.PROBE_BASELINE && !pageFirst) {assert.equal(result.cache.body,null);assert.match(result.list,/Plan in Prüfung/);}
    else {assert.equal(result.cache.body,'Plan freigegeben');assert.match(result.list,/Plan freigegeben/);assert.match(result.detail,/Plan freigegeben/);}
    await Promise.all(pages.map(p=>p.close()));
  }
} finally { await browser.close(); }
