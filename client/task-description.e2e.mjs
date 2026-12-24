// UTF-8 byte boundaries in the production task editor and request encoder.
// node client/task-description.e2e.mjs
import assert from "node:assert/strict";
import { chromium } from "playwright";
import { fileURLToPath } from "node:url";

const browser = await chromium.launch({ headless: true });
const page = await browser.newPage({ viewport: { width: 1600, height: 1000 }, locale: "en-US", serviceWorkers: "block" });
const errors = [];
page.on("pageerror", error => errors.push(error.message));
try {
  await page.routeWebSocket("**/*", socket => socket.onMessage(() => {}));
  await page.route("http://nrc.test/**", async route => {
    const path = new URL(route.request().url()).pathname;
    try { await route.fulfill({ path: fileURLToPath(new URL(`.${path === "/" ? "/index.html" : path}`, import.meta.url)) }); }
    catch { await route.fulfill({ status: 404, body: "Not found" }); }
  });
  await page.goto("http://nrc.test");
  await page.waitForFunction(() => window.NRCInspector && window.NRCTasks);
  await page.evaluate(async () => {
    currentRoomId = 7n;
    currentWorkspaceId = "task-description";
    myNickname = "tester";
    serverReady = true;
    const task = { id: 469n, convId: 0n, title: "Task with image references", description: "",
      status: 1, priority: 128, color: 0, createdBy: "tester", createdAt: 1n, updatedAt: 1n,
      completedAt: 0n, attachments: [], assignee: "", project: "" };
    roomTasks.set(0n, new Map([[469n, task]]));
    NRCAssets.roomAssets.set(0n, new Map());
    NRCLinksUI.loadLinks = async () => {};
    window.__sends = [];
    ws.send = data => window.__sends.push(Array.from(new Uint8Array(data)));
    await NRCInspector.openEntity({ roomId: 0n, type: "task", id: 469n });
  });
  await page.locator("#taskDetailToggleFocus").click();
  const editor = page.locator("#taskDetailDesc");
  await editor.waitFor({ state: "visible" });
  assert.equal(await editor.getAttribute("maxlength"), "4096");
  for (const size of [2049, 4096, 4097]) {
    const description = "ä".repeat(Math.floor(size / 2)) + "x".repeat(size % 2);
    await editor.fill(description);
    assert.equal(await page.locator("#taskDetailDescStats").textContent(), `${size.toLocaleString("en-US")} / 4,096 BYTES`);
    const before = await page.evaluate(() => __sends.length);
    await page.locator("#taskDetailSave").click();
    const ops = await page.evaluate(before => __sends.slice(before).map(bytes => bytes[1]), before);
    assert.deepEqual(ops, size <= 4096 ? [81] : []);
    if (size <= 4096) {
      const sent = await page.evaluate(() => __sends.at(-1));
      // C_UpdateTask: opcode, conv_id, task_id, empty title, description length.
      assert.deepEqual(sent.slice(0, 2), [0, 81]);
      assert.equal(new DataView(Uint8Array.from(sent).buffer).getBigInt64(20), 1n);
      const bytes = Uint8Array.from(sent.slice(28));
      assert.equal(new DataView(bytes.buffer).getUint16(0), 21);
      assert.equal(new DataView(bytes.buffer).getUint16(20), size);
      assert.equal(new TextDecoder().decode(bytes.slice(22, 22 + size)), description);
      // The fake transport must acknowledge this save before the next byte-
      // boundary case; detail saves now serialize until their ACK arrives.
      await page.evaluate(description => {
        const bytes = Uint8Array.from(__sends.at(-1));
        const correlationId = new DataView(bytes.buffer).getUint32(bytes.length - 6);
        const task = { ...roomTasks.get(0n).get(469n), description };
        const decode = NRCFrames.decodeServerFrame;
        NRCFrames.decodeServerFrame = () => ({ task, correlationId });
        try { NRCTasks.handleTaskUpdated(new DataView(new ArrayBuffer(0))); }
        finally { NRCFrames.decodeServerFrame = decode; }
      }, description);
    }
  }
  for (const theme of ["white", "matte-black"]) {
    for (const width of [1600, 390]) {
      await page.setViewportSize({ width, height: 1000 });
      await page.evaluate(async theme => {
        document.documentElement.dataset.theme = theme;
        taskDetailDirty = false; // Reset the fixture draft, then open the responsive drawer normally.
        await NRCInspector.openEntity({ roomId: 0n, type: "task", id: 469n });
      }, theme);
      await page.locator("#taskDetailToggleFocus").click();
      await editor.fill("ä".repeat(2048));
      assert.equal(await editor.isVisible(), true);
      assert.equal(await page.locator("#taskDetailDescStats").textContent(), "4,096 / 4,096 BYTES");
      if (process.env.NRC_DESCRIPTION_SCREENSHOTS) {
        await page.locator(".detail-edit-label-row").screenshot({ path: `${process.env.NRC_DESCRIPTION_SCREENSHOTS}/task-description-${theme}-${width}.png` });
      }
    }
  }
  // A checkbox conflict leaves the checked Markdown in the editor, still
  // guarded against the revision displayed before the peer's broadcast.
  await page.evaluate(() => {
    const task = { ...roomTasks.get(0n).get(469n), description: "- [ ] original", updatedAt: 10n };
    roomTasks.get(0n).set(task.id, task);
    showTaskDetailPanel(task);
    document.querySelector(".task-detail-doc-body input[data-nrc-markdown-checkbox]").click();
    const bytes = Uint8Array.from(__sends.findLast(bytes => bytes[1] === 81));
    const correlationId = new DataView(bytes.buffer).getUint32(bytes.length - 6);
    const decode = NRCFrames.decodeServerFrame;
    NRCFrames.decodeServerFrame = () => ({ task: { ...task, updatedAt: 11n, description: "peer" }, correlationId: 0 });
    try { NRCTasks.handleTaskUpdated(new DataView(new ArrayBuffer(0))); }
    finally { NRCFrames.decodeServerFrame = decode; }
    if (!handleTaskErrorResponse(21, correlationId, "Version conflict")) throw Error(`No checkbox RPC ${correlationId}`);
    if (!document.getElementById("taskDetailDesc")) throw Error(`Missing editor ${selectedTaskId} ${descriptionFocusMode}`);
  });
  assert.equal(await editor.inputValue(), "- [x] original");
  assert.equal(await page.evaluate(() => taskDetailDirty), true);
  await page.locator("#taskDetailSave").click();
  assert.equal(await page.evaluate(() => new DataView(Uint8Array.from(__sends.at(-1)).buffer).getBigInt64(20)), 10n);
  assert.deepEqual(errors, []);
  console.log("PASS: task descriptions accept 2049/4096 UTF-8 bytes, reject 4097, and preserve request bytes");
} finally {
  await browser.close();
}
