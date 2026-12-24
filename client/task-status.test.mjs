// The status a register draws is the control that changes it: the flat task
// table and a slice's member table both open the shared picker and write the
// move the board writes for a drag. node --test client/task-status.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";
import NRCTaskWire from "./protocol-js/task-requests.js";

const read = (name) => fs.readFileSync(path.resolve(`client/${name}`), "utf8");

class FakeElement {
  constructor(tagName = "div") {
    this.tagName = tagName.toUpperCase();
    this.children = [];
    this.dataset = {};
    this.style = {};
    this.attributes = new Map();
    this.listeners = new Map();
    this.className = "";
    this.value = "";
    this.classList = {
      add: (...names) => { this.className += ` ${names.join(" ")}`; },
      remove() {}, toggle() {}, contains: () => false,
    };
  }
  appendChild(child) { this.children.push(child); child.parentNode = this; return child; }
  append(...children) { children.forEach((child) => this.appendChild(child)); }
  addEventListener(type, callback) { this.listeners.set(type, callback); }
  dispatch(type, target = this) {
    return this.listeners.get(type)?.({ target, preventDefault() {}, stopPropagation() {} });
  }
  querySelector(selector) { return selector === ".col-marker" ? this.children[0] : null; }
  querySelectorAll() { return []; }
  closest(selector) {
    if (selector?.startsWith(".") && this.className.split(/\s+/).includes(selector.slice(1))) return this;
    return this.parentNode?.closest?.(selector) ?? null;
  }
  select() {}
  set innerHTML(value) { this._innerHTML = value; this.children = []; }
  get innerHTML() { return this._innerHTML || ""; }
  setAttribute(name, value) { this.attributes.set(name, String(value)); }
  getAttribute(name) { return this.attributes.get(name) ?? null; }
  removeAttribute(name) { this.attributes.delete(name); }
  contains(node) {
    if (node === this) return true;
    return this.children.some((child) => child.contains?.(node) === true);
  }
  focus() { FakeElement.focused = this; }
  scrollIntoView() {}
}

function makeDocument(elements) {
  const listeners = new Map();
  const key = (type, capture) => `${type}:${capture === true}`;
  const bucket = (type, capture) => {
    if (!listeners.has(key(type, capture))) listeners.set(key(type, capture), new Set());
    return listeners.get(key(type, capture));
  };
  return {
    body: new FakeElement("body"),
    activeElement: null,
    createElement: (tag) => new FakeElement(tag),
    getElementById: (id) => elements.get(id) || null,
    querySelectorAll: (selector) => selector.includes("tbody tr[data-task-id]")
      ? elements.get("taskListBody").children.filter((row) => row.dataset.taskId) : [],
    querySelector: () => null,
    addEventListener: (type, callback, capture) => bucket(type, capture).add(callback),
    removeEventListener: (type, callback, capture) => bucket(type, capture).delete(callback),
    listenerCount: (type, capture) => bucket(type, capture).size,
    dispatch: (type, event, capture) => {
      for (const callback of [...bucket(type, capture)]) callback(event);
    },
  };
}

