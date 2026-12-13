// python3 test/run_tear_campaign.py --test task-reconnect --seed 37 --plant-bug
// Replace --seed 37 with --replay TOKEN; replace --plant-bug with --fixed for the control.
import { choice, expect } from '@anomaly/tear/host';
import { browserHost, Opcode, ready, serve } from './fixture.mjs';

const reload = page => page.evaluate(() => new Promise((resolve, reject) => {
  const socket = ws;
  const row = t => [String(t.id), t.title, String(t.updatedAt)];
  const onFrame = ({ data }) => {
    const view = new DataView(data);
    if (view.getUint16(0) !== Opcode.S_TaskListPage) return;
    const frame = NRCFrames.decodeServerFrame(view);
    // Admission refusals carry the same ID and an empty list. The client
    // retries those and invokes onError below if the request finally fails.
    if (frame.correlationId !== id || !frame.success) return;
    socket.removeEventListener('message', onFrame);
    window.raceTrace?.push(`page:${frame.tasks.map(t => t.title).join(',')}`);
    resolve({ wire: frame.tasks.map(row), cache: [...roomTasks.get(0n).values()].map(row) });
  };
  window.raceTrace?.push('request');
  socket.addEventListener('message', onFrame);
  const id = sendListTasksPaged(0n, 15, 100, null, null, { onSuccess() {}, onError(error) {
    socket.removeEventListener('message', onFrame); reject(error);
  } });
  if (id == null) { socket.removeEventListener('message', onFrame); reject(new Error('Reload not sent')); }
}));

const clients = {
  async open({ bug }, connect) {
    const [a, b] = await Promise.all([connect('writer'), connect('reader')]);
    const commit = await a.evaluate(() => new Promise((resolve, reject) => {
      sendCreateTask(0n, 'revision-0', '', 128, 0, '', 0n, [], 0, 0, '', {
        onError: reject, onSuccess: ({ task }) => resolve([String(task.id), task.title, String(task.updatedAt)]),
      });
    }));
    const initial = await reload(b);
    expect(initial.cache, 'initial reader cache').toEqual([commit]);
    if (bug) await b.evaluate(() => {
      // Plant a stale-cache merge only in this page: older cached rows win
      // over fresh server rows on task-page reads following a disconnect.
      const original = sendListTasksPaged;
      sendListTasksPaged = (...args) => {
        const options = args[5];
        if (window.offlineRows && options?.onSuccess) {
          const done = options.onSuccess;
          args[5] = { ...options, onSuccess(result) {
            for (const t of result.tasks) if (offlineRows.has(t.id)) roomTasks.get(0n).set(t.id, offlineRows.get(t.id));
            done(result);
          } };
        }
        return original(...args);
      };
    });
    return { a, b, commit, revision: 0 };
  },
  async act(app, { op }) {
    const { a, b } = app;
    if (op === 'disconnect') {
      await b.evaluate(() => { window.offlineRows = new Map(roomTasks.get(0n)); ws.close(1000); });
      await b.waitForFunction(() => !serverReady && ws.readyState === WebSocket.CLOSED);
    } else if (op === 'reconnect') {
      await b.evaluate(() => connectWebSocket()); // initializeSession resubscribes
      await ready(b);
    } else if (op === 'edit') {
      app.commit = await a.evaluate(([id, revision]) => new Promise((resolve, reject) => {
        sendUpdateTask(0n, BigInt(id), `revision-${revision}`, '', 0, '', 128, 0, '', 0n, 0n, [], '', {
          onError: reject, onSuccess: ({ task }) => resolve([String(task.id), task.title, String(task.updatedAt)]),
        });
      }), [app.commit[0], ++app.revision]);
      expect(app.commit[1], 'committed edit').toEqual(`revision-${app.revision}`);
    } else {
      const { wire, cache } = await reload(op === 'readWriter' ? a : b);
      expect(wire, 'server page').toEqual([app.commit]);
      // Keep timestamps/IDs out of replay history, but compare both exactly.
      return { titles: cache.map(row => row[1]), matchesCommit: JSON.stringify(cache) === JSON.stringify(wire) };
    }
    return null;
  },
};

const racingClients = browserHost({
  open: clients.open,
  async act(app, { op }) {
    const { b } = app;
    await b.evaluate(id => {
      window.raceTrace = [];
      window.sawUpdate = new Promise(resolve => {
        const onFrame = ({ data }) => {
          const view = new DataView(data);
          if (view.getUint16(0) !== Opcode.S_TaskUpdated) return;
          const { task } = NRCFrames.decodeServerFrame(view);
          if (String(task.id) !== id) return;
          ws.removeEventListener('message', onFrame);
          raceTrace.push(`update:${task.title}`);
          resolve([String(task.id), task.title, String(task.updatedAt)]);
        };
        ws.addEventListener('message', onFrame);
      });
    }, app.commit[0]);
    const previous = app.commit[1];
    const edit = () => clients.act(app, { op: 'edit' });
    if (op === 'launchEditFirst') {
      const captured = b.gate.hold((dir, code) => dir === 'in' && code === Opcode.S_TaskUpdated);
      await edit();
      const release = await captured;
      await Promise.all([reload(b), b.waitForFunction(() => raceTrace.includes('request')).then(release)]);
    } else {
      const captured = b.gate.holdPage(15, { outgoing: op === 'delayOutgoingRead' });
      await Promise.all([reload(b), captured.then(async release => {
        await edit();
        if (op === 'delayOutgoingRead') await b.evaluate(() => sawUpdate);
        release();
      })]);
    }
    const { update, cache, trace } = await b.evaluate(async () => ({
      update: await sawUpdate,
      cache: [...roomTasks.get(0n).values()].map(t => [String(t.id), t.title, String(t.updatedAt)]),
      trace: raceTrace,
    }));
    if (process.env.TRACE_RACE) console.error(JSON.stringify({ op, trace, cached: cache.map(t => t[1]), committed: app.commit[1] }));
    expect(update, 'broadcast matches writer ack').toEqual(app.commit);
    expect(cache, 'reader after page and update').toEqual([app.commit]);
    expect(trace, 'delivery order').toEqual(op === 'launchReadFirst'
      ? ['request', `page:${previous}`, `update:${app.commit[1]}`]
      : ['request', `update:${app.commit[1]}`, `page:${app.commit[1]}`]);
    return { trace };
  },
});

await serve([{
    kind: 'tear-test', id: 'task-reconnect', bug: 'stale-cache', maxSteps: 16,
    hosts: { clients: browserHost(clients) }, state: () => ({ online: true, revision: 0 }),
    choices: ({ state }) => (state.online ? ['disconnect', 'readReader', 'edit', 'readWriter'] : ['edit', 'reconnect', 'readWriter']).map(op => choice({ op })),
    act(w, action) {
      if (action.op === 'edit') w.state.revision++;
      if (action.op === 'disconnect' || action.op === 'reconnect') w.state.online = action.op === 'reconnect';
      w.hosts.clients.send(action);
    },
    reply(w, sent, result) {
      if (result) expect(result, `${sent.action.op} matches committed task`).toEqual({ titles: [`revision-${w.state.revision}`], matchesCommit: true });
    },
  }, {
    kind: 'tear-test', id: 'task-page-live-update', maxSteps: 8,
    hosts: { clients: racingClients },
    choices: () => ['launchReadFirst', 'launchEditFirst', 'delayOutgoingRead'].map(op => choice({ op })),
    act(w, action) { w.hosts.clients.send(action); },
  }]);
