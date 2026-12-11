// Same disposable Odin fixture as reconnect.mjs. NRC_TEAR_PORT selects its HTTP port.
import { randomUUID } from 'node:crypto';
import { chromium } from 'playwright';
import { host, choice, serveTests, expect } from '@anomaly/tear/host';

const origin = `http://127.0.0.1:${Number(process.env.NRC_TEAR_PORT || 18191)}`;
const project = 'tear-project-A';
// Put the two real records in separate RPCs without seeding 63 extra tasks.
const missing = Array.from({ length: 63 }, (_, i) => 9007199254741000n + BigInt(i));
let browser;

function scenario(id, batch) {
  const clients = host({
    async open() {
      const env = Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith('TEAR_') && k !== 'LD_PRELOAD'));
      browser ??= await chromium.launch({ env });
      const url = `${origin}/#workspace=tear-${randomUUID()}`;
      const page = async user => {
        const p = await browser.newPage({ serviceWorkers: 'block', extraHTTPHeaders: { 'x-nrc-test-user': user } });
        await p.route('**/*', r => new URL(r.request().url()).origin === origin ? r.continue() : r.abort());
        return p;
      };
      const connect = async p => {
        await p.goto(url);
        await p.waitForFunction(() => typeof serverReady !== 'undefined' && serverReady && getTaskPageState(0n, ACTIVE_TASK_MASK).loaded);
      };
      const writer = await page('writer'); await connect(writer);
      const ids = await writer.evaluate(async ({ batch, project }) => {
        const ids = [];
        for (const title of ['alpha', 'omega']) ids.push(await new Promise((resolve, reject) =>
          sendCreateTask(0n, title, '', 128, 0, '', 0n, [], batch ? 3 : 0, 0, project,
            { onSuccess: ({ task }) => resolve(String(task.id)), onError: reject })));
        return ids;
      }, { batch, project });
      const reader = await page('reader');
      const held = Promise.withResolvers();
      const requests = new Map();
      const chunks = [[BigInt(ids[0]), ...missing], [BigInt(ids[1])]];
      const wire = [];
      let armed = false;
      await reader.routeWebSocket('**/*', socket => {
        const server = socket.connectToServer();
        socket.onMessage(bytes => {
          if (armed && Buffer.isBuffer(bytes)) {
            const op = bytes.readUInt16BE();
            if (batch && op === 60) {
              const chunk = chunks.find(chunk => chunk.length === bytes.readUInt16BE(15) &&
                chunk.every((id, i) => id === bytes.readBigUInt64BE(17 + 8 * i)));
              if (chunk) requests.set(bytes.readUInt32BE(10), chunk.length);
            }
            if (!batch && op === 28 && bytes.includes(Buffer.from(project))) requests.set(bytes.readUInt32BE(bytes.length - 4), 'query');
          }
          server.send(bytes);
        });
        server.onMessage(bytes => {
          if (armed && Buffer.isBuffer(bytes) && bytes.readUInt16BE() === (batch ? 135 : 138) && bytes[10] === 1) {
            const cid = bytes.readUInt32BE(bytes.length - 4);
            if (requests.has(cid)) {
              wire.push({ size: requests.get(cid), bytes });
              if (batch ? requests.get(cid) === 1 : wire.length === 1) {
                held.resolve(() => socket.send(bytes)); return;
              }
            }
          }
          socket.send(bytes);
        });
      });
      await connect(reader);
      return { reader, writer, ids, wire, held, arm() { armed = true; } };
    },
    async act(app, { op }) {
      const { reader, writer, ids, wire } = app;
      if (op === 'startRead') {
        app.arm();
        await reader.evaluate(({ batch, ids, project, missing }) => {
          const [alpha, omega] = ids.map(BigInt);
          if (batch && [alpha, omega].some(id => roomTasks.get(0n)?.has(id))) throw Error('Expected two cold Done records');
          window.pageResult = batch ? requestTasksByIds(0n, [alpha, ...missing, omega]).then(tasks => tasks.map(t => t.title)) :
            NRCTaskQuery.requestPage({ project, sort: 'title' }).then(p => ({ titles: p.tasks.map(t => t.title), total: p.total }));
          window.mutation = new Promise(resolve => {
            const listen = ({ data }) => {
              const v = new DataView(data);
              if (v.getUint16(0) !== (batch ? Opcode.S_TaskDeleted : Opcode.S_TaskUpdated)) return;
              const f = NRCFrames.decodeServerFrame(v);
              if ((batch ? f.taskId : f.task.id) !== alpha) return;
              ws.removeEventListener('message', listen); resolve(batch ? 'deleted' : f.task.project);
            };
            ws.addEventListener('message', listen);
          });
        }, { batch, ids, project, missing });
        app.release = await app.held.promise;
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
        }, { id: ids[0], batch });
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
    close: app => Promise.all([app.reader.close(), app.writer.close()]),
  });
  return { kind: 'tear-test', id, maxSteps: 3, hosts: { clients }, state: () => ({ ops: [] }),
    choices: ({ state }) => (state.ops.length ? ['mutate', 'deliverPage'].filter(op => !state.ops.includes(op)) : ['startRead']).map(op => choice({ op })),
    act(w, action) { w.state.ops.push(action.op); w.hosts.clients.send(action); },
    reply(w, sent, reply) {
      if (sent.action.op === 'deliverPage') {
        const titles = w.state.ops.includes('mutate') ? ['omega'] : ['alpha', 'omega'];
        expect(reply.result, 'reader membership at completion').toEqual(batch ? titles : { titles, total: titles.length });
      }
      if (w.state.ops.length === 3) {
        expect(reply.cache, 'final reader cache by ID').toEqual([batch ? null : ['alpha', 'B'], ['omega', project]]);
      }
    },
  };
}

try { await serveTests([scenario('project-change-during-query', false), scenario('delete-between-id-batches', true)]); }
finally { await browser?.close(); }