function makeHarness({ realPicker = false } = {}) {
  const elements = new Map([
    ["taskListBody", new FakeElement("tbody")],
    ["taskResultsCount", new FakeElement()],
    ["taskListView", Object.assign(new FakeElement(), { style: { display: "block" } })],
  ]);
  const document = makeDocument(elements);
  const sent = [];
  const pickers = [];
  const window = {
    NRCTaskWire,
    NRCAssets: { getCommentCount: () => 0 },
    NRCLinksUI: { loadLinks: async () => {} },
    NRCColumnResize: { init() {} },
    NRCViewManager: { getActiveView: () => "kanban" },
    NRCListNavigation: { resolveAdjacent() { return {}; }, sameCompoundIdentity() {} },
  };
  if (!realPicker) {
    // The stub records what the register asked the picker to open and lets a case
    // select an option; the real-picker case loads the shared module instead.
    window.CustomPicker = {
      create: (config) => {
        const picker = { config, dropdown: new FakeElement("div"), isOpen: false, destroyed: false };
        pickers.push(picker);
        return picker;
      },
      open: (picker) => { picker.isOpen = true; },
      close: (picker) => { picker.isOpen = false; picker.config.onClose?.(picker); },
      destroy: (picker) => { picker.destroyed = true; picker.isOpen = false; },
    };
  }
  const sandbox = {
    window, document, console, BigInt, Map, Set, Date, JSON, Promise, AbortController, crypto,
    ArrayBuffer, DataView, Uint8Array, TextDecoder, TextEncoder,
    setTimeout, clearTimeout, setInterval, clearInterval,
    requestAnimationFrame: (callback) => callback(),
    localStorage: { getItem: () => null, setItem() {} },
    navigator: { clipboard: { writeText() {} } },
    matchMedia: () => ({ matches: false }),
    confirm: () => true,
    fetch: () => Promise.resolve({ ok: true, json: async () => ({ results: [] }) }),
  };
  vm.createContext(sandbox);
  vm.runInContext(`
    var currentRoomId = 7n, currentWorkspaceId = "workspace-1", myNickname = "tester";
    var ws = { readyState: 1, send: (buffer) => __sent.push(buffer) };
    function sendPacket(buffer) { ws.send(buffer); localPacketsOut++; }
    var serverReady = true, localPacketsOut = 0, clientRequestIdCounter = 0;
    var Opcode = { C_GetTask: 26, C_MoveTask: 23, C_DeleteTask: 22, C_UpdateTask: 21 }, WebSocket = { OPEN: 1 };
    function getRpcCorrelationId() { return ++clientRequestIdCounter; }
    function getSearchUrl() { return "/search"; }
    function isTaskOverdue() { return false; }
    function formatDueDateShort() { return "—"; }
    function formatRelativeAge() { return "—"; }
    function escapeHtml(value) { return String(value); }
    function logSystem() {}
    function logMessage(kind, message) { __errors.push([kind, message]); }
    var __sent = sent, __errors = [];
    // assets.js owns the register's correlation ids in the page; without it the
    // register reads its own send as unsent. Ids skip 0 there, as they do here.
    window.NRCAssets.generateCorrelationId = () => ++clientRequestIdCounter;
  `, Object.assign(sandbox, { sent }));
  vm.runInContext(`${read("task-state.js")}\nwindow.__TaskViewState = TaskViewState;`, sandbox);
  vm.runInContext(read("query-controller.js"), sandbox);
  vm.runInContext(read("task-search.js"), sandbox);
  if (realPicker) vm.runInContext(read("custom-picker.js"), sandbox);
  vm.runInContext(read("loading-indicator.js"), sandbox);
  vm.runInContext(read("protocol-js/protocol.js"), sandbox);
  vm.runInContext(read("protocol-js/frames.js"), sandbox);
  vm.runInContext(read("db-retry.js"), sandbox);
  vm.runInContext(`${read("tasks.js")}\nwindow.__renderTaskList = renderTaskList; window.__closeStatusMenuFor = closeStatusMenuFor;`, sandbox);
  return { sandbox, window, elements, document, sent, pickers };
}

function task(id, status, orderIndex = 0) {
  return {
    id, convId: 0n, title: `Task ${id}`, description: "", status, orderIndex,
    assignee: "", priority: 128, color: 0, externalRef: "", dueAt: 0n,
    blockedBy: 0n, attachments: [], project: "", createdAt: 0n, updatedAt: 17n,
  };
}

// One C_MoveTask frame: opcode(2) + conv_id(8) + task_id(8) + status(1) +
// flags(1) + order_index(2) + correlation_id(4), mirroring protocol/tasks.odin.
function readMove(buffer) {
  assert.equal(new DataView(buffer).getUint16(0), 81);
  assert.equal(new DataView(buffer).getUint16(18), 0xffff);
  assert.equal(new DataView(buffer).getBigInt64(20), 17n);
  const view = new DataView(buffer, 28);
  return {
    opcode: view.getUint16(0, false),
    convId: view.getBigUint64(2, false),
    taskId: view.getBigUint64(10, false),
    status: view.getUint8(18),
    flags: view.getUint8(19),
    orderIndex: view.getUint16(20, false),
  };
}

