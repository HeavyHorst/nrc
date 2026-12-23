import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import vm from "node:vm";

const source = fs.readFileSync(new URL("./tasks.js", import.meta.url), "utf8");

function extractFunction(name) {
  const start = source.indexOf(`function ${name}(`);
  assert.notEqual(start, -1);
  let depth = 0;
  let opened = false;
  for (let i = start; i < source.length; i++) {
    if (source[i] === "{") { depth++; opened = true; }
    if (source[i] === "}" && --depth === 0 && opened) return source.slice(start, i + 1);
  }
  throw new Error(`Could not extract ${name}`);
}

function loadRequestTask() {
  const sends = [];
  const sandbox = { BigInt, sends, window: {} };
  vm.runInNewContext(`
    const roomTasks = new Map();
    const pendingExactTaskRequests = new Map();
    const pendingTaskBatchReads = new Map();
    const pendingTaskRpcs = new Map();
    const taskMutationVersions = new Map();
    const pendingTaskUpdateCorrelations = new Set();
    const pendingTaskDeletes = new Set();
    const taskPageState = new Map();
    let taskDependencyQuery = null;
    let ready = true;
    function sendGetTask(convId, taskId, options) {
      if (!ready) return undefined;
      const request = { convId, taskId, options, correlationId: sends.length + 1 };
      sends.push(request);
      pendingTaskRpcs.set(request.correlationId, options);
      return request.correlationId;
    }
    ${extractFunction("requestTask")}
    ${extractFunction("clearPendingTaskRpcs")}
    this.api = { roomTasks, requestTask, clearPendingTaskRpcs, pendingTaskRpcs, setReady: (value) => { ready = value; } };
  `, sandbox);
  return { ...sandbox.api, sends };
}

test("replayed creates acknowledge the caller without overwriting an edit or restoring a removed task", () => {
  const task = { convId: 0n, id: 42n, title: "Original" };
  const current = { ...task, title: "Edited" };
  const tasks = new Map([[task.id, current]]);
  const replies = [], events = [];
  const sandbox = {
    window: { NRCFrames: { decodeServerFrame: () => ({ task, correlationId: 7 }) } },
    pendingTaskRpcs: new Map([[7, { onSuccess: reply => replies.push(reply.task) }]]),
    roomTasks: new Map([[0n, tasks]]), taskMutationVersions: new Map(), taskMutationSequence: 2,
    document: { dispatchEvent: event => events.push(event.detail.task) }, CustomEvent,
  };
  vm.runInNewContext(extractFunction("handleTaskCreated"), sandbox);
  sandbox.handleTaskCreated();
  sandbox.handleTaskCreated();
  assert.equal(tasks.get(task.id), current);
  assert.deepEqual(replies, [current]);
  assert.deepEqual(events, [current]);
  tasks.clear();
  sandbox.taskMutationVersions.set(task.id, { version: 2, deleted: true });
  sandbox.handleTaskCreated();
  assert.equal(tasks.size, 0);
  assert.equal(sandbox.taskMutationSequence, 2);
});

