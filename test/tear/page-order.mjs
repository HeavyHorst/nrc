// Run against the disposable fixture described in reconnect.mjs, from the repo root.
import assert from 'node:assert/strict';
import { chromium } from 'playwright';
import { randomUUID } from 'node:crypto';
import { mkdir } from 'node:fs/promises';

const origin = 'http://127.0.0.1:18191';
const out = '.amp/in/artifacts';
await mkdir(out, { recursive: true });
const browser = await chromium.launch();
try {
  for (const search of [false, true]) for (const pageFirst of [true, false]) {
    const url = `${origin}/#workspace=order-${randomUUID()}`;
    const pages = await Promise.all(['reader', 'writer'].map(name => browser.newPage({ viewport: { width: 1440, height: 900 }, deviceScaleFactor: 2, serviceWorkers: 'block', extraHTTPHeaders: { 'x-nrc-test-user': name } })));
    const [reader, writer] = pages;
    const held = new Map();
    let capture = false;
    await reader.routeWebSocket('**/*', route => {
      const server = route.connectToServer();
      server.onMessage(frame => {
        const op = Buffer.isBuffer(frame) && frame.readUInt16BE();
        if (capture && [131, 135].includes(op)) {
          assert.ok(!held.has(op)); held.set(op, () => route.send(frame));
        } else route.send(frame);
      });
    });
    await Promise.all(pages.map(async page => {
      await page.route('**/*', r => new URL(r.request().url()).origin === origin ? r.continue() : r.abort());
      await page.goto(url); await page.waitForFunction(() => typeof serverReady !== 'undefined' && serverReady);
    }));
    const id = await writer.evaluate(() => new Promise((resolve, reject) => sendCreateTask(0n, 'control', 'Frameprobe', 128, 0, '', 0n, [], 0, 0, '', { onError: reject, onSuccess: ({ task }) => resolve(String(task.id)) })));
    await reader.evaluate(() => { showKanban(); setTaskGrouping('flat'); });
    if (search) await reader.locator('#taskSearch').fill('Frameprobe');
    const cell = reader.locator(`#taskListBody tr[data-task-id="${id}"] .col-title`);
    await cell.getByText('control', { exact: true }).waitFor();
    if (search) await reader.waitForFunction(() => NRCTaskSearch.getState().mode === 'fallback');
    await reader.evaluate(id => {
      window.orderProbe = [];
      ws.addEventListener('message', ({ data }) => {
        const v = new DataView(data), op = v.getUint16(0);
        if (op !== 131 && op !== 135) return;
        const f = NRCFrames.decodeServerFrame(v);
        if (op === 135 && f.correlationId !== window.orderCorrelation) return;
        const t = op === 135 ? f.tasks[0] : f.task;
        const cell = document.querySelector(`#taskListBody tr[data-task-id="${id}"] .col-title`);
        orderProbe.push({ op, wire: t.title, id: String(t.id), corr: f.correlationId, version: String(t.updatedAt), cache: roomTasks.get(0n).get(BigInt(id)).title, visible: cell?.checkVisibility() ? cell.innerText.split('\n')[0] : null });
      });
    }, id);
    capture = true;
    await reader.evaluate(() => { window.orderCorrelation = sendListTasksPaged(0n, 15, 100); });
    const awaitHeld = async op => { for (let i = 0; !held.has(op); i++) { assert.ok(i < 500, `missing ${op}`); await new Promise(r => setTimeout(r, 10)); } };
    await awaitHeld(135);
    const commit = await writer.evaluate(id => new Promise((resolve, reject) => sendUpdateTask(0n, BigInt(id), 'newer', 'Frameprobe', 0, '', 128, 0, '', 0n, 0n, [], '', { onError: reject, onSuccess: ({ task }) => resolve(String(task.updatedAt)) })), id);
    await awaitHeld(131); capture = false;
    held.get(pageFirst ? 135 : 131)();
    if (search && !pageFirst) {
      await cell.getByText('newer', { exact: true }).waitFor();
      await reader.locator('#taskListBody').screenshot({ path: `${out}/order-before.png` });
    }
    held.get(pageFirst ? 131 : 135)();
    await reader.waitForFunction(() => orderProbe.length >= 2);
    const trace = await reader.evaluate(() => orderProbe);
    assert.deepEqual(trace.map(f => f.op), pageFirst ? [135, 131] : [131, 135]);
    assert.equal(trace.find(f => f.op === 131).version, commit);
    assert.ok(BigInt(trace.find(f => f.op === 135).version) < BigInt(commit));
    console.log(JSON.stringify({ search, pageFirst, trace }));
    assert.equal(trace.at(-1).cache, 'newer');
    await cell.getByText('newer', { exact: true }).waitFor({ timeout: 5000 });
    if (search) await reader.locator('#taskListBody').screenshot({ path: `${out}/order-fixed-${pageFirst ? 'page-first' : 'update-first'}.png` });
    console.log(JSON.stringify({ afterPaint: await cell.innerText(), search, pageFirst }));
    await Promise.all(pages.map(page => page.close()));
  }
} finally { await browser.close(); }