test("public keyed CreateTask retry after disconnect never publishes the historical body", () => {
  for (const deleted of [false, true]) {
    const { window, sent, document } = makeHarness();
    const api = window.NRCTasks, events = [], replies = [];
    document.dispatchEvent = event => events.push(event);
    const operationId = new Uint8Array(16).fill(4);
    const create = () => api.sendCreateTask(0n, "Original", "", 128, 0, "", 0n, [], 0, 0, "",
      { operationId, onSuccess: result => replies.push(result.task.id) });
    create();
    api.clearPendingTaskRpcs();
    const correlationId = create();
    window.NRCFrames.decodeServerFrame = frame => frame;
    api.handleTaskCreated({ task: { ...task(7n, 0), title: "Original" }, correlationId });
    assert.deepEqual(replies, [7n]);
    assert.equal(api.roomTasks.size, 0);
    const read = new DataView(sent[2]);
    assert.equal(read.getUint16(0), 26);
    const current = { ...task(7n, 1), title: "Edited" };
    api.handleTaskFull({ convId: 0n, correlationId: read.getUint32(18), success: true,
      hasTask: !deleted, task: deleted ? null : current });
    assert.equal(api.roomTasks.get(0n)?.get(7n), deleted ? undefined : current);
    assert.deepEqual(events, []);
  }
});

test("a delete wins over a pending update, move or reconciliation read", () => {
  for (const path of ["update", "move", "refresh"]) {
    const { window, sent, document, sandbox } = makeHarness();
    const api = window.NRCTasks, outcomes = [], changes = [];
    sandbox.CustomEvent = CustomEvent;
    document.dispatchEvent = e => changes.push(e.detail.reason);
    api.roomTasks.set(0n, new Map([[7n, task(7n, 1)]]));
    const options = { onSuccess: () => outcomes.push("success"), onError: e => outcomes.push(e.message) };
    const correlationId = path === "update"
      ? api.sendUpdateTask(0n, 7n, "mine", "", 255, "", 255, 255, "", 0n, 0n, [], "", options)
      : api.sendMoveTask(0n, 7n, 2, options);
    window.NRCFrames.decodeServerFrame = frame => frame;
    const ack = () => path === "update" ? api.handleTaskUpdated({ task: task(7n, 1), correlationId })
      : api.handleTaskMoved({ taskId: 7n, convId: 0n, status: 2, correlationId });
    if (path === "refresh") {
      api.handleTaskUpdated({ task: task(7n, 1), correlationId: 0 });
      ack();
      assert.equal(api.roomTasks.get(0n).get(7n).status, 1);
      assert.equal(outcomes.length, 0);
    }
    api.handleTaskDeleted({ taskId: 7n, convId: 0n, correlationId: 0 });
    if (path === "refresh") {
      api.handleTaskFull({ convId: 0n, task: task(7n, 2), success: true, hasTask: true,
        correlationId: new DataView(sent[1]).getUint32(18) });
    }
    ack(); ack();
    assert.deepEqual(outcomes, ["Task not found"]);
    assert.equal(api.roomTasks.get(0n).has(7n), false);
    assert.equal(changes.at(-1), "deleted");
    assert.equal(sent.length, path === "refresh" ? 2 : 1);
  }
});

