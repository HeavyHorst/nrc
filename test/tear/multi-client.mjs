import { choice, expect } from '@anomaly/tear/host';
import { browserHost, ready, serve } from './fixture.mjs';

// A and B share a workspace. C has the same project names in a second one.
// Only symbolic slots cross the Tear boundary: IDs can overlap across workspaces.
const initial = () => [
  { title: 'alpha', status: 0, project: 'red' },
  { title: 'beta', status: 1, project: 'blue' },
  { title: 'private', status: 0, project: 'red' },
];
const slots = client => client === 2 ? [2] : [0, 1];
const mask = 31;

async function read(page, statusMask) {
  await page.evaluate(mask => {
    window.trialPage = new Promise((resolve, reject) => {
      sendListTasksPaged(0n, mask, 100, null, null, {
        onSuccess: ({ tasks }) => resolve(tasks.map(t => t.title).sort()), onError: reject,
      });
    });
  }, statusMask);
}

async function snapshot(page, ids) {
  return page.evaluate(ids => [...roomTasks.get(0n).values()].map(t => ({
    slot: ids.indexOf(String(t.id)), title: t.title, status: t.status, project: t.project,
  })).sort((a, b) => a.slot - b.slot), ids);
}

async function mutate(page, action, id) {
  await page.evaluate(({ op, id, title, status, project }) => {
    if (op === 'move') sendMoveTask(0n, BigInt(id), status);
    if (op === 'edit') sendUpdateTask(0n, BigInt(id), title, '', status, '', 128, 0, '', 0n, 0n, [], project);
    if (op === 'delete') sendDeleteTask(0n, BigInt(id));
  }, { ...action, id });
}

async function observeMutation(page, op, id) {
  await page.evaluate(({ op, id }) => {
    const code = { move: Opcode.S_TaskMoved, edit: Opcode.S_TaskUpdated, delete: Opcode.S_TaskDeleted }[op];
    window.trialMutation = new Promise(resolve => {
      const socket = ws;
      function listen({ data }) {
        const view = new DataView(data);
        if (view.getUint16(0) !== code) return;
        const frame = NRCFrames.decodeServerFrame(view);
        if (String(frame.taskId ?? frame.task.id) !== id) return;
        socket.removeEventListener('message', listen);
        resolve(true);
      }
      socket.addEventListener('message', listen);
    });
  }, { op, id });
}

const clients = browserHost({
  async open(ctx, connect) {
    const pages = await Promise.all([connect('alice'), connect('bob'), connect('carol', '-other')]);
    const ids = [];
    for (const [slot, task] of initial().entries()) {
      ids.push(await pages[slot].evaluate(({ title, status, project }) => new Promise((resolve, reject) => {
        sendCreateTask(0n, title, '', 128, 0, '', 0n, [], status, 0, project,
          { onSuccess: ({ task }) => resolve(String(task.id)), onError: reject });
      }), task));
    }
    await Promise.all(pages.map(async page => {
      await read(page, mask);
      await page.evaluate(() => trialPage);
    }));
    return { pages, ids };
  },
  async act({ pages, ids }, action) {
    const { client, slot, op, order } = action;
    const writer = pages[client];
    const reader = pages[1 - client];
    let titles;
    if (op === 'reload') {
      await read(writer, action.mask);
      titles = await writer.evaluate(() => trialPage);
    } else {
      let release;
      if (order === 'latePage' || order === 'disconnect') {
        const captured = reader.gate.holdPage(mask, { reorder: order === 'latePage' });
        await read(reader, mask);
        release = await captured;
        if (order === 'disconnect') {
          await reader.evaluate(() => ws.close(1000));
          await reader.waitForFunction(() => !serverReady && ws.readyState === WebSocket.CLOSED);
        }
      }
      const listeners = reader && order !== 'disconnect' ? [writer, reader] : [writer];
      await Promise.all(listeners.map(p => observeMutation(p, op, ids[slot])));
      await mutate(writer, action, ids[slot]);
      await Promise.all(listeners.map(p => p.evaluate(() => trialMutation)));
      if (order === 'disconnect') {
        const generation = reader.gate.generation;
        await reader.evaluate(() => connectWebSocket());
        await ready(reader);
        expect(reader.gate.generation, 'fresh socket').toEqual(generation + 1);
        await read(reader, mask);
        titles = await reader.evaluate(() => trialPage);
      } else if (order === 'latePage') {
        release();
        titles = await reader.evaluate(() => trialPage);
      }
    }
    const caches = await Promise.all(pages.map((page, i) => snapshot(page,
      ids.map((id, slot) => slots(i).includes(slot) ? id : null))));
    return { caches, titles: titles ?? null };
  },
});

await serve([{
  kind: 'tear-test', id: 'task-multi-client', hosts: { clients }, maxSteps: 16,
  state: () => ({ tasks: initial(), revision: 0 }),
  choices({ state }) {
    const actions = [];
    for (const client of [0, 1, 2]) {
      for (const filter of [1, 2, mask]) actions.push({ client, op: 'reload', mask: filter });
      for (const slot of slots(client)) {
        const task = state.tasks[slot];
        if (!task) continue;
        for (const order of client === 2 ? ['live'] : ['live', 'latePage', 'disconnect']) {
          const base = { client, slot, order };
          actions.push({ ...base, op: 'edit', title: `slot-${slot}-v${state.revision + 1}`,
            status: task.status, project: task.project === 'red' ? 'blue' : 'red' });
          actions.push({ ...base, op: 'move', status: 1 - task.status });
          if (client !== 2 && state.tasks[1 - slot]) actions.push({ ...base, op: 'delete' });
        }
      }
    }
    return actions.map(action => choice(action));
  },
  act(w, action) {
    const { slot, op, title, project, status } = action;
    if (op === 'delete') w.state.tasks[slot] = null;
    if (op === 'move') w.state.tasks[slot].status = status;
    if (op === 'edit') {
      w.state.revision++;
      w.state.tasks[slot] = { title, project, status };
    }
    w.hosts.clients.send(action);
  },
  reply({ state }, { action }, result) {
    const expected = [0, 1, 2].map(client => slots(client).filter(slot => state.tasks[slot])
      .map(slot => ({ slot, ...state.tasks[slot] })));
    expect(result.caches, 'workspace isolation and convergence').toEqual(expected);
    if (action.op === 'reload' || ['latePage', 'disconnect'].includes(action.order)) {
      const rows = expected[action.client].filter(t => (action.mask ?? mask) & (1 << t.status));
      expect(result.titles, 'page membership after delivery').toEqual(rows.map(t => t.title).sort());
    }
  },
}]);
