import { randomBytes } from 'node:crypto';
import { get } from 'node:http';
import { choice, expect } from '@anomaly/tear/host';
import { browserHost, Opcode, ready, serve } from './fixture.mjs';

// Browsers hide the HTTP status of a failed WebSocket upgrade. Use the same
// local proxy here so a network failure can never count as a refusal.
function upgrade(workspace, scope) {
  return new Promise((resolve, reject) => {
    const request = get({ host: '127.0.0.1', port: process.env.NRC_TEAR_PORT, path: `/${workspace}`,
      agent: false, headers: {
        Connection: 'Upgrade', Upgrade: 'websocket', 'Sec-WebSocket-Version': '13',
        'Sec-WebSocket-Key': randomBytes(16).toString('base64'),
        'x-nrc-test-user': 'probe', 'x-nrc-test-scope': scope,
      } });
    request.on('error', reject);
    request.setTimeout(3000, () => request.destroy(Error('Upgrade timed out')));
    request.on('response', response => { response.resume(); resolve(response.statusCode); });
    request.on('upgrade', (response, socket) => { socket.destroy(); resolve(response.statusCode); });
  });
}

async function reconnect(page) {
  const generation = page.gate.generation;
  await page.evaluate(() => ws.close(1000));
  await page.waitForFunction(() => !serverReady && ws.readyState === WebSocket.CLOSED);
  await page.evaluate(() => connectWebSocket());
  await ready(page);
  expect(page.gate.generation, 'new session').toEqual(generation + 1);
}

function task(page, id, title) {
  return page.evaluate(({ id, title }) => new Promise(resolve => {
    const options = {
      onSuccess: ({ task }) => resolve({ title: task.title, body: task.description }),
      onError: error => resolve({ error: error.message }),
    };
    if (title) sendUpdateTask(0n, id, title, 'private body', 0, '', 128, 0, '', 0n, 0n, [], '', options);
    else sendGetTask(0n, id, options);
  }), { id, title });
}

const workspaces = browserHost({
  async open(ctx, connect) {
    // Same identity, different workspace. The second workspace stays empty:
    // numeric record IDs are workspace-local and may otherwise collide.
    const [owner, other] = await Promise.all([connect('alice'), connect('alice', '-other')]);
    const workspace = await owner.evaluate(() => currentWorkspaceId);
    const id = await owner.evaluate(() => new Promise((resolve, reject) => {
      sendCreateTask(0n, 'private-0', 'private body', 128, 0, '', 0n, [], 0, 0, '', {
        onSuccess: ({ task }) => resolve(task.id), onError: reject,
      });
    }));
    const statuses = [];
    for (const scope of ['matching', 'missing', 'foreign']) statuses.push(await upgrade(workspace, scope));
    expect(statuses, 'workspace-bound upgrades').toEqual([101, 401, 401]);
    return { owner, other, id, workspace };
  },
  async act({ owner, other, id, workspace }, { op, title }) {
    if (op === 'reconnect') await reconnect(other);
    if (op === 'edit') await task(owner, id, title);
    if (op === 'foreign' || op === 'missing') expect(await upgrade(workspace, op), 'upgrade rejected').toEqual(401);
    const denied = await task(other, id, op === 'write' ? 'wrong workspace' : null);
    const cached = await other.evaluate(() => roomTasks.get(0n)?.size ?? 0);
    return { denied, cached, actual: await task(owner, id) };
  },
});

// Observe raw deliveries as well as the rendered client's DM membership. A
// client dropping a frame after receiving it would still be a privacy failure.
async function observe(page) {
  await page.evaluate(() => {
    window.deliveries = [];
    ws.addEventListener('message', ({ data }) => {
      const view = new DataView(data);
      if (view.getUint16(0) === Opcode.S_NewMessage) {
        const { convId, content, authorUsername } = NRCFrames.decodeServerFrame(view);
        deliveries.push({ convId, content, authorUsername });
      }
    });
    window.exchange = (packet, correlationId) => new Promise(resolve => {
      function listen({ data }) {
        const view = new DataView(data);
        if (![Opcode.S_DMList, Opcode.S_DMError, Opcode.S_AckSendMessage, Opcode.S_ErrorResponse,
          Opcode.S_DMLeft, Opcode.S_SubscriptionReady].includes(view.getUint16(0))) return;
        const frame = view.getUint16(0) === Opcode.S_SubscriptionReady
          ? NRCRetainedMessages.parseSubscriptionReady(view) : NRCFrames.decodeServerFrame(view);
        if ((frame.correlationId ?? frame.clientReqId) !== correlationId) return;
        ws.removeEventListener('message', listen);
        resolve(frame);
      }
      ws.addEventListener('message', listen);
      ws.send(packet);
    });
  });
}