test("overlapping move confirmations wait for a current body and refresh the selected task", () => {
  for (const firstReadWins of [true, false]) {
    const { window, sent, document, sandbox } = makeHarness();
    const api = window.NRCTasks, outcomes = [], changes = [], people = {};
    sandbox.CustomEvent = CustomEvent;
    window.NRCDetailUI = { inlineField: spec => spec.value };
    document.dispatchEvent = e => changes.push(e.detail.task.status);
    document.querySelector = selector => selector.includes('"people"') ? people : null;
    const options = { onSuccess: f => outcomes.push([f.correlationId, f.status]) };
    const ids = [1, 2].map(status => api.sendMoveTask(0n, 7n, status, options));
    window.NRCFrames.decodeServerFrame = frame => frame;
    api.handleTaskUpdated({ task: task(7n, 0), correlationId: 0 });
    vm.runInContext('selectedTaskId = 7n; selectedTaskConvId = 0n;', sandbox);
    ids.forEach((correlationId, i) => api.handleTaskMoved({ taskId: 7n, convId: 0n, status: i+1, correlationId }));
    const winner = { ...task(7n, 2), title: "Winning title" };
    const read = i => api.handleTaskFull({ convId: 0n, task: winner, success: true, hasTask: true,
      correlationId: new DataView(sent[i]).getUint32(18) });
    if (firstReadWins) {
      read(2);
      assert.equal(outcomes.length, 0);
    }
    read(3);
    read(firstReadWins ? 4 : 2);
    assert.deepEqual(outcomes.sort(), ids.map(id => [id, 2]));
    assert.deepEqual(changes, [0, 2, 2]);
    assert.equal(vm.runInContext('currentDetailTask', sandbox), winner);
    assert.match(people.innerHTML, /Winning title/);
  }
});

test("a peer move during update reconciliation cannot confirm the old cached title", () => {
  const { window, sent, document, sandbox } = makeHarness();
  const api = window.NRCTasks, outcomes = [];
  sandbox.CustomEvent = CustomEvent;
  document.dispatchEvent = () => {};
  const page = api.sendListTasksPaged(0n, 7);
  const correlationId = api.sendUpdateTask(0n, 7n, "Mine", "", 255, "", 255, 255, "", 0n, 0n, [], "", {
    onSuccess: f => outcomes.push([f.task.title, f.task.status]),
  });
  window.NRCFrames.decodeServerFrame = frame => frame;
  api.handleTaskListPage({ convId: 0n, success: true, tasks: [task(7n, 0)], correlationId: page });
  vm.runInContext('selectedTaskId = 7n; selectedTaskConvId = 0n; currentDetailTask = roomTasks.get(0n).get(7n);', sandbox);
  const move = status => api.handleTaskMoved({ taskId: 7n, convId: 0n, status, correlationId: 0 });
  const mine = status => ({ ...task(7n, status), title: "Mine" });
  move(1);
  api.handleTaskUpdated({ task: mine(0), correlationId });
  const reconciliation = sent.at(-1);
  const read = (packet, status) => api.handleTaskFull({ convId: 0n, task: mine(status), success: true, hasTask: true,
    correlationId: new DataView(packet).getUint32(18) });
  move(2);
  read(reconciliation, 1);
  assert.deepEqual(outcomes, []);
  read(sent.at(-1), 2);
  assert.deepEqual(outcomes, [["Mine", 2]]);
  assert.equal(vm.runInContext('currentDetailTask.title', sandbox), "Mine");
});

test("replayed move reads today's status and does not recreate the original move", () => {
  const { window, sent, document, sandbox } = makeHarness();
  const api = window.NRCTasks, outcomes = [];
  api.roomTasks.set(0n, new Map([[7n, task(7n, 1)]]));
  const operationId = new Uint8Array(16).fill(7);
  const correlationId = api.sendMoveTask(0n, 7n, 2, { operationId, onSuccess: result => outcomes.push(result) });
  assert.deepEqual(new Uint8Array(sent[0], 2, 16), operationId);
  const replay = { originOpcode: 23, entityId: 7n, correlationId };
  api.handleTaskReplay({ ...replay, entityId: 8n });
  api.handleTaskReplay({ ...replay, originOpcode: 22 });
  assert.equal(sent.length, 1);
  api.handleTaskReplay(replay);
  api.handleTaskReplay(replay);
  assert.equal(sent.length, 2);
  assert.equal(api.roomTasks.get(0n).get(7n).status, 1);
  const read = new DataView(sent[1]);
  assert.equal(read.getUint16(0), 26);
  assert.equal(read.getBigUint64(10), 7n);
  window.NRCFrames.decodeServerFrame = () => ({ convId: 0n, success: true, hasTask: true,
    task: task(7n, 3), correlationId: read.getUint32(18) });
  api.handleTaskFull(read);
  assert.equal(outcomes.length, 1);
  assert.equal(outcomes[0].correlationId, correlationId);
  assert.equal(outcomes[0].status, 3);
  assert.equal(api.roomTasks.get(0n).get(7n).status, 3);
  const events = [];
  sandbox.CustomEvent = CustomEvent;
  document.dispatchEvent = event => events.push([event.type, event.detail.reason, event.detail.task.id]);
  const deletion = api.sendDeleteTask(0n, 7n, { onSuccess: result => outcomes.push(result) });
  assert.equal(new DataView(sent[2]).getUint16(18), 22);
  api.handleTaskReplay({ originOpcode: 22, entityId: 7n, correlationId: deletion });
  api.handleTaskReplay({ originOpcode: 22, entityId: 7n, correlationId: deletion });
  assert.deepEqual(events, [["nrc:task-changed", "deleted", 7n]]);
  assert.equal(outcomes[1].taskId, 7n);
  assert.equal(api.roomTasks.get(0n).has(7n), false);
});