test("uncertain retry and late original ACKs revalidate rather than cache or announce a historical create", () => {
  for (const order of [[7, 8], [8, 7], [8]]) {
    const task = { convId: 0n, id: 42n, title: "Original" };
    const current = { ...task, title: "Edited" };
    const reads = [], replies = [];
    const createSubmission = {};
    const sandbox = {
      window: { NRCFrames: { decodeServerFrame: frame => frame } },
      roomTasks: new Map(), taskMutationVersions: new Map(), taskMutationSequence: 0,
      pendingTaskRpcs: new Map(), pendingExactTaskRequests: new Map(), pendingTaskBatchReads: new Map(),
      sendGetTask(convId, taskId, callbacks) {
        reads.push([convId, taskId]);
        sandbox.pendingTaskRpcs.set(9, callbacks);
        return 9;
      },
      refreshTaskSearchAfterMutation() {}, invalidateTaskList() {}, kanbanVisible: false,
    };
    vm.runInNewContext(["handleTaskCreated", "requestTask", "handleTaskFull", "mergeTaskRead"].map(extractFunction).join("\n"), sandbox);
    const register = id => sandbox.pendingTaskRpcs.set(id, { createSubmission, onSuccess: reply => replies.push(reply.correlationId) });
    register(7);
    createSubmission.uncertain = true;
    if (order.length === 1) sandbox.pendingTaskRpcs.clear(); // reconnect
    register(8);
    for (const correlationId of order) sandbox.handleTaskCreated({ task, correlationId });
    assert.deepEqual(replies, order);
    assert.deepEqual(reads, [[0n, 42n]]);
    assert.equal(sandbox.roomTasks.size, 0);
    assert.equal(sandbox.taskMutationSequence, 0);
    sandbox.handleTaskFull({ convId: 0n, correlationId: 9, success: true, hasTask: true, task: current });
    assert.equal(sandbox.roomTasks.get(0n).get(42n), current);
  }
});

test("exact task reads hit cache and preserve 64-bit IDs", () => {
  const { roomTasks, requestTask, sends } = loadRequestTask();
  const id = 9007199254740999n;
  const task = { convId: 0n, id };
  roomTasks.set(0n, new Map([[id, task]]));
  let loaded;
  assert.equal(requestTask(7n, id, { onSuccess: ({ task }) => { loaded = task; } }), task);
  assert.equal(loaded, task);
  assert.equal(sends.length, 0);
});

test("exact task reads coalesce across legacy room references and clear after errors for retry", () => {
  const { requestTask, sends } = loadRequestTask();
  const calls = [];
  const first = requestTask(7n, 42n, { onError: () => calls.push("a") });
  assert.equal(requestTask(7n, 42n, { onError: () => calls.push("b") }), first);
  const otherRoom = requestTask(8n, 42n);
  assert.equal(otherRoom, first);
  assert.equal(sends.length, 1);
  assert.equal(sends[0].convId, 0n);
  sends[0].options.onError({ message: "not found" });
  assert.deepEqual(calls, ["a", "b"]);
  assert.notEqual(requestTask(7n, 42n), first);
  assert.equal(sends.length, 2);
});

test("forced task reads revalidate cached records and fail offline rather than returning stale data", () => {
  const f = loadRequestTask();
  f.roomTasks.set(0n, new Map([[42n, { id: 42n, title: 'Old title' }]]));
  let result, failed = false;
  f.requestTask(0n, 42n, { force: true, onSuccess: ({ task }) => { result = task; } });
  assert.equal(result, undefined);
  f.sends[0].options.onSuccess({ task: { id: 42n, title: 'Current title' } });
  assert.equal(result.title, 'Current title');
  f.setReady(false);
  f.requestTask(0n, 42n, { force: true, onSuccess: () => assert.fail('stale cache returned'), onError: () => { failed = true; } });
  assert.equal(failed, true);
});

test("unavailable task transport reports failure and permits a later retry", () => {
  const f = loadRequestTask();
  f.setReady(false);
  let errors = 0;
  assert.equal(f.requestTask(7n, 42n, { onError: () => errors++ }), undefined);
  assert.equal(errors, 1);
  assert.equal(f.sends.length, 0);
  f.setReady(true);
  assert.equal(f.requestTask(7n, 42n), 1);
});

test("task disconnect notifies all subscribers even when an earlier raw callback throws", () => {
  const f = loadRequestTask();
  f.pendingTaskRpcs.set(0, { onError: () => { throw new Error("expected callback failure"); } });
  let errors = 0;
  f.requestTask(7n, 42n, { onError: () => errors++ });
  f.requestTask(7n, 42n, { onError: () => errors++ });
  f.setReady(false);
  f.clearPendingTaskRpcs();
  assert.equal(errors, 2);
  assert.equal(f.pendingTaskRpcs.size, 0);
  f.setReady(true);
  assert.equal(f.requestTask(7n, 42n), 2);
});