const dms = browserHost({
  async open(ctx, connect) {
    const pages = await Promise.all(['alice', 'bob', 'carol'].map(user => connect(user)));
    await Promise.all(pages.map(observe));
    expect(await Promise.all(pages.map(p => p.evaluate(() => myNickname))), 'fixture identities')
      .toEqual(['alice', 'bob', 'carol']);
    await pages[0].evaluate(() => ws.send(NRCChatWire.encodeStartDM('bob', getRpcCorrelationId())));
    await Promise.all(pages.slice(0, 2).map(p => p.waitForFunction(() => activeDMs.size === 1)));
    const id = await pages[0].evaluate(() => activeDMs.keys().next().value);
    return { pages, id };
  },
  async act({ pages, id }, { op, sender, text }) {
    const outsider = pages[2];
    if (op === 'reconnect') {
      await reconnect(outsider);
      await observe(outsider);
    }
    const denial = await outsider.evaluate(async ({ id, op }) => {
      const cid = getRpcCorrelationId();
      const packet = op === 'leave' ? NRCChatWire.encodeLeaveDM(id, cid)
        : op === 'send' ? NRCChatWire.encodeLegacyMessage(id, cid, ContentType.PlainText, new TextEncoder().encode('denied'))
        : NRCRetainedMessages.encodeSubscribe(Opcode.C_SubscribeConvsV2, [id], cid);
      const reply = await exchange(packet, cid);
      return [reply.opcode, reply.originOpcode ?? null, reply.errorMsg ?? reply.message ?? null];
    }, { id, op });
    const receiver = pages[1 - sender];
    const ack = await pages[sender].evaluate(async ({ id, text }) => {
      const cid = getRpcCorrelationId();
      const packet = NRCChatWire.encodeLegacyMessage(id, cid, ContentType.PlainText, new TextEncoder().encode(text));
      return (await exchange(packet, cid)).opcode;
    }, { id, text });
    await receiver.waitForFunction(text => deliveries.some(d => d.content === text), text);
    // A correlated list reply on each socket fences the preceding broadcast.
    const observed = await Promise.all(pages.map(page => page.evaluate(async id => {
      const cid = getRpcCorrelationId();
      const list = await exchange(NRCChatWire.encodeListDMs(cid), cid);
      return {
        partners: list.entries.map(entry => [entry.convId === id, entry.username]),
        cached: activeDMs.has(id),
        messages: deliveries.splice(0).map(d => [d.convId === id, d.authorUsername, d.content]),
      };
    }, id)));
    return { denial, ack, observed };
  },
});

await serve([{
  kind: 'tear-test', id: 'workspace-authorization', hosts: { workspaces }, maxSteps: 10,
  state: () => ({ revision: 0 }),
  choices: ({ state }) => ['read', 'write', 'reconnect', 'foreign', 'missing', 'edit'].map(op =>
    choice(op === 'edit' ? { op, title: `private-${state.revision + 1}` } : { op })),
  act(w, action) {
    if (action.op === 'edit') w.state.revision++;
    w.hosts.workspaces.send(action);
  },
  reply({ state }, sent, result) {
    expect(result, 'workspace isolation').toEqual({
      denied: { error: 'Task not found' }, cached: 0,
      actual: { title: `private-${state.revision}`, body: 'private body' },
    });
  },
}, {
  kind: 'tear-test', id: 'dm-privacy', hosts: { dms }, maxSteps: 8,
  state: () => ({ sequence: 0 }),
  choices: ({ state }) => ['subscribe', 'send', 'leave', 'reconnect'].flatMap(op =>
    [0, 1].map(sender => choice({ op, sender, text: `private-${state.sequence + 1}` }))),
  act(w, action) {
    w.state.sequence++;
    w.hosts.dms.send(action);
  },
  reply({ state }, { action: { op, sender } }, result) {
    const members = ['alice', 'bob'];
    const observed = members.map((name, index) => ({
      partners: [[true, members[1 - index]]], cached: true,
      messages: index === sender ? [] : [[true, members[sender], `private-${state.sequence}`]],
    }));
    observed.push({ partners: [], cached: false, messages: [] });
    const denial = op === 'leave' ? [Opcode.S_DMError, null, 'Not in this DM']
      : [Opcode.S_ErrorResponse, op === 'send' ? Opcode.C_SendMessage : Opcode.C_SubscribeConvsV2, 'DM access denied'];
    expect(result, 'only DM members can send and receive').toEqual({ denial, ack: Opcode.S_AckSendMessage, observed });
  },
}]);
