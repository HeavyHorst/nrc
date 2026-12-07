// The slice register's filters and its pages: the filters are the server's, so a
// page carries only what matches, and the register asks for the next page as the
// reader reaches the end of the drawn rows.
// Production scripts and CSS, with disposable browser-local fixtures.
// node client/slice-filters.e2e.mjs
import assert from "node:assert/strict";
import { chromium } from "playwright";
import { fileURLToPath } from "node:url";

const browser = await chromium.launch({ headless: true });
const page = await browser.newPage({ viewport: { width: 1600, height: 1000 }, deviceScaleFactor: 2, serviceWorkers: "block" });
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
  await page.waitForFunction(() => window.NRCAssets && window.NRCViewManager && window.NRCSlices);

  // The fixture is a small server: it holds the workspace's slices, filters them
  // the way the request asks, orders them the way the register orders (closed
  // sink, movement desc, ID asc) and answers one page per request.
  await page.evaluate(() => {
    const encoder = new TextEncoder();
    const decoder = new TextDecoder("utf-8", { ignoreBOM: true });
    const bytes = (value) => encoder.encode(value ?? "");

    // Mirrors protocol/tasks.odin serializeTaskSliceList and the unit suite.
    function sliceListFrame({ correlationId, slices, total, hasMore, nextCursor }) {
      const names = slices.map((slice) => bytes(slice.name));
      const owners = slices.map((slice) => bytes(slice.owner));
      let size = 2 + 8 + 1 + 2 + 1 + 1 + 8 + 8 + 4 + 4 + 4 + 2 + 4 + 8 * slices.length;
      slices.forEach((slice, index) => { size += 2 + names[index].length + 8 + 2 + owners[index].length + 1 + 16 + 16; });
      const buffer = new ArrayBuffer(size);
      const view = new DataView(buffer);
      let offset = 0;
      view.setUint16(offset, 164, false); offset += 2;
      view.setBigUint64(offset, 0n, false); offset += 8;
      view.setUint8(offset, 1); offset += 1;
      view.setUint16(offset, slices.length, false); offset += 2;
      slices.forEach((slice, index) => {
        view.setUint16(offset, names[index].length, false); offset += 2;
        new Uint8Array(buffer, offset, names[index].length).set(names[index]); offset += names[index].length;
        view.setBigUint64(offset, BigInt(slice.sliceId), false); offset += 8;
        view.setUint16(offset, owners[index].length, false); offset += 2;
        new Uint8Array(buffer, offset, owners[index].length).set(owners[index]); offset += owners[index].length;
        view.setUint8(offset, slice.closed ? 1 : 0); offset += 1;
        view.setUint16(offset, slice.backlog ?? 0, false); offset += 2;
        view.setUint16(offset, slice.todo ?? 0, false); offset += 2;
        view.setUint16(offset, slice.inProgress ?? 0, false); offset += 2;
        view.setUint16(offset, slice.done ?? 0, false); offset += 2;
        view.setUint16(offset, slice.blocked ?? 0, false); offset += 2;
        view.setUint16(offset, slice.notes ?? 0, false); offset += 2;
        view.setUint16(offset, slice.files ?? 0, false); offset += 2;
        view.setUint16(offset, slice.tickets ?? 0, false); offset += 2;
        view.setBigInt64(offset, 0n, false); offset += 8;
        view.setBigInt64(offset, slice.movedAt, false); offset += 8;
      });
      view.setUint8(offset, hasMore ? 1 : 0); offset += 1;
      view.setUint8(offset, nextCursor?.closed ? 1 : 0); offset += 1;
      view.setBigInt64(offset, nextCursor?.sortAt ?? 0n, false); offset += 8;
      view.setBigUint64(offset, nextCursor?.sliceId ?? 0n, false); offset += 8;
      view.setUint32(offset, total, false); offset += 4;
      view.setUint32(offset, 0, false); offset += 4;
      view.setUint32(offset, 0, false); offset += 4;
      view.setUint16(offset, 0, false); offset += 2;
      view.setUint32(offset, correlationId, false); offset += 4;
      for (const slice of slices) { view.setBigUint64(offset, slice.groupId ?? 0n, false); offset += 8; }
      if (offset !== size) throw new Error("the fixture frame does not fill its declared size");
      return new DataView(buffer);
    }

    // The request body carries no opcode: conv_id, the flags, the owner, the name,
    // the page bound, the cursor and the correlation id.
    function requestOf(view) {
      const ownerLength = view.getUint16(12, false);
      const owner = decoder.decode(new Uint8Array(view.buffer, view.byteOffset + 14, ownerLength));
      let offset = 14 + ownerLength;
      const hasName = view.getUint8(offset) === 1;
      offset += 1;
      const nameLength = view.getUint16(offset, false);
      offset += 2;
      const name = decoder.decode(new Uint8Array(view.buffer, view.byteOffset + offset, nameLength));
      offset += nameLength;
      const limit = view.getUint16(offset, false);
      offset += 2;
      const hasCursor = view.getUint8(offset) === 1;
      offset += 1;
      let cursor = null;
      if (hasCursor) {
        cursor = { closed: view.getUint8(offset) === 1, sortAt: view.getBigInt64(offset + 1, false), sliceId: view.getBigUint64(offset + 9, false) };
        offset += 17;
      }
      const flagsAt = offset + 6 + view.getUint16(offset + 4, false);
      return {
        includeClosed: view.getUint8(10) === 1,
        hasOwner: view.getUint8(11) === 1,
        owner, hasName, name, limit, cursor,
        correlationId: view.getUint32(offset, false),
        group: view.getUint8(flagsAt) & 4 ? view.getBigUint64(flagsAt + 1, false) : null,
        project: view.byteLength > offset + 4 ? decoder.decode(new Uint8Array(view.buffer, view.byteOffset + offset + 6, view.getUint16(offset + 4, false))) : "",
      };
    }

    // The ordinary register orders by closure, movement and slice ID.
    function less(left, right) {
      if (left.closed !== right.closed) return !left.closed;
      if (left.sortAt !== right.sortAt) return left.sortAt > right.sortAt;
      return left.sliceId < right.sliceId;
    }
    const key = (slice) => ({ closed: slice.closed, sortAt: slice.movedAt, sliceId: slice.sliceId });

    const slices = [];
    for (let i = 0; i < 120; i++) {
      slices.push({ name: `Tester work ${String(i + 1).padStart(3, "0")}`, sliceId: BigInt(1000 + i), owner: "tester", closed: false, movedAt: BigInt(9000 - i), todo: i % 3 === 0 ? 1 : 0 });
    }
    for (let i = 0; i < 20; i++) {
      slices.push({ name: `Anke work ${String(i + 1).padStart(3, "0")}`, sliceId: BigInt(2000 + i), owner: "anke", closed: false, movedAt: BigInt(8000 - i), backlog: 1 });
    }
    for (let i = 0; i < 10; i++) {
      slices.push({ name: `Unowned work ${String(i + 1).padStart(3, "0")}`, sliceId: BigInt(3000 + i), owner: "", closed: false, movedAt: BigInt(7000 - i) });
    }
    window.__fixtureRequests = [];
    let groups = [];
    const requestAllAssets = NRCAssets.requestAllAssets;
    NRCAssets.requestAllAssets = (room, type, opts) => type === 20 ? Promise.resolve({ assets: groups }) : requestAllAssets(room, type, opts);
    window.__fixtureGroups = () => {
      groups = [{ assetId: 321n, assetType: 20, convId: 0n, preview: "Core Server" }, { assetId: 654n, assetType: 20, convId: 0n, preview: "Marketplace" }, { assetId: 789n, assetType: 20, convId: 0n, preview: "Entwicklerplattform" }];
      slices[0].name = "Sharded Persistence";
      slices[1].name = "WebSocket Send Path";
      slices[2].name = "Customer Records";
      slices[0].groupId = slices[1].groupId = 321n;
      slices[0].todo = 0;
      window.__fixtureAssignTask = (count = 1) => {
        const edges = Array.from({ length: count }, (_, i) => ({
          convId: 0n, edgeId: BigInt(i + 1), relation: 7, sourceType: 2, sourceId: BigInt(42 + i),
          targetType: 1, targetId: slices[0].sliceId,
        }));
        slices[0].todo = count;
        NRCEdges.getEdgesForEntity = (_room, _type, id) => id === slices[0].sliceId ? edges : [];
        NRCTasks.requestTasksByIds = async (_room, ids) => ids.map(id => ({
          id, title: id === 42n ? "Remotely assigned task" : "Second assigned task", status: 1, priority: 3, createdAt: 1n,
        }));
        NRCSlices.onEdgeChanged(edges.at(-1), "created");
      };
      slices[1].inProgress = 3;
      slices[2].done = 5;
      slices.splice(3);
      slices.push({ name: "Amp runner migration", sliceId: 4000n, groupId: 789n, owner: "tester", closed: true, movedAt: 6000n, done: 4, projects: ["NRC"] });
      window.__fixtureSliceWrites = [];
      NRCAssets.requestAsset = (room, id, options) => {
        const slice = slices.find(row => row.sliceId === id);
        const grouped = options.storedPreview && slice.groupId != null;
        const asset = { assetId: id, assetType: 11, preview: JSON.stringify({ version: grouped ? 2 : 1, name: slice.name, owner: slice.owner, group_id: String(grouped ? slice.groupId : 321n), outcome: "Keep workspace storage restart-safe." }) };
        if (slice === slices[0]) {
          asset.preview = `${asset.preview.slice(0, -1)},"closed_\\u0061t":9223372036854775807,"extra":{"closed_at":9007199254740993}}`;
        }
        NRCAssets.roomAssets.get(room).set(id, asset);
        options.onSuccess({ asset });
      };
      NRCAssets.sendUpdateAsset = (_room, id, preview, _payload, _type, _correlation, options) => {
        window.__fixtureSliceWrites.push(preview);
        const record = JSON.parse(preview);
        if (record.version === 2 && record.group_id !== undefined) slices.find(row => row.sliceId === id).groupId = BigInt(record.group_id);
        options.onSuccess();
        return 1;
      };
      NRCSlices.requestList({ force: true });
    };

    currentRoomId = 7n;
    currentWorkspaceId = "slice-filters";
    myNickname = "tester";
    serverReady = true;

    NRCAssets.roomAssets.set(0n, new Map());
    NRCAssets.requestPersonList = async opcode => {
      if (opcode !== 65) throw new Error(`Unexpected person facet ${opcode}`);
      return [...new Set(slices.map(slice => slice.owner).filter(Boolean))].sort();
    };
    NRCTaskQuery.requestProjects = () => {};
    NRCTaskQuery.getProjects = () => ["NRC", "srv"];
    let noteProjects = ["Notes", "Unused"];
    NRCAssets.sendListNoteProjects = (room, options) => options.onSuccess({ projects: noteProjects });
    slices.forEach(slice => { slice.projects = slice.owner === "tester" ? ["NRC", "srv"] : slice.owner === "anke" ? ["Notes"] : []; });
    window.__setNoteProject = (project, correlationId = 0) => {
      noteProjects = [project, "Unused"];
      slices.filter(slice => slice.owner === "anke").forEach(slice => { slice.projects = [project]; });
      NRCSlices.onAssetChanged({ convId: 0n, assetId: 9999n, assetType: 5, preview: JSON.stringify({ project }) }, "mutation", correlationId);
    };
    NRCEdges.getEdgesForEntity = () => [];
    NRCEdges.requestEdgePage = () => Promise.resolve({});

    const send = ws.send.bind(ws);
    ws.send = (buffer) => {
      const view = new DataView(buffer);
      if (view.getUint16(0, false) !== 56) { send(buffer); return; }
      const request = requestOf(view);
      window.__fixtureRequests.push(request);
      const pageKey = request.hasName ? slice => ({ ...key(slice), sortAt: -slice.sliceId }) : key;
      const before = request.hasName ? (left, right) => left.sortAt < right.sortAt : less;
      let matching = slices.slice()
        .filter((slice) => (request.includeClosed || !slice.closed) &&
          (request.group === null || request.group === (slice.groupId ?? 0n)) &&
          (!request.hasOwner || slice.owner === request.owner) &&
          (!request.project || slice.projects.includes(request.project)) &&
          (!request.hasName || slice.name.toLowerCase().includes(request.name.toLowerCase())))
        .sort((left, right) => (before(pageKey(left), pageKey(right)) ? -1 : 1));
      const total = request.hasName ? 0 : matching.length;
      if (request.cursor) matching = matching.filter((slice) => before(request.cursor, pageKey(slice)));
      const page = matching.slice(0, request.limit);
      const hasMore = matching.length > page.length;
      const last = page[page.length - 1];
      const frame = sliceListFrame({
        correlationId: request.correlationId,
        slices: page,
        total,
        hasMore,
        nextCursor: hasMore && last ? pageKey(last) : null,
      });
      if (window.__failNextSliceList) {
        window.__failNextSliceList = false;
        frame.setUint8(10, 0);
      }
      window.NRCSlices.handleSliceList(frame);
    };
    setTaskGrouping("slices");
    showKanban();
  });
  await page.waitForSelector("#sliceRegisterList .slice-row");

  const rows = () => page.locator("#sliceRegisterList .slice-row").count();
  const head = () => page.locator("#sliceResultsCount").textContent();
  const status = () => page.locator("#sliceStatus").textContent();
  const rowNames = () => page.locator("#sliceRegisterList .slice-row-title").allTextContents();
  const chooseOwner = async (value) => {
    await page.locator("#sliceOwnerFilter-trigger").click();
    await page.locator(`.custom-select__option[data-value="${value}"]`).click();
  };
  const scrollToEnd = () => page.evaluate(() => {
    const register = document.querySelector("#sliceView .slice-register");
    register.scrollTop = register.scrollHeight;
  });

  // One page is drawn, and the head says how many of the listing's slices that is.
  assert.equal(await rows(), 100, "the register draws one page");
  assert.equal(await head(), "100 / 150 SLICES / 34 OPEN");
  assert.equal(await page.locator("#sliceRegisterList .slice-row").first().getAttribute("data-slice-id"), "1000");

  // Anke owns only records beyond the first page, but is already selectable.
  assert.equal(await page.locator('#sliceOwnerFilter option[value="anke"]').count(), 1);

  // Reaching the end of the drawn rows asks for the next page.
  await scrollToEnd();
  await page.waitForFunction(() => document.querySelectorAll("#sliceRegisterList .slice-row").length === 150);
  assert.equal(await head(), "150 SLICES / 60 OPEN", "the whole listing is drawn");
  // The register's own requests are the unfiltered ones; the attention register
  // reads its own listing (owner = me) beside them.
  const registerRequests = await page.evaluate(() => window.__fixtureRequests.filter((request) => !request.hasOwner));
  assert.equal(registerRequests.length, 2, "the register asked for the two pages it drew");
  assert.equal(registerRequests[0].limit, 100, "the register asks for a page at a time");
  assert.equal(registerRequests[0].cursor, null, "the first page carries no cursor");
  assert.equal(registerRequests[1].cursor.closed, false, "the next page asks where the previous one stopped");
  assert.equal(registerRequests[1].cursor.sliceId, 1099n, "the cursor names the last drawn slice");

  // The owner filter is the server's: the request carries it, and only the rows it
  // matches arrive. The register was scrolled to its end, so the filtered page that
  // does not fill the viewport is followed by the next one without a scroll.
  await chooseOwner("me");
  await page.waitForFunction(() => document.querySelectorAll("#sliceRegisterList .slice-row").length === 120);
  const mineRequest = await page.evaluate(() => window.__fixtureRequests.find((request) => request.hasOwner));
  assert.equal(mineRequest.hasOwner, true);
  assert.equal(mineRequest.owner, "tester", "MY SLICES resolves to the reader's own name");
  assert.equal(await head(), "120 SLICES / 40 OPEN");
  assert.equal((await rowNames()).every((name) => name.startsWith("Tester work")), true, "only the reader's slices are drawn");

  // The walk at the end of the drawn rows asks for the next page too: the cursor is
  // put back to where the first page ended, as a reader who never scrolled has it.
  await page.evaluate(() => {
    const state = window.NRCSlices.getState();
    const last = state.slices[99];
    state.slices.length = 100;
    state.cursor = { closed: last.flags !== 0, sortAt: last.lastMovedAt, sliceId: last.sliceId };
    state.hasMore = true;
    state.selected = last.sliceId;
    window.NRCSlices.render();
  });
  await page.locator("#sliceRegisterList .slice-row").last().focus();
  await page.keyboard.press("ArrowDown");
  await page.waitForFunction(() => document.querySelectorAll("#sliceRegisterList .slice-row").length === 120);

  // The name query searches display labels, not identity.
  await page.locator("#filterReset").click();
  await page.waitForFunction(() => document.querySelectorAll("#sliceRegisterList .slice-row").length >= 100);
  const beforeShortQuery = await page.evaluate(() => window.__fixtureRequests.length);
  await page.locator("#sliceQuery").fill("ÄÖ");
  await page.getByText("ENTER AT LEAST 3 CHARACTERS TO SEARCH", { exact: true }).waitFor();
  assert.equal(await page.evaluate(() => window.__fixtureRequests.length), beforeShortQuery);
  await page.locator("#sliceQuery").fill("anke work");
  await page.waitForFunction(() => document.querySelectorAll("#sliceRegisterList .slice-row").length === 20);
  assert.equal(await head(), "20 SLICES / 20 OPEN");
  assert.equal(await page.locator("#sliceRegisterList .slice-row").first().getAttribute("data-slice-id"), "2019");

  // A filter that matches nothing says so instead of reading as an empty workspace.
  await page.locator("#sliceQuery").fill("zzz");
  await page.waitForFunction(() => document.querySelectorAll("#sliceRegisterList .slice-row").length === 0);
  assert.equal(await head(), "0 SLICES / 0 OPEN");
  assert.equal(await status(), "NO SLICES MATCH THE FILTER");
  assert.equal(await page.locator("#sliceStatus").isVisible(), true);

  // RESET clears both filters and asks for the listing again.
  await page.locator("#filterReset").click();
  await page.waitForFunction(() => document.querySelectorAll("#sliceRegisterList .slice-row").length >= 100);
  await scrollToEnd();
  await page.waitForFunction(() => document.querySelectorAll("#sliceRegisterList .slice-row").length === 150);
  assert.equal(await page.locator("#sliceQuery").inputValue(), "");
  assert.equal(await page.locator("#sliceOwnerFilter").inputValue(), "");
  assert.equal(await page.locator("#sliceStatus").isVisible(), false);

  const chooseProject = async value => {
    await page.locator("#sliceProjectFilter-trigger").click();
    await page.locator(`.custom-select__option[data-value="${value}"]`).click();
  };
  // Project metadata includes note-only projects, independent of loaded pages.
  assert.equal(await page.locator('#sliceProjectFilter option[value="Notes"]').count(), 1);
  await chooseProject("NRC");
  await scrollToEnd();
  await page.waitForFunction(() => document.querySelectorAll("#sliceRegisterList .slice-row").length === 120);
  assert.equal(await head(), "120 SLICES / 40 OPEN");
  const projectPages = await page.evaluate(() => window.__fixtureRequests.filter(request => request.project === "NRC"));
  assert.equal(projectPages.length, 2);
  assert.equal(projectPages[1].cursor.sliceId, 1099n);
  await chooseOwner("anke");
  await page.waitForFunction(() => document.querySelectorAll("#sliceRegisterList .slice-row").length === 0);
  assert.equal(await status(), "NO SLICES MATCH THE FILTER");
  await chooseProject("Notes");
  await page.waitForFunction(() => document.querySelectorAll("#sliceRegisterList .slice-row").length === 20);
  assert.equal(await head(), "20 SLICES / 20 OPEN");
  // Note mutations reconcile both remote broadcasts and local acknowledgements,
  // including a note outside the currently loaded member snapshot.
  await page.evaluate(() => window.__setNoteProject("NRC"));
  await page.waitForFunction(() => document.querySelectorAll("#sliceRegisterList .slice-row").length === 0);
  assert.equal(await status(), "NO SLICES MATCH THE FILTER");
  assert.equal(await page.locator("#sliceProjectFilter").inputValue(), "Notes");
  await page.evaluate(() => window.__setNoteProject("Notes", 99));
  await page.waitForFunction(() => document.querySelectorAll("#sliceRegisterList .slice-row").length === 20);
  await page.evaluate(() => window.__setNoteProject("Fresh note project", 100));
  await page.waitForFunction(() => document.querySelectorAll("#sliceRegisterList .slice-row").length === 0);
  assert.equal(await page.locator('#sliceProjectFilter option[value="Fresh note project"]').count(), 1);
  await chooseProject("Fresh note project");
  await page.waitForFunction(() => document.querySelectorAll("#sliceRegisterList .slice-row").length === 20);
  await page.locator("#filterReset").click();
  await page.waitForFunction(() => document.querySelectorAll("#sliceRegisterList .slice-row").length >= 100);
  assert.equal(await page.locator("#sliceProjectFilter").inputValue(), "");

  // Reuse the production filter control in both themes and narrow compositions.
  for (const theme of ["white", "matte-black"]) {
    for (const width of [1600, 390]) {
      await page.setViewportSize({ width, height: 900 });
      await page.evaluate(theme => document.documentElement.dataset.theme = theme, theme);
      if (width === 390) {
        const expand = page.locator('[data-mobile-filters][aria-controls="taskFilters"]');
        if (await expand.getAttribute("aria-expanded") !== "true") await expand.click();
      }
      await chooseProject("NRC");
      assert.equal(await page.locator("#sliceProjectFilter-trigger").isVisible(), true);
      assert.match(await page.locator("#sliceProjectFilter-trigger").textContent(), /NRC/);
      assert.equal(await page.evaluate(() => document.documentElement.scrollWidth > innerWidth), false);
      if (process.env.NRC_SLICE_SCREENSHOTS) await page.screenshot({ path: `${process.env.NRC_SLICE_SCREENSHOTS}/slice-project-${theme}-${width}.png` });
      await chooseProject("Unused");
      await page.waitForFunction(() => document.querySelectorAll("#sliceRegisterList .slice-row").length === 0);
      assert.equal(await status(), "NO SLICES MATCH THE FILTER");
      if (process.env.NRC_SLICE_SCREENSHOTS) await page.screenshot({ path: `${process.env.NRC_SLICE_SCREENSHOTS}/slice-project-empty-${theme}-${width}.png` });
      await page.locator("#filterReset").click();
      await page.waitForFunction(() => document.querySelectorAll("#sliceRegisterList .slice-row").length >= 100);
    }
  }
  await page.setViewportSize({ width: 1600, height: 1000 });

  // A single digit fits the narrow Done segment of a 5:3:2:1 distribution.
  // Longer counts need more room, but neither may widen the status share.
  await page.evaluate(() => {
    const state = NRCSlices.getState();
    state.slices = [{ ...state.slices[0], name: "SEARCH AND DISCOVERY", backlog: 5, todo: 3, inProgress: 2, done: 1 }];
    state.total = 1;
    state.selected = null;
    state.hasMore = false;
    NRCSlices.render();
    document.querySelector("#sliceView .slice-register").scrollTop = 0;
  });
  await page.evaluate(() => document.fonts.ready);
  const bar = page.locator("#sliceRegisterList .slice-bar");
  const doneLabel = bar.locator(".slice-bar-seg--done .slice-bar-count");
  assert.equal(await doneLabel.isVisible(), true, "the green 1 is visible when it fits");
  for (const count of [1, 10, 100, 1000, 10000]) {
    await page.evaluate(count => {
      const slice = NRCSlices.getState().slices[0];
      Object.assign(slice, { backlog: 5 * count, todo: 3 * count, inProgress: 2 * count, done: count });
      NRCSlices.render();
    }, count);
    const required = await doneLabel.evaluate(e => {
      const canvas = document.createElement("canvas");
      const ctx = canvas.getContext("2d");
      const style = getComputedStyle(e);
      ctx.font = `${style.fontWeight} ${style.fontSize} ${style.fontFamily}`;
      return ctx.measureText(e.textContent).width + ctx.measureText("0").width / 2;
    });
    for (const extra of [-1, 1]) {
      await bar.evaluate((e, width) => { e.style.width = `${width}px`; }, (required + extra) * 11);
      assert.equal(await doneLabel.isVisible(), extra > 0, `${count} requires its own digit width`);
      const fraction = await bar.evaluate(e => e.querySelector(".slice-bar-seg--done").getBoundingClientRect().width / e.getBoundingClientRect().width);
      assert.ok(Math.abs(fraction - 1 / 11) < 0.001, "label visibility does not distort proportions");
    }
  }

  await page.evaluate(() => window.__fixtureGroups());
  await page.locator('#sliceGroupFilter option[value="321"]').waitFor({ state: "attached" });
  await page.locator("#sliceGroupRows-321 .slice-row").first().waitFor();
  assert.equal(await page.locator("#sliceGroupToggle-654").count(), 0, "empty groups have no register header");
  for (const theme of ["white", "matte-black"]) {
    for (const width of [1600, 390]) {
      await page.setViewportSize({ width, height: 900 });
      await page.evaluate(theme => document.documentElement.dataset.theme = theme, theme);
      if (width === 390) {
        const expand = page.locator('[data-mobile-filters][aria-controls="taskFilters"]');
        if (await expand.getAttribute("aria-expanded") !== "true") await expand.click();
      }
      const groupButton = await page.locator('.slice-register-head [data-slice-action="new-group"]').boundingBox();
      const sliceButton = await page.locator("#sliceCreateBtn").boundingBox();
      const actionGap = sliceButton.x - groupButton.x - groupButton.width;
      assert.ok(actionGap >= 0 && actionGap <= 10, `creation actions stay adjacent: ${actionGap}px gap`);
      assert.equal(await page.locator("#sliceGroupToggle-789").count(), 0, "closed-only groups are hidden by default");
      if (process.env.NRC_EMPTY_GROUP_SCREENSHOTS) await page.locator("#sliceView .slice-register").screenshot({ path: `${process.env.NRC_EMPTY_GROUP_SCREENSHOTS}/groups-open-${theme}-${width}.png` });
      await page.locator("#sliceClosedCell label").click();
      await page.locator("#sliceGroupRows-789 .slice-row").waitFor();
      assert.equal(await page.locator("#sliceGroupToggle-654").count(), 0, "truly empty groups stay hidden with closed slices included");
      assert.deepEqual(await rowNames(), ["Sharded Persistence", "WebSocket Send Path", "Amp runner migration", "Customer Records"]);
      if (process.env.NRC_EMPTY_GROUP_SCREENSHOTS) await page.locator("#sliceView .slice-register").screenshot({ path: `${process.env.NRC_EMPTY_GROUP_SCREENSHOTS}/groups-closed-${theme}-${width}.png` });
      await page.locator("#sliceClosedCell label").click();
      await page.waitForFunction(() => !document.querySelector("#sliceGroupToggle-789"));
    }
  }
  await page.setViewportSize({ width: 1600, height: 1000 });
  const groupToggle = page.locator("#sliceGroupToggle-321");
  await groupToggle.click();
  assert.equal(await groupToggle.getAttribute("aria-expanded"), "false");
  assert.deepEqual(await rowNames(), ["Customer Records"]);
  await page.locator("#sliceQuery").fill("WebSocket");
  await page.waitForFunction(() => document.querySelector("#sliceGroupToggle-321")?.getAttribute("aria-expanded") === "true");
  assert.deepEqual(await rowNames(), ["WebSocket Send Path"]);
  await page.locator("#sliceQuery").fill("");
  await page.waitForFunction(() => document.querySelector("#sliceGroupToggle-321")?.getAttribute("aria-expanded") === "false");
  await page.locator("#sliceGroupFilter").selectOption("321");
  await page.waitForFunction(() => document.querySelectorAll("#sliceGroupRows-321 .slice-row").length === 2);
  assert.deepEqual(await rowNames(), ["Sharded Persistence", "WebSocket Send Path"]);
  await page.locator("#sliceQuery").fill("Customer");
  await page.waitForFunction(() => NRCSlices.getState().total === 0);
  assert.deepEqual(await rowNames(), [], "a name match outside the selected group is excluded");
  await page.locator("#sliceQuery").fill("");
  await page.waitForFunction(() => NRCSlices.getState().total === 2);
  await page.locator("#sliceGroupFilter").selectOption("0");
  await page.getByRole("region", { name: "Ungrouped slices" }).getByText("Customer Records").waitFor();
  assert.deepEqual(await rowNames(), ["Customer Records"]);
  await page.getByRole("button", { name: /Customer Records/ }).click();
  await page.locator("#sliceGroup").waitFor();
  assert.equal(await page.locator("#sliceGroup").inputValue(), "0", "v1 extras do not assign the slice to a group");
  await page.locator("#sliceGroupFilter").selectOption("");
  await groupToggle.click();
  await page.waitForFunction(() => document.querySelectorAll("#sliceGroupRows-321 .slice-row").length === 2);
  await page.getByRole("button", { name: /Sharded Persistence/ }).click();
  await page.locator("#sliceGroup").waitFor();
  assert.equal(await page.locator("#sliceGroup").inputValue(), "321");
  await page.locator("#sliceGroup").selectOption("654");
  await page.locator('#sliceRecord [data-slice-action="save"]').click();
  await page.locator("#sliceGroupRows-654").getByText("Sharded Persistence").waitFor();
  const movedPreview = await page.evaluate(() => window.__fixtureSliceWrites.at(-1));
  assert.equal(JSON.parse(movedPreview).group_id, "654");
  assert.match(movedPreview, /"closed_at":9223372036854775807(?=[,}])/);
  await page.locator("#sliceGroup").selectOption("321");
  await page.locator('#sliceRecord [data-slice-action="save"]').click();
  await page.locator("#sliceGroupRows-321").getByText("Sharded Persistence").waitFor();
  const outcome = page.locator("#sliceOutcome");
  const savedOutcome = await outcome.inputValue();
  const record = page.locator("#sliceRecord");
  await record.getByText("TASKS / 0", { exact: true }).waitFor();
  const summaryScreens = process.env.NRC_SLICE_SUMMARY_SCREENSHOTS;
  const sliceId = await page.evaluate(() => NRCSlices.getState().selected.toString());
  const otherId = await page.evaluate(id => {
    const other = NRCSlices.getState().slices.find(slice => slice.sliceId !== BigInt(id)).sliceId;
    void NRCSlices.select(other);
    return other.toString();
  }, sliceId);
  await page.waitForFunction(id => NRCSlices.getState().detailSliceId === BigInt(id), otherId);
  await page.locator("#sliceQuery").fill("ÄÖ");
  await page.getByText("ENTER AT LEAST 3 CHARACTERS TO SEARCH", { exact: true }).waitFor();
  assert.equal(await page.evaluate(() => NRCSlices.getState().selected), null);
  await page.evaluate(id => {
    const link = document.createElement("a");
    link.href = `#/inspect/${currentWorkspaceId}/slice/${id}`;
    link.textContent = "Open Slice link";
    link.style.cssText = "position:fixed;bottom:8px;left:8px;z-index:1000";
    document.body.append(link);
  }, sliceId);
  const sliceLink = page.getByRole("link", { name: "Open Slice link" });
  await page.evaluate(() => {
    const read = NRCEdges.requestEdgePage;
    NRCEdges.requestEdgePage = () => {
      NRCEdges.requestEdgePage = read;
      return Promise.reject(new Error("Fixture membership read failed"));
    };
  });
  await sliceLink.click();
  await page.locator("#inspectorEntityHost #sliceRecord").waitFor();
  await record.getByText("Fixture membership read failed", { exact: true }).waitFor();
  if (summaryScreens) await record.screenshot({ path: `${summaryScreens}/slice-detail-error.png` });
  await sliceLink.click();
  await record.getByText("TASKS / 0", { exact: true }).waitFor();
  if (summaryScreens) await record.screenshot({ path: `${summaryScreens}/slice-summary-current.png` });
  await outcome.fill("Unsaved while narrowing the register");
  assert.equal(await outcome.inputValue(), "Unsaved while narrowing the register");
  const clockStart = new Date();
  await page.clock.install({ time: clockStart });
  await page.clock.pauseAt(new Date(clockStart.getTime() + 1000));
  const beforeAssignment = await page.evaluate(() => window.__fixtureRequests.length);
  await page.evaluate(() => NRCSlices.invalidate());
  await page.clock.runFor(150);
  await record.getByText("TASKS / 0", { exact: true }).waitFor();
  assert.equal(await page.evaluate(() => window.__fixtureRequests.length), beforeAssignment);
  await page.evaluate(() => window.__fixtureAssignTask());
  await page.clock.runFor(150);
  assert.equal(await page.evaluate(() => window.__fixtureRequests.length), beforeAssignment,
    "the debounced membership refresh must not send a list request for the short query");
  await record.getByText("Remotely assigned task", { exact: true }).waitFor();
  await record.getByText("MEMBER TOTALS UNAVAILABLE", { exact: true }).waitFor();
  assert.equal(await record.locator(".slice-section .panel-header span").allTextContents().then(x => x.join(",")),
    "TASKS,NOTES,FILES,TICKETS,REVIEWS");
  assert.equal(await record.getByText("NO TASK MEMBERS", { exact: true }).count(), 0);
  if (summaryScreens) await record.screenshot({ path: `${summaryScreens}/slice-summary-unavailable.png` });
  await page.evaluate(() => {
    window.__failNextSliceList = true;
    window.__sliceInspectorHeaderRow = document.querySelector("#inspectorHeader .inspector-identity-row");
  });
  if (summaryScreens) await page.screencast.start({ path: `${summaryScreens}/slice-reopen.webm`, size: { width: 1280, height: 800 } });
  await page.mouse.move(90, 940, { steps: 8 });
  await sliceLink.hover();
  await sliceLink.click();
  await record.getByText("Slice totals could not be refreshed. Reopen the link to retry.", { exact: true }).waitFor();
  if (summaryScreens) await record.screenshot({ path: `${summaryScreens}/slice-totals-error.png` });
  assert.equal(await outcome.inputValue(), "Unsaved while narrowing the register");
  await sliceLink.click();
  await record.getByText("TASKS / 1", { exact: true }).waitFor();
  if (summaryScreens) await page.screencast.stop();
  assert.equal(await page.evaluate(() => window.__fixtureRequests.length), beforeAssignment + 2,
    "each explicit reopen makes one summary request, including the failed attempt");
  assert.equal(await page.evaluate(() => window.__sliceInspectorHeaderRow ===
    document.querySelector("#inspectorHeader .inspector-identity-row")), true, "retry must not remount the Inspector");
  assert.equal(await outcome.inputValue(), "Unsaved while narrowing the register");
  if (summaryScreens) await record.screenshot({ path: `${summaryScreens}/slice-summary-refreshed.png` });
  await page.locator("#sliceQuery").fill("WebSocket");
  await page.waitForFunction(() => document.querySelectorAll("#sliceRegisterList .slice-row").length === 1);
  assert.deepEqual(await rowNames(), ["WebSocket Send Path"]);
  const beforeControl = await page.evaluate(() => window.__fixtureRequests.length);
  await page.evaluate(() => window.__fixtureAssignTask());
  await page.clock.runFor(119);
  assert.equal(await page.evaluate(() => window.__fixtureRequests.length), beforeControl,
    "the valid query does not refresh before the debounce expires");
  await page.clock.runFor(1);
  assert.equal(await page.evaluate(() => window.__fixtureRequests.length), beforeControl + 1,
    "the same membership event refreshes a valid query after the debounce");
  assert.equal(await page.evaluate(() => window.__fixtureRequests.at(-1).name), "WebSocket");
  assert.equal(await outcome.inputValue(), "Unsaved while narrowing the register");
  await page.locator("#sliceQuery").fill("");
  await page.locator("#sliceGroupRows-321").getByText("Sharded Persistence").waitFor();
  await record.getByText("TASKS / 1", { exact: true }).waitFor();
  await page.evaluate(() => {
    window.__failNextSliceList = true;
    window.__fixtureAssignTask(2);
  });
  await page.clock.runFor(120);
  assert.equal(await page.evaluate(id => {
    const { mode, slices } = NRCSlices.getState();
    return mode === "error" && slices.some(row => row.sliceId === BigInt(id) && row.todo === 1);
  }, sliceId), true, "a failed register refresh leaves the old row in place");
  await record.getByText("Second assigned task", { exact: true }).waitFor();
  await record.getByText("MEMBER TOTALS UNAVAILABLE", { exact: true }).waitFor();
  assert.equal(await record.getByText("TASKS / 1", { exact: true }).count(), 0);
  if (summaryScreens) await record.screenshot({ path: `${summaryScreens}/slice-register-stale.png` });
  const beforeRegisterRetry = await page.evaluate(() => window.__fixtureRequests.length);
  if (summaryScreens) await page.screencast.start({ path: `${summaryScreens}/slice-register-retry.webm`, size: { width: 1280, height: 800 } });
  await page.mouse.move(90, 940, { steps: 8 });
  await sliceLink.hover();
  await sliceLink.click();
  await record.getByText("TASKS / 2", { exact: true }).waitFor();
  if (summaryScreens) await page.screencast.stop();
  assert.equal(await page.evaluate(() => window.__fixtureRequests.length), beforeRegisterRetry + 1);
  assert.equal(await page.evaluate(() => window.__sliceInspectorHeaderRow ===
    document.querySelector("#inspectorHeader .inspector-identity-row")), true);
  assert.equal(await outcome.inputValue(), "Unsaved while narrowing the register");
  if (summaryScreens) await record.screenshot({ path: `${summaryScreens}/slice-register-refreshed.png` });
  await outcome.fill(savedOutcome);
  await page.locator("#sliceInspectorClose").click();
  await sliceLink.evaluate(link => link.remove());
  await page.setViewportSize({ width: 390, height: 740 });
  const mobileBack = page.locator('#sliceRecord [data-slice-action="back"]');
  if (await mobileBack.isVisible()) await mobileBack.click();
  const mobileRow = page.locator(`#sliceRegisterList [data-slice-id="${sliceId}"]`);
  await page.evaluate(() => {
    window.__failNextSliceList = true;
    window.__fixtureAssignTask(3);
  });
  await page.clock.runFor(120);
  assert.equal(await page.evaluate(() => NRCSlices.getState().mode), "error");
  await mobileRow.waitFor();
  const beforeMobileOpen = await page.evaluate(() => {
    window.__failNextSliceList = true;
    return window.__fixtureRequests.length;
  });
  if (summaryScreens) {
    await page.screenshot({ path: `${summaryScreens}/slice-mobile-register.png` });
    await page.screencast.start({ path: `${summaryScreens}/slice-mobile-open.webm`, size: { width: 390, height: 740 } });
    const { x, y, width, height } = await mobileRow.boundingBox();
    await page.mouse.move(x + width / 2, y + height + 12);
    await page.waitForTimeout(500);
    await page.mouse.move(x + width / 2, y + height / 2, { steps: 10 });
  }
  await mobileRow.click();
  await mobileBack.waitFor();
  await record.getByText("MEMBER TOTALS UNAVAILABLE", { exact: true }).waitFor();
  assert.equal(await record.getByText("TASKS / 2", { exact: true }).count(), 0);
  assert.equal(await page.evaluate(() => window.__fixtureRequests.length), beforeMobileOpen,
    "opening a listed row does not depend on a summary retry");
  if (summaryScreens) {
    await page.waitForTimeout(500);
    await record.getByText("MEMBER TOTALS UNAVAILABLE", { exact: true }).evaluate(node => node.scrollIntoView({ block: "center" }));
    await page.waitForTimeout(500);
    await page.screencast.stop();
    await page.screenshot({ path: `${summaryScreens}/slice-mobile-detail.png` });
  }
  await page.evaluate(() => { window.__failNextSliceList = false; });
  if (process.env.NRC_GROUP_SCREENSHOTS) {
    const dir = process.env.NRC_GROUP_SCREENSHOTS;
    await page.setViewportSize({ width: 1440, height: 760 });
    await page.evaluate(() => document.documentElement.dataset.theme = "white");
    await page.screenshot({ path: `${dir}/slice-groups-register.png` });
    const menu = page.locator("#sliceGroupMenu-321");
    if (page.screencast) {
      await page.screencast.start({ path: `${dir}/slice-groups-interaction.webm`, size: { width: 1440, height: 760 } });
      const decorations = await page.screencast.showActions({ duration: 500 });
      for (const control of [groupToggle, menu, groupToggle, menu]) {
        const { x, y, width, height } = await control.boundingBox();
        await page.mouse.move(x + width / 2, y + height / 2, { steps: 15 });
        await page.waitForTimeout(380);
      }
      await menu.click();
      await page.waitForTimeout(900);
      await decorations[Symbol.asyncDispose]();
      await page.screencast.stop();
    } else {
      await menu.click();
    }
    await page.locator('[data-slice-action="dissolve-group"]').waitFor();
    await page.setViewportSize({ width: 390, height: 740 });
    await page.evaluate(() => document.documentElement.dataset.theme = "matte-black");
    const back = page.locator('[data-slice-action="back"]');
    if (await back.isVisible()) await back.click();
    const expand = page.locator('[data-mobile-filters][aria-controls="taskFilters"]');
    if (await expand.getAttribute("aria-expanded") === "true") await expand.click();
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth > innerWidth), false);
    await page.screenshot({ path: `${dir}/slice-groups-mobile-menu.png` });
  }
  assert.deepEqual(errors, []);
  console.log("PASS: slice filters are asked of the server, pages fill as the register is walked, and the head and status report what is drawn");
} finally {
  await browser.close();
}
