// Run only against the disposable customer-workspace-dev.mjs fixture.
import assert from "node:assert/strict";
import { writeFile } from "node:fs/promises";
import { chromium } from "playwright";

const { NRC_CUSTOMERS_TEST_URL: url, NRC_BROWSER_TRACE: trace } = process.env;
if (!url || !trace) throw new Error("Set NRC_CUSTOMERS_TEST_URL and NRC_BROWSER_TRACE");
assert.equal(new URL(url).hostname, "127.0.0.1");

const ready = page => page.waitForFunction(() => serverReady && NRCCustomers.isEnabled());
const journal = page => page.evaluate(() => Object.entries(localStorage)
  .filter(([key]) => key.startsWith("nrc:pending:v1:")));

async function openUpload(page, company) {
  await page.click("#customersBtn");
  await page.click(`[data-company="${company}"]`);
  await page.locator("#customerFiles").getByRole("button", { name: "+ UPLOAD", exact: true }).click();
  return page.locator(".file-assets-dialog");
}

async function holdWrites(page, company, original, stale) {
  await page.evaluate(({ company, original, stale }) => {
    const receive = ws.onmessage, send = ws.send.bind(ws);
    const steps = window.fileSteps = [];
    const sample = (op, extra = {}) => {
      const slots = Object.entries(localStorage).filter(([key]) => key.startsWith("nrc:pending:v1:"))
        .map(([, value]) => { const { create, link, attachment } = JSON.parse(value); return [create, link, attachment.fileId]; });
      steps.push({ op, slots, ...extra });
    };
    if (stale) for (const method of ["save", "clear"]) {
      const call = NRCRecovery[method];
      NRCRecovery[method] = async (key, record, ...args) => {
        let accepted = false;
        try {
          accepted = await call(key, record, ...args);
          return accepted;
        } finally {
          sample(method, { accepted, record: [record.create, record.link, record.attachment.fileId] });
        }
      };
    }
    const transmit = packet => {
      const view = new DataView(packet);
      send(packet);
      sample(view.getUint16(18), { key: [...new Uint8Array(packet, 2, 16)], id: view.getUint32(view.byteLength - 4) });
    };
    ws.onmessage = function (event) {
      const view = new DataView(event.data), op = view.getUint16(0);
      if (original && (op === 140 || (stale && op === 150))) {
        window[op === 140 ? "releaseCreate" : "releaseEdge"] = () => {
          sample(op, { id: view.getUint32(view.byteLength - 4) });
          receive.call(this, event);
        };
      } else receive.call(this, event);
    };
    // Both tabs must finish their real scoped edge reads before either
    // write reaches the server. Hold the encoded packets, not the reads.
    const read = NRCEdges.requestEdgePage;
    NRCEdges.requestEdgePage = async (...args) => {
      const page = await read(...args);
      if (page.targetType === 1 && page.targetId === BigInt(company) && !page.hasMore) {
        window.reconciled = page.session.seen.size;
        if (steps.at(-1)?.op === 140) sample("check", { edges: window.reconciled });
      }
      return page;
    };
    ws.send = packet => {
      const view = new DataView(packet);
      if (view.getUint16(0) === 81 && view.getUint16(18) === 40) {
        window.edgeCount = window.reconciled;
        window.releaseLink = () => transmit(packet);
      } else if (view.getUint16(0) === 81 && view.getUint16(18) === 30) {
        transmit(packet);
      } else send(packet);
    };
  }, { company, original, stale });
}

async function discardMalformed(first, second, company, key, record) {
  await first.evaluate(([key, record]) => localStorage.setItem(key, JSON.stringify({ ...record, create: [] })), [key, record]);
  const dialogs = await Promise.all([first, second].map(page => openUpload(page, company)));
  for (const dialog of dialogs) {
    await dialog.getByText(/CANNOT READ SAVED UPLOAD/).waitFor();
    assert.ok(await dialog.locator('[type="submit"]').isDisabled());
  }
  const [a, b] = dialogs;
  await a.getByRole("button", { name: "FORGET RETRY" }).click();
  await a.waitFor({ state: "detached" });
  await b.getByRole("button", { name: "FORGET RETRY" }).click();
  await b.getByText(/RETRY CHANGED OR UNAVAILABLE/).waitFor({ timeout: 5000 });
  assert.ok(await b.locator('[type="submit"]').isDisabled());
  await b.getByRole("button", { name: "CANCEL", exact: true }).click();
  await b.waitFor({ state: "detached" });
  assert.deepEqual(await journal(second), []);
}

