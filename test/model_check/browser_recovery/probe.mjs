// Run only against the disposable customer-workspace-dev.mjs fixture.
import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { chromium } from "playwright";
import { instrumentLookup, observeFile } from "./file_steps.mjs";

const { NRC_CUSTOMERS_TEST_URL: url, NRC_BROWSER_TRACE: trace, NRC_BROWSER_SCREEN: screen } = process.env;
if (!url || !trace) throw new Error("Set NRC_CUSTOMERS_TEST_URL and NRC_BROWSER_TRACE");

async function exercise(cut, events, journalSteps) {
  const profile = await fs.mkdtemp(path.join(os.tmpdir(), "nrc-recovery-"));
  const workspace = `recovery-${Date.now()}-${cut}`;
  const title = `Service agreement ${cut}`;
  const bytes = Buffer.from(`Recovery test for ${workspace}\n`);
  const uploads = [], creates = [], links = [], errors = [];
  let context, held;

  async function launch(failScope = false) {
    context = await chromium.launchPersistentContext(profile, {
      viewport: { width: 1440, height: 1100 }, deviceScaleFactor: 2, serviceWorkers: "block",
    });
    const page = context.pages()[0];
    if (cut === 5) await page.route(/\/files\.js(?:\?|$)/, instrumentLookup);
    if (failScope) await page.route("**/api/features", async route => {
      const response = await route.fetch();
      const headers = response.headers();
      delete headers["x-nrc-recovery-scope"];
      await route.fulfill({ response, headers });
    });
    page.on("pageerror", error => errors.push(error.message));
    page.on("request", request => {
      const target = new URL(request.url());
      if (request.method() === "POST" && target.pathname === "/upload") {
        uploads.push(target.searchParams.get("workspace"));
        events.push(1);
      }
    });
    page.on("websocket", socket => {
      const pending = new Map(); // Correlation IDs are scoped to a socket, unlike operation IDs.
      socket.on("framesent", ({ payload }) => {
        if (!Buffer.isBuffer(payload)) return;
        const wrapped = payload.readUInt16BE() === 81;
        const packet = wrapped ? payload.subarray(18) : payload;
        const op = packet.readUInt16BE();
        if (op !== 30 && op !== 40) return;
        if (op === 30 && packet.readUInt16BE(10) !== (cut === 4 ? 1 : 3)) return; // Company setup.
        const send = { op, key: wrapped ? payload.toString("hex", 2, 18) : null };
        // Cut 5 records the first edge at the application's send boundary.
        // Its actual transmission waits for the next empty reconciliation.
        if (!(held && op === 40 && !links.length)) events.push(op);
        (op === 30 ? creates : links).push(send);
        send.correlation = packet.readUInt32BE(packet.length - 4);
        pending.set(send.correlation, send);
      });
      socket.on("framereceived", ({ payload }) => {
        if (!Buffer.isBuffer(payload)) return;
        const reply = payload.readUInt16BE();
        if (![140, 150, 186].includes(reply)) return;
        const id = payload.readUInt32BE(payload.length - 4);
        const send = pending.get(id);
        if (send && send.op === (reply === 186 ? payload.readUInt16BE(2) : reply - 110)) {
          send.reply = reply;
          events.push(reply);
          pending.delete(id);
        }
      });
    });
    await page.goto(`${url}/#workspace=${workspace}`);
    await page.waitForFunction(() => serverReady && NRCCustomers.isEnabled());
    return page;
  }

  async function openUpload(page, company) {
    await page.click("#customersBtn");
    await page.click(`[data-company="${company}"]`);
    await page.locator("#customerFiles").getByRole("button", { name: "+ UPLOAD", exact: true }).click();
    return page.locator(".file-assets-dialog");
  }

  // Capture the journal at the send boundary and before the application sees
  // each success. Dropping the message here also prevents cache updates.
  async function instrument(page, stop) {
    await page.evaluate(stop => {
      window.journal = () => Object.entries(localStorage).filter(([key]) => key.startsWith("nrc:pending:v1:"));
      window.snapshots = [];
      if (stop === 5) {
        const send = ws.send.bind(ws);
        ws.send = packet => {
          const view = new DataView(packet);
          if (view.getUint16(0) === 81 && view.getUint16(18) === 40) {
            window.held = [...new Uint8Array(packet)];
            window.atCut = true;
          } else send(packet);
        };
      }
      const create = NRCAssets.sendCreateAsset;
      NRCAssets.sendCreateAsset = (...args) => {
        snapshots.push(["create", journal()]);
        if (stop === 1) {
          window.atCut = true;
          return 1; // Leave the caller waiting, without transmitting anything.
        }
        return create(...args);
      };
      const receive = ws.onmessage;
      ws.onmessage = function (event) {
        const op = new DataView(event.data).getUint16(0);
        if ([140, 150, 186].includes(op)) snapshots.push([op, journal()]);
        if ((stop === 2 && op === 140) || (stop === 3 && op === 150)) {
          window.atCut = true;
          return;
        }
        receive.call(this, event);
      };
    }, stop);
  }

  try {
    const first = await launch();
    if (cut === 4) {
      const id = await first.evaluate(async () => {
        const result = await new Promise((onSuccess, onError) => NRCTasks.sendCreateTask(0n,
          "Maintenance", "", 128, 0, "", 0n, [], 1, 0, "", { onSuccess, onError }));
        return String(result.task.id);
      });
      async function openTask(page) {
        await page.evaluate(id => NRCInspector.openEntity({ roomId: 0n, type: "task", id: BigInt(id) }, { subview: "comments" }), id);
        await page.locator("#taskCommentInput").waitFor();
      }
      await openTask(first);
      await instrument(first, 2);
      // Read back actual mutations under the application's Web Lock. Observe
      // the operation ID in the submitted frame independently of the slot.
      async function observe(page) {
        await page.evaluate(() => {
          window.changes = [];
          window.sampleSlot = (op, key, wire = {}) => {
            const entries = journal();
            changes.push({ op, count: entries.length,
              stored: entries.length ? JSON.parse(entries[0][1]).operationId : null, key, ...wire });
          };
          for (const method of ["setItem", "removeItem"]) {
            const original = Storage.prototype[method];
            Storage.prototype[method] = function (name, ...args) {
              const result = original.call(this, name, ...args);
              if (this === localStorage && name.startsWith("nrc:pending:v1:")) sampleSlot(method);
              return result;
            };
          }
          const send = ws.send.bind(ws);
          ws.send = packet => {
            send(packet);
            if (!(packet instanceof ArrayBuffer) || packet.byteLength < 20) return;
            const view = new DataView(packet);
            if (view.getUint16(0) === 81 && view.getUint16(18) === 30)
              sampleSlot("send", [...new Uint8Array(packet, 2, 16)], { correlation: view.getUint32(packet.byteLength - 4) });
          };
          // Replay carries the request correlation, not the operation ID.
          // Read the slot synchronously before dispatch can remove it.
          const receive = ws.onmessage;
          ws.onmessage = function (event) {
            const view = new DataView(event.data);
            if (view.getUint16(0) === 186) {
              const { opcode, originOpcode, correlationId } = NRCFrames.decodeServerFrame(view);
              sampleSlot("replay", undefined, { opcode, originOpcode, correlation: correlationId });
            }
            receive.call(this, event);
          };
        });
      }
      await observe(first);
      await first.fill("#taskCommentInput", "\nService restored");
      assert.deepEqual(await first.evaluate(() => journal()), [], "no unsubmitted draft stored");
      await first.click("#taskCommentSend");
      await first.waitForFunction(() => window.atCut);
      const saved = await first.evaluate(() => journal());
      assert.equal(saved.length, 1);
      journalSteps.push(...await first.evaluate(() => changes));
      await context.close();
      events.push(2);
      const page = await launch();
      await instrument(page, 0);
      await observe(page);
      await page.evaluate(() => {
        sampleSlot("reopened");
        const read = NRCRecovery.read;
        NRCRecovery.read = name => {
          const record = read(name);
          if (record?.operationId) {
            sampleSlot("restore", record.operationId);
            NRCRecovery.read = read;
          }
          return record;
        };
      });
      await openTask(page);
      const before = await page.evaluate(() => journal());
      assert.deepEqual(before, saved);
      assert.equal(await page.inputValue("#taskCommentInput"), "\nService restored");
      await page.fill("#taskCommentInput", "Edited draft");
      await page.click("#taskCommentSend");
      await page.locator(".nrc-dialog-message").filter({ hasText: "previous message" }).waitFor();
      await page.getByRole("button", { name: "Cancel", exact: true }).click();
      await page.fill("#taskCommentInput", "Service restored ");
      assert.deepEqual(await page.evaluate(() => journal()), saved);
      assert.equal(await page.textContent("#taskCommentSend"), "RETRY");
      assert.deepEqual(creates.map(s => s.reply), [140]);
      events.push(3);
      await page.click("#taskCommentSend");
      await page.waitForFunction(() => !journal().length && document.querySelector("#taskCommentInput")?.value === "");
      const comments = await page.evaluate(async () => (await NRCAssets.requestAllAssets(0n, 1, { fullContent: true })).assets.map(a => [String(a.parentId), a.payload]));
      assert.deepEqual(comments, [[id, "Service restored"]]);
      assert.deepEqual(creates.map(s => s.reply), [140, 186]);
      assert.equal(creates[0].key, Buffer.from(JSON.parse(saved[0][1]).operationId).toString("hex"));
      journalSteps.push(...await page.evaluate(() => changes));
      assert.deepEqual(journalSteps.filter(s => s.op === "send").map(s => Buffer.from(s.key).toString("hex")), creates.map(s => s.key));
      assert.deepEqual(errors, []);
      return [cut, uploads.length, creates.length, new Set(creates.map(s => s.key)).size, links.length,
        new Set(links.map(s => s.key)).size, comments.length, 0, before.length, await page.evaluate(() => journal().length)];
    }
    const company = await first.evaluate(async () => {
      const result = await new Promise((onSuccess, onError) => NRCAssets.sendCreateAsset(
        currentRoomId, 8, 0, 0n, '{"version":1,"title":"Example AG"}', "", 0, { onSuccess, onError }));
      return String(result.asset.assetId);
    });
    async function prepare(page) {
      const form = await openUpload(page, company);
      await form.locator('[name="file"]').setInputFiles({ name: "agreement.txt", mimeType: "text/plain", buffer: bytes });
      await form.locator('[name="title"]').fill(title);
      return form;
    }
    const form = await prepare(first);
    await instrument(first, cut);
    if (cut === 5) await observeFile(first, workspace, uploads, false);
    let lostId;
    if (cut === 0) await first.route("**/upload?*", async route => {
      const response = await route.fetch();
      lostId = (await response.json()).fileId;
      await route.abort();
    });
    const uploaded = cut === 0 ? null : first.waitForResponse(response => new URL(response.url()).pathname === "/upload");
    await form.getByRole("button", { name: "UPLOAD", exact: true }).click();
    let page, before, response;
    if (cut === 0) {
      await first.waitForFunction(() => document.querySelector(".file-assets-write-status")?.textContent.includes("fetch"));
      assert.deepEqual(await first.evaluate(() => journal()), []);
      assert.equal(creates.length, 0);
      await context.close();
      events.push(2);
      page = await launch();
      await instrument(page, 0);
      const retry = await prepare(page);
      before = await page.evaluate(() => journal());
      const result = page.waitForResponse(response => new URL(response.url()).pathname === "/upload");
      events.push(3);
      await retry.getByRole("button", { name: "UPLOAD", exact: true }).click();
      response = await result;
      await retry.waitFor({ state: "detached" });
    } else {
      response = await uploaded;
      await first.waitForFunction(() => window.atCut);
    }
    assert.ok(response.ok());
    const { fileId } = await response.json();
    if (cut === 0) assert.equal(fileId, lostId);
    const saved = cut === 0 ? await page.evaluate(() => snapshots[0][1]) : await first.evaluate(() => journal());
    assert.equal(saved.length, 1);
    if (cut !== 0) for (const [op, snapshot] of await first.evaluate(() => snapshots)) assert.deepEqual(snapshot, saved, `cut ${cut} at ${op}`);
    const record = JSON.parse(saved[0][1]);
    assert.equal(record.attachment.fileId, fileId);
    assert.equal(JSON.parse(record.payload).title, title);
    assert.equal(JSON.parse(record.preview).title, title);
    for (const key of [record.create, record.link]) {
      assert.equal(key.length, 16);
      assert.deepEqual([...Buffer.from(key)], key);
      assert.ok(key.some(Boolean));
    }
    assert.notDeepEqual(record.create, record.link);
    if (cut !== 0) {
      if (cut === 5) {
        held = await first.evaluate(() => window.held);
        journalSteps.push(...await first.evaluate(() => changes));
        assert.equal(Buffer.from(held).readUInt16BE(18), 40);
        events.push(40);
      }
      await context.close();
      events.push(2);
      page = await launch(cut === 2);
      if (cut === 2) {
        const blocked = await openUpload(page, company);
        assert.match(await blocked.locator('[role="status"]').textContent(), /RELOAD/);
        assert.ok(await blocked.locator('[type="submit"]').isDisabled());
        await page.unroute("**/api/features");
        await page.reload();
        await page.waitForFunction(() => serverReady && NRCCustomers.isEnabled());
      }
      await instrument(page, 0);
      if (held) await observeFile(page, workspace, uploads, true);
      const dialog = await openUpload(page, company);
      const resume = dialog.getByRole("button", { name: "RESUME", exact: true });
      await resume.waitFor();
      assert.equal(await dialog.locator('[name="title"]').inputValue(), title);
      if (screen && cut === 2) await dialog.screenshot({ path: screen });
      if (cut === 3) {
        await page.evaluate(() => document.documentElement.setAttribute("data-theme", "dark"));
        await page.setViewportSize({ width: 390, height: 844 });
        assert.ok(await dialog.evaluate(el => el.scrollWidth <= el.clientWidth));
        if (screen) await dialog.screenshot({ path: screen.replace(/\.png$/, "-mobile.png") });
      }
      before = await page.evaluate(() => journal());
      assert.deepEqual(before, saved);
      if (cut === 2) {
        // Rotate the scope while FORGET is queued behind a different lock holder.
        const key = saved[0][0];
        await page.evaluate(key => new Promise(ready => {
          navigator.locks.request(key, () => new Promise(resolve => {
            window.releaseJournal = resolve;
            ready();
          }));
        }), key);
        await dialog.getByRole("button", { name: "FORGET RETRY" }).click();
        await page.waitForFunction(async key => (await navigator.locks.query()).pending.some(lock => lock.name === key), key);
        await page.route("**/api/features", route => route.fulfill({
          json: { customers: true }, headers: { "X-NRC-Recovery-Scope": "b".repeat(64) },
        }));
        assert.ok(await page.evaluate(() => NRCRecovery.identify()));
        await page.evaluate(() => releaseJournal());
        await dialog.getByText(/RETRY CHANGED OR UNAVAILABLE/).waitFor();
        assert.deepEqual(await page.evaluate(() => journal()), saved);
        await page.unroute("**/api/features");
        assert.ok(await page.evaluate(() => NRCRecovery.identify()));
      }
      assert.deepEqual(uploads, [workspace]);
      assert.deepEqual(creates.map(s => s.reply), cut >= 2 ? [140] : [], "no automatic create");
      assert.deepEqual(links.map(s => s.reply), cut === 3 ? [150] : [], "no automatic link");
      if (cut === 1) {
        await page.route("**/files/*", route => route.fulfill({ status: 404 }), { times: 1 });
        await resume.click();
        await dialog.getByText(/CANNOT VERIFY/).waitFor();
        assert.deepEqual(await page.evaluate(() => journal()), saved);
        assert.equal(creates.length, 0);
        const stalled = new Promise(resolve => page.route("**/files/*", route => resolve(route), { times: 1 }));
        await resume.click();
        const route = await stalled;
        await dialog.getByRole("button", { name: "CANCEL", exact: true }).click();
        await dialog.getByText(/TRANSFER CANCELLED/).waitFor();
        await route.abort();
        assert.deepEqual(await page.evaluate(() => journal()), saved);
        assert.equal(creates.length, 0);
      }
      if (held) await page.evaluate(bytes => {
        const create = NRCEdges.sendCreateEdge;
        NRCEdges.sendCreateEdge = (...args) => {
          const delayed = new WebSocket(getWsUrl());
          delayed.binaryType = "arraybuffer";
          delayed.onmessage = async ({ data }) => {
            const op = new DataView(data).getUint16(0);
            if (op === 100) delayed.send(new Uint8Array(bytes));
            if (op === 150) {
              delayed.close();
              await lateSuccess(bytes, data);
              create(...args);
            }
          };
          return true;
        };
      }, held);
      events.push(3);
      await resume.click();
      await dialog.waitFor({ state: "detached" });
    }
    for (const [op, snapshot] of await page.evaluate(() => snapshots)) assert.deepEqual(snapshot, saved, `resume ${cut} at ${op}, ${JSON.stringify({creates,links})}`);
    const end = await page.evaluate(() => journal());
    assert.deepEqual(end, []);
    const { files, edges } = await page.evaluate(async () => {
      const { assets } = await NRCAssets.requestAllAssets(0n, 3, { fullContent: true });
      const { edges } = await NRCEdges.requestAllEdges(0n);
      return {
        files: assets.map(a => ({ id: String(a.assetId), preview: a.preview, payload: a.payload, ids: a.attachments.map(x => x.fileId) })),
        edges: edges.map(e => [e.sourceType, String(e.sourceId), e.targetType, String(e.targetId), e.relation]),
      };
    });
    assert.equal(files.length, 1);
    assert.equal(files[0].preview, record.preview);
    assert.equal(files[0].payload, record.payload);
    assert.deepEqual(files[0].ids, [fileId]);
    assert.equal(edges.length, 1, `cut ${cut}: ${edges.length} persisted edges`);
    assert.deepEqual(edges, [[1, company, 1, files[0].id, 2]]);
    if (held) {
      journalSteps.push(...await page.evaluate(() => changes));
      const sends = journalSteps.filter(step => step.op === "send");
      for (const [i, wire] of [creates[0], links[0], creates[1], links[1]].entries()) {
        assert.equal(Buffer.from(sends[i].key).toString("hex"), wire.key);
        assert.equal(sends[i].correlation, wire.correlation);
        sends[i].reply = wire.reply;
      }
      assert.equal(journalSteps[0].size, bytes.length);
      assert.equal(journalSteps[0].fileId, fileId);
    }
    const download = await context.request.get(`${url}/files/${fileId}?workspace=${workspace}`);
    assert.ok(download.ok());
    assert.deepEqual(await download.body(), bytes);
    assert.deepEqual(uploads, cut === 0 ? [workspace, workspace] : [workspace]);
    const distinct = (sends, key) => {
      const keys = new Set(sends.map(send => send.key));
      assert.deepEqual([...keys], [Buffer.from(key).toString("hex")]);
      assert.ok(sends.every((send, i) => send.reply === (i ? 186 : send.op + 110)), JSON.stringify(sends));
      return keys.size;
    };
    assert.deepEqual(errors, []);
    return [cut, uploads.length, creates.length, distinct(creates, record.create), links.length,
      distinct(links, record.link), files.length, edges.length, before.length, end.length];
  } finally {
    await context?.close();
    await fs.rm(profile, { recursive: true, force: true });
  }
}

const rows = [];
for (const cut of process.argv.includes("--edge-only") ? [5] : [0, 1, 2, 3, 4, 5]) {
  console.log(`Browser restart cut ${cut}`);
  const events = [], journalSteps = [];
  const observation = await exercise(cut, events, journalSteps);
  rows.push({ events, observation, journalSteps });
}
await fs.writeFile(trace, JSON.stringify(rows) + "\n");