function renderRows({ window, elements, sandbox }, tasks) {
  window.NRCTasks.roomTasks.set(0n, new Map(tasks.map((entry) => [entry.id, entry])));
  vm.runInContext("kanbanVisible = true;", sandbox);
  window.__renderTaskList();
  return elements.get("taskListBody").children.filter((row) => row.dataset.taskId);
}

function statusToken(row) {
  return row.children.find((cell) => cell.className.includes("col-status")).children[0];
}

test("a task row's status token is the control that changes it", () => {
  const harness = makeHarness();
  const rows = renderRows(harness, [task(7n, 1), task(9n, 2)]);
  assert.equal(rows.length, 2);

  const token = statusToken(rows[0]);
  assert.equal(token.tagName, "BUTTON", "the token is a control");
  assert.equal(token.getAttribute("aria-haspopup"), "listbox");
  assert.equal(token.getAttribute("aria-expanded"), "false");
  assert.equal(token.getAttribute("aria-label"), "Status TODO — change status");
  assert.equal(token.className, "status-badge task-row-status status-todo");
  assert.equal(token.textContent, "TODO");

  // The press belongs to the token: the row must not open the task under it.
  let stopped = false;
  token.listeners.get("click")({
    target: token, preventDefault() {}, stopPropagation() { stopped = true; },
  });
  assert.equal(stopped, true, "the token keeps the row from opening the task");

  assert.equal(harness.pickers.length, 1, "the press opens one menu");
  const { config } = harness.pickers[0];
  assert.deepEqual(Array.from(config.options, (option) => option.label),
    ["BACKLOG", "TODO", "IN PROGRESS", "DONE"], "the menu offers the four statuses");
  assert.equal(config.selectedValue, 1, "the menu opens on the status the row holds");
  assert.equal(token.getAttribute("aria-expanded"), "true");
});

test("choosing a status sends the move the board sends for a drag", () => {
  const harness = makeHarness();
  const rows = renderRows(harness, [task(7n, 1), task(9n, 3, 4), task(11n, 3, 7)]);
  const token = statusToken(rows[0]);
  token.listeners.get("click")({ target: token, preventDefault() {}, stopPropagation() {} });

  harness.pickers[0].config.onSelect({ value: 3, label: "DONE" });
  assert.equal(harness.pickers[0].destroyed, true, "the menu closes with its selection");
  assert.equal(harness.sent.length, 1, "one move is written");
  assert.deepEqual(readMove(harness.sent[0]), {
    opcode: 23, convId: 0n, taskId: 7n, status: 3,
    // The register holds one page of the column, so it asks for the end of it and
    // the server folds the position: the move carries the flag, not a position.
    flags: 0x01, orderIndex: 0,
  });

  // Selecting the status the task already holds writes nothing.
  const rowsAgain = renderRows(harness, [task(7n, 1)]);
  const sameToken = statusToken(rowsAgain[0]);
  sameToken.listeners.get("click")({ target: sameToken, preventDefault() {}, stopPropagation() {} });
  harness.pickers[1].config.onSelect({ value: 1, label: "TODO" });
  assert.equal(harness.sent.length, 1, "an unchanged status is not written");
});

