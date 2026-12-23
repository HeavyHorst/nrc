import assert from "node:assert/strict";
import { chromium } from "playwright";
import fs from "node:fs/promises";
import { fileURLToPath } from "node:url";

const browser = await chromium.launch();
try {
  const page = await browser.newPage({ viewport: { width: 1280, height: 800 }, deviceScaleFactor: 2, serviceWorkers: "block", timezoneId: "Europe/Berlin" });
  const errors = [];
  page.on("pageerror", error => errors.push(error.message));
  await page.routeWebSocket("**/*", socket => socket.onMessage(() => {}));
  await page.route("http://nrc.test/**", async route => {
    const path = new URL(route.request().url()).pathname;
    try { await route.fulfill({ path: fileURLToPath(new URL(`.${path === "/" ? "/index.html" : path}`, import.meta.url)) }); }
    catch { await route.fulfill({ status: 404, body: "Not found" }); }
  });
  await page.goto("http://nrc.test/");
  await page.waitForFunction(() => window.NRCDialog && window.NRCFiles);
  await page.evaluate(() => {
    const launch = document.createElement("button");
    launch.id = "dialogTestLaunch"; launch.textContent = "OPEN DIALOG";
    document.body.prepend(launch);
    launch.focus();
    window.results = [];
    window.workspaceKeys = 0;
    document.addEventListener("keydown", () => workspaceKeys++);
  });
  const dialog = page.getByRole("dialog");
  await page.evaluate(() => { NRCDialog.confirm("Archive this record?").then(value => results.push(value)); });
  assert.equal(await dialog.getAttribute("aria-labelledby").then(id => page.locator(`#${id}`).textContent()), "CONFIRM ACTION");
  assert.equal(await dialog.locator("button").first().evaluate(el => document.activeElement === el), true);
  await page.evaluate(() => document.getElementById("dialogTestLaunch").focus());
  assert.equal(await dialog.evaluate(el => el.contains(document.activeElement)), true, "background is inert");
  await page.keyboard.press("Shift+Tab");
  assert.equal(await dialog.locator("button").last().evaluate(el => document.activeElement === el), true, "Tab wraps backward");
  await page.keyboard.press("Tab");
  assert.equal(await dialog.locator("button").first().evaluate(el => document.activeElement === el), true, "Tab wraps forward");
  await page.keyboard.press("Escape");
  await page.waitForFunction(() => results.length === 1);
  assert.deepEqual(await page.evaluate(() => results), [false]);
  assert.equal(await page.locator("#dialogTestLaunch").evaluate(el => document.activeElement === el), true);
  assert.equal(await page.evaluate(() => workspaceKeys), 0);

  await page.evaluate(() => { NRCDialog.prompt("Name", { initialValue: "previous" }).then(value => results.push(value)); });
  assert.equal(await dialog.locator("input").evaluate(el => el.selectionEnd - el.selectionStart), 8);
  await dialog.locator("input").fill("  revised  ");
  await page.keyboard.press("Enter");
  await page.waitForFunction(() => results.length === 2);
  assert.deepEqual(await page.evaluate(() => results), [false, "revised"]);
  await page.evaluate(() => {
    NRCDialog.prompt("Old").then(value => results.push(value));
    NRCDialog.confirm("Replacement").then(value => results.push(value));
  });
  assert.equal(await dialog.count(), 1);
  await dialog.getByRole("button", { name: "Confirm", exact: true }).click();
  await page.waitForFunction(() => results.length === 4);
  assert.deepEqual(await page.evaluate(() => results.slice(2)), [false, true]);

  // Exercise mixed controls and hidden/disabled endpoints, not only buttons.
  await page.evaluate(() => {
    window.mixed = NRCModal.create({ title: "Mixed controls" });
    const fields = document.createElement("div");
    fields.innerHTML = '<input hidden><fieldset disabled><input></fieldset><input style="visibility:hidden"><textarea id="mixedText"></textarea><select id="mixedSelect"><option>One</option></select><a id="mixedLink" href="#">Link</a><button hidden>Hidden</button>';
    mixed.panel.insertBefore(fields, mixed.actions);
    mixed.show();
  });
  assert.equal(await page.locator("#mixedText").evaluate(el => document.activeElement === el), true);
  await page.keyboard.press("Shift+Tab");
  assert.equal(await page.locator("#mixedLink").evaluate(el => document.activeElement === el), true);
  await page.keyboard.press("Tab");
  assert.equal(await page.locator("#mixedText").evaluate(el => document.activeElement === el), true);
  await page.keyboard.press("Tab");
  assert.equal(await page.locator("#mixedSelect").evaluate(el => document.activeElement === el), true);
  await page.keyboard.press("Escape");
  await page.waitForFunction(() => !document.querySelector("dialog[open]"));

  // Actual file form, nested confirmation, and asynchronous write protection.
  await page.evaluate(() => {
    window.asset = { assetId: 81n, convId: 0n, assetType: 3, owner: "tester", createdAt: 0n,
      preview: '{"type":"file","version":1,"title":"Reference"}',
      payload: '{"type":"file","version":1,"title":"Reference","category":"Specs","description":"Details","tags":[]}',
      attachments: [{ fileId: "ref", filename: "reference.pdf", mimeType: "application/pdf", size: 1024 }] };
    window.fileRoot = NRCFiles.open(asset, { readOnly: false });
  });
  assert.equal(await dialog.locator('form').isVisible(), false);
  await dialog.getByRole("button", { name: "EDIT", exact: true }).click();
  await dialog.locator('[name="title"]').fill('Discarded draft');
  await dialog.getByRole("button", { name: "CANCEL EDIT", exact: true }).click();
  assert.equal(await dialog.locator('dl').isVisible(), true);
  await dialog.getByRole("button", { name: "EDIT", exact: true }).click();
  assert.equal(await dialog.locator('[name="title"]').inputValue(), 'Reference');
  assert.equal(await dialog.locator('dl').isVisible(), false, "edit replaces facts rather than duplicating them");
  await fs.mkdir(".amp/in/artifacts", { recursive: true });
  for (const theme of ["light", "dark"]) {
    for (const width of [1280, 390]) {
      await page.setViewportSize({ width, height: 800 });
      await page.evaluate(theme => document.documentElement.dataset.theme = theme, theme);
      await dialog.getByRole("button", { name: "SAVE METADATA" }).scrollIntoViewIfNeeded();
      const bodyBounds = await dialog.locator(".file-assets-dialog-body").boundingBox();
      const saveBounds = await dialog.getByRole("button", { name: "SAVE METADATA" }).boundingBox();
      const closeBounds = await dialog.getByRole("button", { name: "Close", exact: true }).boundingBox();
      assert.ok(saveBounds.y >= bodyBounds.y + bodyBounds.height, "save stays in the footer outside the scrolling form");
      assert.ok(closeBounds.y + closeBounds.height <= bodyBounds.y, "close stays above the scrolling body");
      await dialog.locator(".file-assets-dialog").screenshot({ path: `.amp/in/artifacts/dialog-file-${theme}-${width}.png` });
    }
  }
  await page.setViewportSize({ width: 1280, height: 800 });
  await dialog.locator("textarea").focus();
  await page.evaluate(() => NRCDialog.notify("File status"));
  await page.evaluate(() => { NRCDialog.confirm("Nested confirmation").then(value => results.push(value)); });
  assert.equal(await page.locator("dialog[open]").count(), 2);
  assert.equal(await page.evaluate(() => document.querySelector(".toast").parentElement === NRCModal.activeRoot()), true, "existing toast follows the top modal");
  await page.keyboard.press("Escape");
  await page.waitForFunction(() => results.length === 5);
  assert.equal(await page.locator("dialog[open]").count(), 1);
  assert.equal(await page.evaluate(() => document.querySelector(".toast").parentElement === fileRoot), true, "toast returns to the underlying modal");
  assert.equal(await dialog.locator("textarea").evaluate(el => document.activeElement === el), true, "nested close returns focus to the file form");
  await page.evaluate(() => {
    ws = { readyState: WebSocket.OPEN };
    NRCTransactions.sendAssetMetadataPatch = (_asset, _preview, _payload, options) => { window.writeOptions = options; return 123; };
  });
  await dialog.getByRole("button", { name: "SAVE METADATA" }).click();
  await page.waitForFunction(() => !!window.writeOptions);
  await page.keyboard.press("Escape");
  await dialog.getByRole("button", { name: "Close", exact: true }).click();
  assert.equal(await page.locator("dialog[open]").count(), 1, "both cancel paths refuse closing during a write");
  await page.evaluate(() => NRCDialog.notify("Write status"));
  assert.equal(await page.evaluate(() => document.querySelector(".toast").parentElement === fileRoot), true, "new notifications are above the modal");
  await page.evaluate(() => writeOptions.onError({ message: "Write failed" }));
  await page.keyboard.press("Escape");
  await page.waitForFunction(() => !document.querySelector("dialog[open]"));
  assert.equal(await page.evaluate(() => document.querySelector(".toast").parentElement === document.body), true, "notification survives closing its dialog");
  await page.locator(".toast").click();

  await fs.mkdir(".amp/in/artifacts", { recursive: true });
  await page.clock.install({ time: new Date("2026-03-25T14:23:00+01:00") });
  await page.evaluate(() => { NRCDateTime.pick({title:"GUEST LINK EXPIRY",label:"Link valid for",futureOnly:true}).then(value => window.pickedDate=value); });
  assert.equal(await dialog.getByRole("radio", {name:"7 days",exact:true}).isChecked(),true);
  assert.equal(await dialog.locator(".nrc-datetime-custom").isVisible(),false);
  await dialog.getByRole("button", {name:"Apply",exact:true}).click();
  assert.equal(await page.evaluate(() => pickedDate),Date.parse("2026-04-01T14:23:00+02:00"),"7 local calendar days preserve wall time across DST");
  for (const [name,expected] of [["1 day","2026-03-26T14:23:00+01:00"],["30 days","2026-04-24T14:23:00+02:00"]]) {
    await page.evaluate(() => { NRCDateTime.pick().then(value => window.pickedDate=value); });
    await dialog.getByRole("radio",{name,exact:true}).check();
    await dialog.getByRole("button",{name:"Apply",exact:true}).click();
    assert.equal(await page.evaluate(() => pickedDate),Date.parse(expected));
  }
  await page.evaluate(() => { NRCDateTime.pick({initialValue:Date.parse("2026-03-28T14:23:00+01:00")}).then(value => window.pickedDate=value); });
  await dialog.getByRole("button",{name:"2026-03-29",exact:true}).click();
  await dialog.locator('input[type="time"]').fill("02:30");
  assert.equal(await dialog.getByRole("button",{name:"Apply",exact:true}).isDisabled(),true,"nonexistent spring DST time is refused");
  await dialog.locator('input[type="time"]').fill("18:45");
  await dialog.getByRole("button",{name:"Next month",exact:true}).click();
  await dialog.getByRole("button",{name:"2026-04-03",exact:true}).click();
  await dialog.getByRole("button",{name:"Apply",exact:true}).click();
  assert.equal(await page.evaluate(() => pickedDate),Date.parse("2026-04-03T18:45:00+02:00"));
  await page.evaluate(() => { NRCDateTime.pick({futureOnly:true,initialValue:Date.parse("2026-03-24T12:00:00+01:00")}).then(value => window.pickedDate=value); });
  assert.equal(await dialog.getByRole("button",{name:"Apply",exact:true}).isDisabled(),true);
  await page.keyboard.press("Escape");
  assert.equal(await page.evaluate(() => pickedDate),null);
  await page.evaluate(() => { NRCDateTime.pick({optional:true}).then(value => window.pickedDate=value); });
  await dialog.getByRole("button",{name:"No date",exact:true}).click();
  assert.equal(await page.evaluate(() => pickedDate),0,"clearing is distinct from cancelling");
  for (const theme of ["light","dark"]) {
    for (const width of [1280,390]) {
      await page.setViewportSize({width,height:800});
      await page.evaluate(theme => {
        document.documentElement.dataset.theme=theme;
        void NRCDateTime.pick({title:"GUEST LINK EXPIRY",label:"Link valid for",futureOnly:true});
      },theme);
      for (const state of ["default","custom"]) {
        if (state === "custom") await dialog.getByRole("radio",{name:"Custom date",exact:true}).check();
        const bounds=await dialog.locator(".nrc-dialog").boundingBox();
        assert.ok(bounds.x>=0 && bounds.x+bounds.width<=width,"date picker fits viewport");
        assert.equal(await dialog.locator(".nrc-dialog").evaluate(el=>el.scrollWidth<=el.clientWidth),true,"no horizontal overflow");
        await dialog.locator(".nrc-dialog").screenshot({path:`.amp/in/artifacts/datetime-${state}-${theme}-${width}.png`});
      }
      await page.keyboard.press("Escape");
    }
  }
  await page.clock.resume();
  for (const theme of ["light", "dark"]) {
    for (const width of [1280, 390]) {
      await page.setViewportSize({ width, height: 800 });
      await page.evaluate(theme => {
        document.documentElement.dataset.theme = theme;
        NRCDialog.prompt("Name for the new record", { title: "CREATE RECORD", initialValue: "Example" });
      }, theme);
      const bounds = await dialog.locator(".nrc-dialog").boundingBox();
      assert.ok(bounds.x >= 0 && bounds.x + bounds.width <= width, "dialog fits viewport");
      await dialog.locator(".nrc-dialog").screenshot({ path: `.amp/in/artifacts/dialog-${theme}-${width}.png` });
      await page.keyboard.press("Escape");
      await page.waitForFunction(() => !document.querySelector("dialog[open]"));
    }
  }
  // New-task slice choice is optional, context-aware, and uses the real shared picker.
  await page.setViewportSize({ width: 1280, height: 800 });
  await page.evaluate(() => {
    window.taskCreates = [];
    window.taskEdges = [];
    window.sliceView = false;
    window.NRCSlices.isActive = () => sliceView;
    window.NRCSlices.selectedSlice = () => ({ sliceId: 51n, name: "Release planning" });
    window.NRCAssets.roomAssets.set(0n, new Map([[72n, {
      assetId: 72n, assetType: NRCAssets.AssetType.Slice,
      preview: JSON.stringify({ name: "Customer follow-up" }),
    }]]));
    window.NRCAssets.sendListAssetsPaged = (...args) => {
      window.slicePage = args.at(-1);
      slicePage.onSuccess({ hasMore: false, totalCount: 1 }); return 1;
    };
    sendCreateTask = (...args) => { taskCreates.push(args); return 1; };
    window.NRCEdges.sendCreateEdge = (...args) => { taskEdges.push(args); return 2; };
    promptNewTask();
  });
  assert.equal(await dialog.getByRole("button", { name: "Choose slice…" }).count(), 1, "inactive retained slice is not a default");
  await dialog.getByLabel("Task title").fill("No slice");
  await page.keyboard.press("Enter");
  await page.evaluate(() => taskCreates.at(-1).at(-1).onSuccess({ task: { id: 91n } }));
  assert.equal(await dialog.count(), 0);
  assert.equal(await page.evaluate(() => taskEdges.length), 0);
  await page.evaluate(() => { sliceView = true; promptNewTask(); });
  assert.equal(await dialog.getByRole("button", { name: "#51 · Release planning", exact: true }).count(), 1);
  await dialog.getByRole("button", { name: "Clear slice" }).click();
  await dialog.getByRole("button", { name: "Choose slice…" }).click();
  for (const more of [false, true]) {
    if (more) await page.evaluate(() => slicePage.onSuccess({ hasMore: true, totalCount: 2, nextCursorUpdatedAt: 1n, nextCursorAssetId: 72n }));
    const last = more ? page.getByRole("button", { name: "MORE", exact: true }) : page.getByRole("textbox", { name: "Search link targets" });
    await dialog.getByLabel("Task title").focus();
    await page.keyboard.press("Shift+Tab");
    assert.equal(await last.evaluate(el => el === document.activeElement), true, "backward wrap includes modal portal");
    await page.keyboard.press("Tab");
    assert.equal(await dialog.getByLabel("Task title").evaluate(el => el === document.activeElement), true, "forward wrap includes modal portal");
  }
  await page.getByRole("textbox", { name: "Search link targets" }).click();
  await page.getByRole("textbox", { name: "Search link targets" }).fill("follow-up");
  await page.locator(".note-link-picker-item").filter({ hasText: "Customer follow-up" }).click();
  assert.equal(await dialog.getByRole("button", { name: "#72 · Customer follow-up", exact: true }).count(), 1);
  await dialog.getByLabel("Task title").fill("Check selected membership");
  for (const theme of ["light", "dark"]) {
    for (const width of [1280, 390]) {
      await page.setViewportSize({ width, height: 800 });
      await page.evaluate(theme => document.documentElement.dataset.theme = theme, theme);
      const bounds = await dialog.locator(".nrc-dialog").boundingBox();
      assert.ok(bounds.x >= 0 && bounds.x + bounds.width <= width);
      await dialog.locator(".nrc-dialog").screenshot({ path: `.amp/in/artifacts/new-task-${theme}-${width}.png` });
      if (width === 390) {
        assert.equal(await dialog.getByLabel("Task title").evaluate(el => getComputedStyle(el).fontSize), "16px");
        await dialog.getByRole("button", { name: "#72 · Customer follow-up", exact: true }).click();
        const search = page.getByRole("textbox", { name: "Search link targets" });
        await search.click();
        assert.equal(await search.evaluate(el => getComputedStyle(el).fontSize), "16px");
        await page.screenshot({ path: `.amp/in/artifacts/new-task-picker-${theme}-${width}.png` });
        await page.keyboard.press("Escape");
        assert.equal(await dialog.count(), 1, "Escape closes only the picker");
      }
    }
  }
  await dialog.getByRole("button", { name: "Create Task", exact: true }).click();
  await page.keyboard.press("Escape");
  assert.equal(await dialog.count(), 1, "pending create cannot be dismissed");
  await page.evaluate(() => taskCreates.at(-1).at(-1).onSuccess({ task: { id: 93n } }));
  assert.deepEqual(await page.evaluate(() => taskEdges.at(-1).slice(0, 6).map(String)), ["0", "2", "93", "1", "72", "7"]);
  await page.evaluate(() => taskEdges.at(-1).at(-1).onError({ message: "Slice unavailable" }));
  assert.match(await dialog.getByRole("status").textContent(), /Task #93 was created/);
  assert.equal(await dialog.getByRole("button", { name: "Create Task", exact: true }).isDisabled(), true);
  await dialog.getByRole("button", { name: "Close", exact: true }).click();
  await page.evaluate(() => promptNewTask());
  await dialog.getByLabel("Task title").fill("Default slice");
  await dialog.getByRole("button", { name: "Create Task", exact: true }).click();
  await page.evaluate(() => taskCreates.at(-1).at(-1).onSuccess({ task: { id: 94n } }));
  assert.equal(await page.evaluate(() => String(taskEdges.at(-1)[4])), "51");
  await page.evaluate(() => taskEdges.at(-1).at(-1).onSuccess());
  assert.equal(await dialog.count(), 0);
  await page.evaluate(() => { serverReady = true; promptNewTask(); });
  await dialog.getByLabel("Task title").fill("Retain rejected draft");
  await dialog.getByRole("button", { name: "Create Task", exact: true }).click();
  await page.evaluate(() => taskCreates.at(-1).at(-1).onError({ message: "Permission denied" }));
  assert.equal(await dialog.getByLabel("Task title").inputValue(), "Retain rejected draft");
  assert.equal(await dialog.getByRole("button", { name: "Create Task", exact: true }).isEnabled(), true);
  const lastOperation = () => page.evaluate(() => Array.from(taskCreates.at(-1).at(-1).operationId));
  const rejectedOperation = await lastOperation();
  await dialog.getByRole("button", { name: "Create Task", exact: true }).click();
  assert.deepEqual(await lastOperation(), rejectedOperation);
  await page.evaluate(() => taskCreates.at(-1).at(-1).onError({ message: "Permission denied" }));
  await dialog.getByLabel("Task title").fill("Changed draft");
  await dialog.getByRole("button", { name: "Create Task", exact: true }).click();
  assert.notDeepEqual(await lastOperation(), rejectedOperation);
  const disconnectedOperation = await lastOperation();
  const beforeDisconnect = await page.evaluate(() => taskCreates.length);
  await page.evaluate(() => { serverReady = false; taskCreates.at(-1).at(-1).onError({ message: "Connection closed" }); });
  assert.match(await dialog.getByRole("status").textContent(), /Creation may have succeeded/);
  const retry = dialog.getByRole("button", { name: "Retry Create", exact: true });
  assert.equal(await dialog.getByLabel("Task title").isDisabled(), true);
  await retry.click();
  await page.evaluate(() => { serverReady = true; });
  assert.equal(await page.evaluate(() => taskCreates.length), beforeDisconnect, "no offline send or automatic retry");
  await retry.click();
  assert.deepEqual(await lastOperation(), disconnectedOperation);
  assert.equal(await page.evaluate(() => taskCreates.at(-1).at(-1).createSubmission.uncertain), true);
  await page.evaluate(() => taskCreates.at(-1).at(-1).onSuccess({ task: { id: 97n } }));
  await page.evaluate(() => taskEdges.at(-1).at(-1).onSuccess());
  assert.equal(await dialog.count(), 0);
  await page.clock.install();
  for (const phase of ["create", "membership"]) {
    await page.evaluate(() => { serverReady = true; promptNewTask(); });
    await dialog.getByLabel("Task title").fill("Unacknowledged request");
    await dialog.getByRole("button", { name: "Create Task", exact: true }).click();
    if (phase === "membership") await page.evaluate(() => taskCreates.at(-1).at(-1).onSuccess({ task: { id: 95n } }));
    const counts = await page.evaluate(() => [taskCreates.length, taskEdges.length]);
    await page.clock.fastForward(30001);
    assert.match(await dialog.getByRole("status").textContent(), /outcome is unknown/);
    assert.deepEqual(await page.evaluate(() => [taskCreates.length, taskEdges.length]), counts);
    if (phase === "create") {
      assert.equal(await dialog.getByLabel("Task title").isDisabled(), true);
      assert.equal(await dialog.getByRole("button", { name: "Clear slice" }).isDisabled(), true);
      for (const theme of ["light", "dark"]) {
        for (const width of [1280, 390]) {
          await page.setViewportSize({ width, height: 800 });
          await page.evaluate(theme => document.documentElement.dataset.theme = theme, theme);
          const panel = dialog.locator(".nrc-dialog");
          assert.equal(await panel.evaluate(el => el.scrollWidth <= el.clientWidth), true);
          await panel.screenshot({ path: `.amp/in/artifacts/new-task-retry-${theme}-${width}.png` });
        }
      }
      const timedOutOperation = await lastOperation();
      await retry.click();
      assert.deepEqual(await lastOperation(), timedOutOperation);
      assert.equal(await retry.isDisabled(), true);
      await page.evaluate(() => taskCreates.at(-2).at(-1).onSuccess({ task: { id: 96n } }));
      assert.deepEqual(await page.evaluate(() => [taskCreates.length, taskEdges.length]), [counts[0]+1, counts[1]], "late original cannot assign the slice");
      await page.evaluate(() => taskCreates.at(-1).at(-1).onSuccess({ task: { id: 96n } }));
      assert.equal(await page.evaluate(() => taskEdges.length), counts[1]+1);
      await page.clock.fastForward(30001);
      assert.match(await dialog.getByRole("status").textContent(), /Task #96 was created/);
    } else assert.match(await dialog.getByRole("status").textContent(), /Task #95 was created/);
    assert.equal(await retry.count(), 0);
    assert.equal(await dialog.getByRole("button", { name: "Create Task", exact: true }).isDisabled(), true);
    await dialog.getByRole("button", { name: "Close", exact: true }).click();
    await page.evaluate(() => taskEdges.at(-1).at(-1).onSuccess());
    assert.equal(await dialog.count(), 0);
  }
  console.log("PASS: optional task slice, active-view default, clear/search/change, acknowledged membership, partial failure prevents duplicate creation");
  await page.evaluate(() => {
    serverReady = true;
    window.projectWrites = [];
    NRCAssets.requestAllAssets = async (room,type) => {
      if (room !== 0n || type !== NRCAssets.AssetType.CustomerCompany) throw Error('Expected company lookup');
      return {assets:[
        {assetId:19n,preview:JSON.stringify({version:1,title:'Nordwerk Berlin'})},
        {assetId:2305843009213693953n,preview:JSON.stringify({version:1,title:'Nordwerk Süd'})},
        {assetId:42n,preview:JSON.stringify({version:1,title:'Nordwerk Alt',archived:true})},
      ]};
    };
    window.replyProject = (id, fields) => {
      const bytes = new TextEncoder().encode(JSON.stringify(fields));
      const view = new DataView(new ArrayBuffer(6 + bytes.length));
      view.setUint16(0,Opcode.S_CustomerProject); view.setUint32(2,id); new Uint8Array(view.buffer,6).set(bytes);
      NRCCustomerProjects.handlePage(view);
    };
    sendPacket = buffer => {
      const view = new DataView(buffer);
      if (view.getUint16(0) !== Opcode.C_CustomerProject) return;
      const fields = JSON.parse(new TextDecoder().decode(new Uint8Array(buffer,2,buffer.byteLength-6)));
      const id = view.getUint32(buffer.byteLength-4);
      if (fields.op === 'create') projectWrites.push({id,fields});
      else queueMicrotask(() => replyProject(id,{status:'ok',projects:[]}));
    };
    document.getElementById('projectsBtn').click();
  });
  const createProject = page.getByRole('button',{name:'+ PROJECT',exact:true});
  const chooseCompany = async () => {
    await dialog.locator('.custom-select__trigger').click();
    const search = dialog.getByRole('textbox',{name:'SEARCH COMPANIES…',exact:true});
    await search.fill('Nordwerk');
    assert.equal(await dialog.locator('.custom-select__dropdown').getByRole('option',{name:/Nordwerk/}).count(),2,'archived companies are not offered');
    await search.fill('Süd');
    assert.equal(await dialog.locator('.custom-select__dropdown').getByRole('option').count(),1,'search filters by company name');
    await page.keyboard.press('ArrowDown'); await page.keyboard.press('Enter');
  };
  await createProject.click();
  assert.equal(await page.locator('#projectRows form').count(),0);
  assert.equal(await dialog.getByRole('button',{name:'SAVE',exact:true}).isDisabled(),true,'a company selection is required');
  await page.keyboard.press('Escape');
  assert.equal(await dialog.count(),0);
  assert.equal(await createProject.evaluate(el => el === document.activeElement),true);
  await createProject.click();
  await chooseCompany();
  await dialog.getByRole('button',{name:'SAVE',exact:true}).click();
  assert.equal(await page.evaluate(() => projectWrites.length),0,'title is required');
  await dialog.getByLabel('TITLE',{exact:true}).fill('Pilot Süd');
  await dialog.getByRole('button',{name:'SAVE',exact:true}).click();
  assert.deepEqual(await page.evaluate(() => projectWrites[0].fields),{company_id:'2305843009213693953',title:'Pilot Süd',op:'create'});
  await page.keyboard.press('Escape');
  assert.equal(await dialog.count(),1,'pending writes cannot be dismissed');
  await page.evaluate(() => replyProject(projectWrites[0].id,{status:'refused'}));
  assert.match(await dialog.getByRole('status').textContent(),/REQUEST REFUSED/);
  assert.equal(await dialog.getByLabel('TITLE',{exact:true}).inputValue(),'Pilot Süd');
  await dialog.getByRole('button',{name:'SAVE',exact:true}).click();
  await page.evaluate(() => replyProject(projectWrites[1].id,{status:'ok'}));
  assert.equal(await dialog.count(),0,'acknowledged creation closes the dialog');
  await createProject.click();
  await dialog.getByRole('button',{name:'CANCEL',exact:true}).click();
  assert.equal(await page.evaluate(() => projectWrites.length),2,'cancel never writes');
  await createProject.click();
  await chooseCompany();
  await dialog.getByLabel('TITLE',{exact:true}).fill('Unconfirmed project');
  await dialog.getByRole('button',{name:'SAVE',exact:true}).click();
  await page.clock.fastForward(15001);
  assert.match(await dialog.getByRole('status').textContent(),/UNCONFIRMED/);
  assert.equal(await dialog.getByRole('button',{name:'SAVE',exact:true}).isDisabled(),true);
  await page.keyboard.press('Escape');
  assert.equal(await dialog.count(),0);
  console.log('PASS: project creation uses the shared modal, validates fields, preserves rejected drafts and guards pending/unknown writes');
  assert.deepEqual(errors, []);
  console.log("PASS: native modal isolation, focus/Tab/restore, confirm/prompt results, replacement, nested file dialog, busy write guard; both themes and widths");
} finally { await browser.close(); }
