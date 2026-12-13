import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { chromium } from 'playwright';
import { host, serveTests } from '@anomaly/tear/host';
import Opcode from '../../protocol-js/opcodes.js';
export { Opcode };

const origin = `http://127.0.0.1:${Number(process.env.NRC_TEAR_PORT || 18191)}`;
let browser;

// Replace one guard only in the reader's script response. The writer and
// the independent model must never run the mutated code.
const mutations = {
  'stale-project': ['task-query.js', 'if (readVersion !== options.readVersion?.()) {', 'if (false) {'],
  'resurrect-task': ['tasks.js',
    'if (taskMutationVersions.get(task.id)?.version > readVersion || current?.updatedAt > task.updatedAt) return current;',
    'if (current?.updatedAt > task.updatedAt) return current;'],
  'deleted-preview': ['notes.js', 'if (!asset && (isSelectedNote(convId, assetId) ||',
    'if (asset && (isSelectedNote(convId, assetId) ||'],
  'reversed-member': ['slices.js', 'id: sliceIsTarget ? edge.sourceId : edge.targetId,',
    'id: sliceIsTarget ? edge.targetId : edge.sourceId,'],
};

// One barrier per client. Normally subsequent frames in that direction queue
// behind it. Only synthetic late-reply tests may let them overtake it.
class Gate {
  generation = 0;
  trace = [];

  attach(socket) {
    const generation = ++this.generation;
    this.barrier = null;
    const server = socket.connectToServer();
    const route = (direction, target) => bytes => {
      if (generation !== this.generation) return;
      const op = Buffer.isBuffer(bytes) ? bytes.readUInt16BE() : null;
      this.trace.push(`${generation}:${direction}:${op}`);
      if (this.trace.length > 16) this.trace.shift();
      const b = this.barrier;
      if (b && !b.queue.length && b.match(direction, op, bytes)) {
        b.queue.push(() => target.send(bytes));
        b.direction = direction;
        b.captured.resolve();
      } else if (b?.direction === direction && !b.reorder) {
        b.queue.push(() => target.send(bytes));
      } else target.send(bytes);
    };
    socket.onMessage(route('out', server));
    server.onMessage(route('in', socket));
  }

  holdPage(mask, { outgoing = false, reorder = false } = {}) {
    let correlation;
    return this.hold((dir, code, bytes) => {
      if (dir === 'out' && code === Opcode.C_ListTasksPaged && bytes[10] === mask) {
        correlation = bytes.readUInt32BE(bytes.length - 4);
        return outgoing;
      }
      return dir === 'in' && code === Opcode.S_TaskListPage && bytes[10] === 1 &&
        bytes.readUInt32BE(bytes.length - 4) === correlation;
    }, { reorder });
  }

  hold(match, { reorder = false } = {}) {
    if (this.barrier) throw Error('Barrier already armed');
    const b = this.barrier = { match, reorder, queue: [], captured: Promise.withResolvers() };
    return b.captured.promise.then(() => () => {
      if (this.barrier !== b) throw Error('Expired frame barrier');
      this.barrier = null;
      for (const deliver of b.queue) deliver();
    });
  }
}

export const ready = page => page.waitForFunction(() => typeof serverReady !== 'undefined' &&
  serverReady && getTaskPageState(0n, ACTIVE_TASK_MASK).loaded);

async function bounded(label, pages, run) {
  let timer;
  try {
    return await Promise.race([run(), new Promise((_, reject) => {
      timer = setTimeout(() => reject(Error(`Timed out: ${label}`)), 8000);
    })]);
  } catch (err) {
    console.error(label, pages.map(p => [p.user, p.gate.trace, p.gate.barrier?.queue.length]), err);
    throw err;
  } finally { clearTimeout(timer); }
}

export function browserHost({ open, act }) {
  let pages;
  const close = () => Promise.all(pages.map(p => p.context().close()));
  return host({
    async open(ctx) {
      pages = [];
      // The external fixture and Chromium need real sockets and wall time.
      const env = Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith('TEAR_') && k !== 'LD_PRELOAD'));
      browser ??= await chromium.launch({ env });
      const workspace = `tear-${randomUUID()}`;
      async function connect(user, suffix = '') {
        const page = await browser.newPage({ serviceWorkers: 'block', extraHTTPHeaders: { 'x-nrc-test-user': user } });
        page.user = user;
        page.gate = new Gate();
        pages.push(page);
        page.setDefaultTimeout(5000);
        if (process.env.DEBUG_PILOT) page.on('console', msg => console.error(user, msg.text()));
        await page.route('**/*', r => new URL(r.request().url()).origin === origin ? r.continue() : r.abort());
        if (user === 'reader' && mutations[ctx.bug]) {
          const [file, before, after] = mutations[ctx.bug];
          const source = readFileSync(new URL(`../../client/${file}`, import.meta.url), 'utf8');
          if (source.split(before).length !== 2) throw Error(`${ctx.bug}: expected one anchor in ${file}`);
          await page.route(url => url.origin === origin && url.pathname === `/${file}`, route =>
            route.fulfill({ contentType: 'text/javascript', body: source.replace(before, after) }));
        }
        // Render real note previews without fetching scripts from the CDN during replay.
        for (const [source, file] of [
          ['marked@16.1.1/lib/marked.umd.js', 'marked/lib/marked.umd.js'],
          ['dompurify@3/dist/purify.min.js', 'dompurify/dist/purify.min.js'],
        ]) {
          await page.route(`https://cdn.jsdelivr.net/npm/${source}`, route => route.fulfill({
            path: fileURLToPath(new URL(`./node_modules/${file}`, import.meta.url)),
          }));
        }
        await page.routeWebSocket('**/*', socket => page.gate.attach(socket));
        await page.goto(`${origin}/#workspace=${workspace}${suffix}`);
        await ready(page);
        return page;
      }
      try { return await bounded('open', pages, () => open(ctx, connect)); }
      catch (err) { await close(); throw err; }
    },
    act: (app, action) => bounded(JSON.stringify(action), pages, () => act(app, action)),
    close,
  });
}

export async function serve(tests) {
  try { await serveTests(tests); }
  finally { await browser?.close(); }
}