async function exercise(browser, stale) {
  const workspace = `file-tabs-${Date.now()}`;
  const context = await browser.newContext({ viewport: { width: 1440, height: 1100 }, serviceWorkers: "block" });
  const uploads = [], creates = [], links = [], errors = [], events = [];
  const observe = (tab, op) => events.push(1000 * tab + op);
  async function tab(index) {
    const page = await context.newPage();
    page.on("request", request => {
      const target = new URL(request.url());
      if (request.method() === "POST" && target.pathname === "/upload") {
        uploads.push(target.searchParams.get("workspace"));
        observe(index, 1);
      }
    });
    page.on("pageerror", error => errors.push(error.message));
    page.on("websocket", socket => {
      const pending = new Map();
      socket.on("framesent", ({ payload }) => {
        if (!Buffer.isBuffer(payload)) return;
        const wrapped = payload.readUInt16BE() === 81;
        const packet = wrapped ? payload.subarray(18) : payload;
        const op = packet.readUInt16BE();
        if (op !== 40 && !(op === 30 && packet.readUInt16BE(10) === 3)) return;
        const send = { index, op, key: wrapped ? payload.toString("hex", 2, 18) : null };
        (op === 30 ? creates : links).push(send);
        pending.set(packet.readUInt32BE(packet.length - 4), send);
        observe(index, op);
      });
      socket.on("framereceived", ({ payload }) => {
        if (!Buffer.isBuffer(payload)) return;
        const reply = payload.readUInt16BE();
        if (![140, 150, 186].includes(reply)) return;
        const id = payload.readUInt32BE(payload.length - 4);
        const send = pending.get(id);
        if (send && send.op === (reply === 186 ? payload.readUInt16BE(2) : reply - 110)) {
          send.reply = reply;
          pending.delete(id);
          observe(index, reply);
        }
      });
    });
    await page.goto(`${url}/#workspace=${workspace}`);
    await ready(page);
    return page;
  }

  try {
    const first = await tab(1);
    const company = await first.evaluate(async () => {
      const result = await new Promise((onSuccess, onError) => NRCAssets.sendCreateAsset(
        currentRoomId, 8, 0, 0n, '{"version":1,"title":"Example AG"}', "", 0, { onSuccess, onError }));
      return String(result.asset.assetId);
    });
    const form = await openUpload(first, company);
    await holdWrites(first, company, true, stale);
    const bytes = Buffer.from(`Agreement for ${workspace}\n`);
    await form.locator('[name="file"]').setInputFiles({ name: "agreement.txt", mimeType: "text/plain", buffer: bytes });
    await form.locator('[name="title"]').fill("Agreement");
    const uploaded = first.waitForResponse(response => new URL(response.url()).pathname === "/upload");
    await form.getByRole("button", { name: "UPLOAD", exact: true }).click();
    const { fileId } = await (await uploaded).json();
    await first.waitForFunction(() => !!window.releaseCreate);
    const saved = await journal(first);
    assert.equal(saved.length, 1);
    const record = JSON.parse(saved[0][1]);
    assert.equal(record.attachment.fileId, fileId);
    assert.notDeepEqual(record.create, record.link);

    const second = await tab(2);
    const dialog = await openUpload(second, company);
    await holdWrites(second, company, false, stale);
    const resume = dialog.getByRole("button", { name: "RESUME", exact: true });
    await resume.waitFor();
    assert.deepEqual(await journal(second), saved);
    assert.deepEqual(creates.map(s => s.reply), [140]);
    const evidence = {};
    if (stale) {
      evidence.fileId = fileId;
      evidence.files = await second.evaluate(async () => (await NRCAssets.requestAllAssets(0n, 3, { fullContent: true })).assets
        .map(a => [String(a.assetId), ...a.attachments.map(x => x.fileId)]));
    } else {
      observe(2, 3);
      await resume.click();
      await second.waitForFunction(() => !!window.releaseLink);
    }
    await first.evaluate(() => releaseCreate());
    await first.waitForFunction(() => !!window.releaseLink);
    const contenders = stale ? [first] : [first, second];
    for (const page of contenders) {
      assert.equal(await page.evaluate(() => edgeCount), 0);
      assert.deepEqual(await journal(page), saved);
    }
    assert.equal(links.length, 0);
    await Promise.all(contenders.map(page => page.evaluate(() => releaseLink())));
    if (stale) {
      await first.waitForFunction(() => !!window.releaseEdge);
      evidence.company = company;
      evidence.edges = await second.evaluate(async () => (await NRCEdges.requestAllEdges(0n)).edges
        .map(e => [e.sourceType, String(e.sourceId), e.targetType, String(e.targetId), e.relation]));
      await first.evaluate(() => releaseEdge());
    }
    await form.waitFor({ state: "detached" });
    await second.waitForFunction(() => !Object.keys(localStorage).some(key => key.startsWith("nrc:pending:v1:")));
    if (stale) {
      observe(2, 3);
      await resume.click();
      await second.waitForFunction(() => {
        const status = document.querySelector(".file-assets-write-status");
        return !status || /REOPEN|RELOAD|ANOTHER TAB/i.test(status.textContent);
      });
      evidence.tabs = await Promise.all([first, second].map(page => page.evaluate(() => fileSteps)));
    } else await dialog.waitFor({ state: "detached" });

    const snapshots = await Promise.all([first, second].map(async page => {
      assert.deepEqual(await journal(page), []);
      await page.reload();
      await ready(page);
      assert.deepEqual(await journal(page), []);
      return page.evaluate(async () => {
        const { assets } = await NRCAssets.requestAllAssets(0n, 3, { fullContent: true });
        const { edges } = await NRCEdges.requestAllEdges(0n);
        return {
          files: assets.map(a => ({ id: String(a.assetId), preview: a.preview, payload: a.payload, ids: a.attachments.map(x => x.fileId) })),
          edges: edges.map(e => [String(e.edgeId), e.sourceType, String(e.sourceId), e.targetType, String(e.targetId), e.relation]),
        };
      });
    }));
    assert.deepEqual(snapshots[0], snapshots[1]);
    const { files, edges } = snapshots[0];
    assert.equal(files.length, 1);
    assert.equal(files[0].preview, record.preview);
    assert.equal(files[0].payload, record.payload);
    assert.deepEqual(files[0].ids, [fileId]);
    assert.deepEqual(edges.map(edge => edge.slice(1)), [[1, company, 1, files[0].id, 2]]);
    if (stale) await discardMalformed(first, second, company, saved[0][0], record);
    assert.deepEqual(uploads, [workspace]);
    for (const [sends, key, success] of [[creates, record.create, 140], [links, record.link, 150]]) {
      assert.deepEqual(sends.map(s => s.index).sort(), stale ? [1] : [1, 2], JSON.stringify(sends));
      assert.deepEqual([...new Set(sends.map(s => s.key))], [Buffer.from(key).toString("hex")]);
      assert.deepEqual(sends.map(s => s.reply).sort(), stale ? [success] : [success, 186]);
    }
    assert.deepEqual(errors, []);
    return { events, evidence, observation: [Number(stale), uploads.length, creates.length, new Set(creates.map(s => s.key)).size,
      links.length, new Set(links.map(s => s.key)).size, files.length, edges.length, saved.length, (await journal(first)).length] };
  } finally {
    await context.close();
  }
}

const browser = await chromium.launch();
try {
  const rows = [];
  for (const stale of [false, true]) {
    console.log(stale ? "File: stale resume after clear" : "File: race both link sends");
    rows.push(await exercise(browser, stale));
  }
  await writeFile(trace, JSON.stringify(rows) + "\n");
} finally {
  await browser.close();
}
