import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import vm from "node:vm";

function setup() {
  const assets = new Map();
  const window = {
    NRCFiles: {},
    NRCAssets: {
      AssetType: { Note: 5, File: 3, Slice: 11 },
      roomAssets: new Map([[0n, assets]]),
      getAssetTypeLabel: type => ({ 5: "NOTE", 3: "FILE", 8: "COMPANY", 11: "SLICE" })[type],
    },
    NRCEdges: { TargetType: { Asset: 1, Task: 2 }, RelationTypeNames: { 1: "references", 7: "member-of" } },
  };
  const context = vm.createContext({
    window, document: { addEventListener() {} }, console,
    HTMLElement: class {}, customElements: { define() {} },
    escapeHtml: value => String(value).replaceAll("&", "&amp;").replaceAll("<", "&lt;"),
  });
  for (const file of ["links-ui.js", "notes.js"]) {
    vm.runInContext(fs.readFileSync(`client/${file}`, "utf8"), context);
  }
  vm.runInContext("sharedNoteAsset = { convId: 0n, assetId: 10n };", context);
  return { context, assets };
}

const outgoing = (type, id, relation = 1) => ({ sourceType: 1, sourceId: 10n, targetType: type, targetId: id, relation });
const incoming = (type, id) => ({ sourceType: type, sourceId: id, targetType: 1, targetId: 10n, relation: 1 });

test("share rows use real asset kinds and names, preserve note buttons, and exclude files", () => {
  const s = setup();
  s.assets.set(30n, { assetType: 11, preview: JSON.stringify({ name: "Release <September>" }) });
  s.assets.set(31n, { assetType: 5, preview: JSON.stringify({ title: "Architecture" }) });
  s.assets.set(32n, { assetType: 8, preview: JSON.stringify({ title: "Example company" }) });
  s.assets.set(33n, { assetType: 3, preview: JSON.stringify({ title: "Separate file" }) });
  s.context.edges = [outgoing(1, 30n, 7), incoming(1, 31n), outgoing(1, 32n), outgoing(1, 33n), outgoing(1, 34n), outgoing(2, 29n)];
  const html = vm.runInContext("renderSharedLinkedNodes(sharedNoteAsset, edges)", s.context);
  assert.match(html, /<div[^>]*data-type="SLICE"[^>]*data-id="30"/);
  assert.match(html, /Release &lt;September>/);
  assert.match(html, /<button[^>]*data-type="NOTE"[^>]*data-id="31"/);
  assert.match(html, /references ←/);
  assert.match(html, /data-type="COMPANY"/);
  assert.match(html, /Example company/);
  assert.doesNotMatch(html, /Separate file|data-id="33"/);
  assert.match(html, /Note #34/);
  assert.match(html, /TASK #29/);
  assert.doesNotMatch(html, /<button[^>]*data-id="34"/);
});
