import { choice, expect } from '@anomaly/tear/host';
import { browserHost, Opcode, serve } from './fixture.mjs';

const project = 'tear-project-A';
// Put the two real records in separate RPCs without seeding 63 extra tasks.
const missing = Array.from({ length: 63 }, (_, i) => 9007199254741000n + BigInt(i));

function scenario(id, batch) {
  const clients = browserHost({
    async open(ctx, connect) {
      const writer = await connect('writer');
      const ids = await writer.evaluate(async ({ batch, project }) => {
        const ids = [];
        for (const title of ['alpha', 'omega']) ids.push(await new Promise((resolve, reject) =>
          sendCreateTask(0n, title, '', 128, 0, '', 0n, [], batch ? 3 : 0, 0, project,
            { onSuccess: ({ task }) => resolve(String(task.id)), onError: reject })));
        return ids;
      }, { batch, project });
      return { reader: await connect('reader'), writer, ids };
    },
    async act(app, { op, target }) {
      const { reader, writer, ids } = app;
      if (op === 'startRead') {
        app.target = ids[target];
        const requests = new Map();
        const chunks = [[BigInt(ids[0]), ...missing], [BigInt(ids[1])]];
        const wire = [];
        const held = reader.gate.hold((dir, code, bytes) => {
          if (dir === 'out') {
            if (batch && code === Opcode.C_GetTasksByIDs) {
              const chunk = chunks.find(chunk => chunk.length === bytes.readUInt16BE(15) &&
                chunk.every((id, i) => id === bytes.readBigUInt64BE(17 + 8 * i)));
              if (chunk) requests.set(bytes.readUInt32BE(10), chunk.length);
            }
            if (!batch && code === Opcode.C_QueryTasks && bytes.includes(Buffer.from(project))) requests.set(bytes.readUInt32BE(bytes.length - 4), 'query');
          } else if (code === (batch ? Opcode.S_TaskListPage : Opcode.S_TaskQueryPage) && bytes[10] === 1) {
            const size = requests.get(bytes.readUInt32BE(bytes.length - 4));
            if (size) wire.push({ size, bytes });
            return size === (batch ? 1 : 'query');
          }
        }, { reorder: true });
        await reader.evaluate(({ batch, ids, target, project, missing }) => {
          const [alpha, omega] = ids.map(BigInt);
          if (batch && [alpha, omega].some(id => roomTasks.get(0n)?.has(id))) throw Error('Expected two cold Done records');
          window.pageResult = batch ? requestTasksByIds(0n, [alpha, ...missing, omega]).then(tasks => tasks.map(t => t.title)) :
            NRCTaskQuery.requestPage({ project, sort: 'title' }).then(p => ({ titles: p.tasks.map(t => t.title), total: p.total }));
          window.mutation = new Promise(resolve => {
            const listen = ({ data }) => {
              const v = new DataView(data);
              if (v.getUint16(0) !== (batch ? Opcode.S_TaskDeleted : Opcode.S_TaskUpdated)) return;
              const f = NRCFrames.decodeServerFrame(v);
              if ((batch ? f.taskId : f.task.id) !== BigInt(target)) return;
              ws.removeEventListener('message', listen); resolve(batch ? 'deleted' : f.task.project);
            };
            ws.addEventListener('message', listen);
          });
        }, { batch, ids, target: app.target, project, missing });
        app.release = await held;
        if (batch) {
          // An unrelated one-ID read must complete while omega's response is held.
          const unrelated = await reader.evaluate(async () => (await requestTasksByIds(0n, [9007199254740999n])).length);
          expect(unrelated, 'unrelated batch passed gate').toEqual(0);
          await reader.waitForFunction(id => roomTasks.get(0n)?.has(BigInt(id)), ids[0]);
        }
        const pages = [];
        for (const { size, bytes } of wire) {
          const titles = await reader.evaluate(bytes => NRCFrames.decodeServerFrame(new DataView(Uint8Array.from(bytes).buffer)).tasks.map(t => t.title), [...bytes]);
          pages.push([size, titles]);
        }
        pages.sort((a, b) => Number(b[0]) - Number(a[0]));
        expect(pages, 'correlated server snapshots').toEqual(batch ? [[64, ['alpha']], [1, ['omega']]] : [['query', ['alpha', 'omega']]]);
        return { wire: pages };
      }
      let reply;
      if (op === 'mutate') {
        await writer.evaluate(({ id, batch }) => {
          if (batch) sendDeleteTask(0n, BigInt(id));
          else return new Promise((resolve, reject) => sendUpdateTask(0n, BigInt(id), 'alpha', '', 0, '', 128, 0, '', 0n, 0n, [], 'B',
            { onError: reject, onSuccess: () => resolve() }));
        }, { id: app.target, batch });
        const broadcast = await reader.evaluate(() => window.mutation);
        expect(broadcast, 'reader received mutation').toEqual(batch ? 'deleted' : 'B');
        reply = { broadcast };
      } else {
        app.release();
        reply = { result: await reader.evaluate(() => window.pageResult) };
      }
      reply.cache = await reader.evaluate(ids => ids.map(id => {
        const task = roomTasks.get(0n)?.get(BigInt(id));
        return task ? [task.title, task.project] : null;
      }), ids);
      return reply;
    },
  });
  return { kind: 'tear-test', id, bug: batch ? 'resurrect-task' : 'stale-project',
    maxSteps: 3, hosts: { clients }, state: () => ({ ops: [] }),
    choices({ state }) {
      if (!state.ops.length) return (batch ? [0, 1] : [0]).map(target => choice({ op: 'startRead', target }));
      return ['mutate', 'deliverPage'].filter(op => !state.ops.includes(op)).map(op => choice({ op }));
    },
    act(w, action) {
      if (action.op === 'startRead') w.state.target = action.target;
      w.state.ops.push(action.op);
      w.hosts.clients.send(action);
    },
    reply(w, sent, reply) {
      if (sent.action.op === 'deliverPage') {
        const titles = ['alpha', 'omega'];
        if (w.state.ops.includes('mutate')) titles.splice(w.state.target, 1);
        expect(reply.result, 'reader membership at completion').toEqual(batch ? titles : { titles, total: titles.length });
      }
      if (w.state.ops.length === 3) {
        const cache = [['alpha', project], ['omega', project]];
        cache[w.state.target] = batch ? null : ['alpha', 'B'];
        expect(reply.cache, 'final reader cache by ID').toEqual(cache);
      }
    },
  };
}

await serve([scenario('project-change-during-query', false), scenario('delete-between-id-batches', true)]);