test("a same-status reorder refreshes the missing revision without changing an open control's base", () => {
  const { window, document, sandbox, sent } = makeHarness();
  sandbox.CustomEvent = CustomEvent;
  document.dispatchEvent = () => {};
  const api = window.NRCTasks, opening = task(7n, 1);
  api.roomTasks.set(0n, new Map([[7n, opening]]));
  vm.runInContext("getTaskPageState(0n, ALL_TASK_MASK).loaded = true", sandbox);
  window.NRCFrames.decodeServerFrame = frame => frame;
  api.handleTaskMoved({ taskId: 7n, convId: 0n, status: 1, orderIndex: 9, correlationId: 0 });
  assert.equal(opening.orderIndex, 0);
  const read = new DataView(sent[0]);
  assert.equal(read.getUint16(0), 26);
  api.handleTaskFull({ convId: 0n, success: true, hasTask: true, correlationId: read.getUint32(18),
    task: { ...opening, orderIndex: 9, updatedAt: 18n } });
  vm.runInContext("markTaskDoneFromPalette('7')", sandbox);
  assert.equal(new DataView(sent[1]).getBigInt64(20), 18n);
});

test("an outside click and Escape close the menu without a move", () => {
  const harness = makeHarness();
  const rows = renderRows(harness, [task(7n, 1)]);
  const token = statusToken(rows[0]);
  token.listeners.get("click")({ target: token, preventDefault() {}, stopPropagation() {} });
  assert.equal(harness.document.listenerCount("click", true), 1, "an open menu watches for dismissal");
  assert.equal(harness.document.listenerCount("keydown", true), 1);

  harness.document.dispatch("click", { target: new FakeElement("td") }, true);
  assert.equal(harness.pickers[0].destroyed, true, "an outside click closes the menu");
  assert.equal(harness.document.listenerCount("click", true), 0, "a closed menu releases its dismissal");
  assert.equal(token.getAttribute("aria-expanded"), "false");

  // Escape closes the menu and gives the token its focus back.
  token.listeners.get("click")({ target: token, preventDefault() {}, stopPropagation() {} });
  let stopped = false;
  harness.document.dispatch("keydown", {
    key: "Escape", preventDefault() {}, stopPropagation() { stopped = true; },
  }, true);
  assert.equal(harness.pickers[1].destroyed, true);
  assert.equal(stopped, true, "Escape belongs to the menu, not to the register behind it");
  assert.equal(FakeElement.focused, token, "the token keeps the reader's place");
  assert.equal(harness.sent.length, 0, "dismissal writes nothing");
});

test("a row the reader scrolled past takes its menu with it", () => {
  const harness = makeHarness();
  const rows = renderRows(harness, [task(7n, 1)]);
  const token = statusToken(rows[0]);
  token.listeners.get("click")({ target: token, preventDefault() {}, stopPropagation() {} });

  // Another row unmounting is not this menu's business.
  harness.window.__closeStatusMenuFor(new FakeElement("tr"));
  assert.equal(harness.pickers[0].destroyed, false, "a menu belongs to the row that opened it");

  harness.window.__closeStatusMenuFor(rows[0]);
  assert.equal(harness.pickers[0].destroyed, true, "the row that leaves takes its menu with it");
  assert.equal(harness.document.listenerCount("click", true), 0);
});

test("a redraw closes the menu its anchor is rebuilt out of", () => {
  const harness = makeHarness();
  const rows = renderRows(harness, [task(7n, 1)]);
  const token = statusToken(rows[0]);
  token.listeners.get("click")({ target: token, preventDefault() {}, stopPropagation() {} });
  assert.equal(harness.pickers[0].destroyed, false);

  // A table that is rebuilt somewhere else is not this menu's business.
  harness.window.__closeStatusMenuFor(new FakeElement("div"));
  assert.equal(harness.pickers[0].destroyed, false, "another table keeps its hands off the menu");

  harness.window.__renderTaskList();
  assert.equal(harness.pickers[0].destroyed, true, "the rebuilt register carries no menu");
  assert.equal(harness.document.listenerCount("click", true), 0);
});

