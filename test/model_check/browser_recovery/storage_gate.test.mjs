import assert from "node:assert/strict";
import { test } from "node:test";
import { chromium } from "playwright";
import { installGate } from "./storage.mjs";

test("only the matching, confirmed upload may queue a single create and link", async t => {
  const browser = await chromium.launch();
  t.after(() => browser.close());
  const fileURL = "https://upload.test/files/blob";
  const saved = JSON.stringify({ create: Array(16).fill(1), link: Array(16).fill(2) });
  const page = await browser.newPage();
  await page.route("https://upload.test/**", route => route.fulfill({ status: 200, contentType: "text/html", body: "" }));
  for (const mode of ["valid", "early", "duplicate", "wrong-id", "replaced", "ordinary"]) {
    await page.goto("https://upload.test/");
    await page.evaluate(saved => {
      localStorage.setItem("slot", saved);
      window.ws = { send() { throw Error("unexpected release"); } };
    }, saved);
    await page.evaluate(installGate, { tab: 1, slot: ["slot", saved], fileURL });
    const { log, error, retained } = await page.evaluate(async ({ mode, fileURL }) => {
      function send(op, id) {
        const packet = new ArrayBuffer(20), view = new DataView(packet);
        view.setUint16(0, 81);
        new Uint8Array(packet, 2, 16).fill(id);
        view.setUint16(18, op);
        ws.send(packet);
      }
      const response = fetch(fileURL, { method: "HEAD", headers: mode === "ordinary" ? {} : { "X-NRC-Confirm-Upload": "1" } });
      if (mode === "early") send(30, 1);
      await response;
      if (mode === "replaced") localStorage.setItem("slot", "{}");
      if (mode !== "early") send(30, mode === "wrong-id" ? 2 : 1);
      const original = window.release30;
      if (mode === "duplicate") send(30, 1);
      if (mode === "valid") send(40, 2);
      return { log: window.gateLog.map(row => row[1]), error: window.gateError, retained: !!original && original === window.release30 };
    }, { mode, fileURL });
    if (mode === "valid") {
      assert.deepEqual(log, [200, 30, 40]);
      assert.equal(error, undefined);
    } else {
      assert.ok(error, mode);
      if (mode === "early") assert.deepEqual(log, [30, 200]);
      if (mode === "duplicate") assert.deepEqual(log, [200, 30, 30]);
    }
    assert.equal(retained, mode === "valid" || mode === "duplicate", mode);
  }
});