test("an offline register reports the move instead of writing it", () => {
  const harness = makeHarness();
  const rows = renderRows(harness, [task(7n, 1)]);
  const token = statusToken(rows[0]);
  token.listeners.get("click")({ target: token, preventDefault() {}, stopPropagation() {} });
  vm.runInContext("serverReady = false;", harness.sandbox);

  harness.pickers[0].config.onSelect({ value: 3, label: "DONE" });
  assert.equal(harness.sent.length, 0, "an offline register writes nothing");
  assert.deepEqual(Array.from(harness.sandbox.__errors, (entry) => Array.from(entry)),
    [["Error", "OFFLINE — RECONNECT BEFORE CHANGING A TASK"]]);
});

test("a refused move reports the server's answer and changes nothing", () => {
  const harness = makeHarness();
  const rows = renderRows(harness, [task(7n, 1)]);
  const token = statusToken(rows[0]);
  token.listeners.get("click")({ target: token, preventDefault() {}, stopPropagation() {} });
  harness.pickers[0].config.onSelect({ value: 3, label: "DONE" });
  assert.equal(harness.sent.length, 1, "the move went out before the server answered");

  // The server refuses the move — a full column, or too many active tasks — and
  // answers the move's correlation with S_TaskListResponse.
  const correlationId = vm.runInContext("clientRequestIdCounter", harness.sandbox);
  const message = "Status column is full";
  const messageBytes = new TextEncoder().encode(message);
  const buffer = new ArrayBuffer(2 + 8 + 1 + 2 + 2 + messageBytes.length + 4);
  const view = new DataView(buffer);
  view.setUint16(0, 134, false);
  view.setBigUint64(2, 0n, false);
  view.setUint8(10, 0);
  view.setUint16(11, 0, false);
  view.setUint16(13, messageBytes.length, false);
  new Uint8Array(buffer, 15, messageBytes.length).set(messageBytes);
  view.setUint32(15 + messageBytes.length, correlationId, false);
  vm.runInContext("window.NRCTasks.handleTaskListResponse", harness.sandbox)(view);

  assert.deepEqual(Array.from(harness.sandbox.__errors, (entry) => Array.from(entry)),
    [["Error", message], ["Error", `TASK LIST ERROR: ${message}`]],
    "the register reports what the server answered");
  assert.equal(statusToken(rows[0]).textContent, "TODO", "a refused move leaves the token where it was");
  assert.equal(harness.sent.length, 1, "a refusal writes no second frame");
});

test("the shared picker's own selection path closes the menu and writes the move", () => {
  // The stub above records the register's contract; this case runs the real
  // shared picker, so its re-entrant select → onSelect → destroy → close path is
  // the one under test.
  const harness = makeHarness({ realPicker: true });
  const rows = renderRows(harness, [task(7n, 1)]);
  const token = statusToken(rows[0]);
  token.listeners.get("click")({ target: token, preventDefault() {}, stopPropagation() {} });

  const picker = [...harness.window.CustomPicker.instances][0];
  assert.ok(picker, "the press mounts one picker");
  assert.equal(picker.isOpen, true);
  assert.deepEqual(Array.from(picker.options, (option) => option.label),
    ["BACKLOG", "TODO", "IN PROGRESS", "DONE"]);
  const done = picker.optionsContainer.children.find((option) => option.getAttribute("data-value") === "3");
  assert.ok(done, "the picker holds the drawn statuses");
  picker.dropdown.dispatch("click", done);

  assert.equal(harness.window.CustomPicker.instances.size, 0, "the picker is released with the menu");
  assert.equal(harness.document.listenerCount("click", true), 0, "the menu releases its dismissal");
  assert.equal(token.getAttribute("aria-expanded"), "false");
  assert.deepEqual(readMove(harness.sent[0]), { opcode: 23, convId: 0n, taskId: 7n, status: 3, flags: 0x01, orderIndex: 0 });
});
