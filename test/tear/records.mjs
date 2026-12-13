import { choice, expect } from '@anomaly/tear/host';
import frames from '../../protocol-js/frames.js';
import { browserHost, Opcode, serve } from './fixture.mjs';

function create(page, type, preview, body = '') {
  return page.evaluate(({ type, preview, body }) => new Promise((resolve, reject) => {
    NRCAssets.sendCreateAsset(0n, NRCAssets.AssetType[type], 0, 0n, JSON.stringify(preview), body, 0,
      { onSuccess: ({ asset }) => resolve(asset.assetId), onError: reject });
  }), { type, preview, body });
}

// Even a cancelled read must reach the browser before checking for a rollback.
// Its RPC promise can settle as soon as the broadcast invalidates the request.
async function holdRead(reader, opcode, late, matches, start) {
  let correlationId;
  const captured = reader.gate.hold((dir, code, bytes) => {
    if (dir !== 'in' || code !== opcode) return false;
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    const frame = code === Opcode.S_TaskSliceList ? frames.decodeTaskSliceList(view) : frames.decodeServerFrame(view);
    if (!matches(frame)) return false;
    correlationId = frame.correlationId;
    return true;
  }, { reorder: late });
  const requested = await start();
  const release = await captured;
  if (requested !== undefined) expect(correlationId, 'held the requested read').toEqual(requested);
  await reader.evaluate(({ opcode, correlationId }) => {
    window.delivered = new Promise(resolve => {
      function listen({ data }) {
        const view = new DataView(data);
        if (view.getUint16(0) !== opcode) return;
        const frame = opcode === Opcode.S_TaskSliceList ? NRCFrames.decodeTaskSliceList(view) : NRCFrames.decodeServerFrame(view);
        if (frame.correlationId !== correlationId) return;
        ws.removeEventListener('message', listen);
        resolve();
      }
      ws.addEventListener('message', listen);
    });
  }, { opcode, correlationId });
  return async () => {
    release();
    await reader.evaluate(() => delivered);
  };
}

const notes = browserHost({
  async open(ctx, connect) {
    const writer = await connect('writer');
    const id = await create(writer, 'Note', { title: 'Plan 0' }, 'Body 0');
    const reader = await connect('reader');
    await reader.evaluate(() => showNotesView());
    await reader.locator(`.note-card[data-note-id="${id}"] .note-id`).click();
    await reader.locator('#notePreviewBody').filter({ hasText: 'Body 0' }).waitFor();
    await reader.locator('#notesSearch').fill('Plan');
    return { writer, reader, id };
  },
  async act({ writer, reader, id }, { read, late, revision, remove }) {
    const code = read === 'page' ? Opcode.S_AssetListPage : Opcode.S_AssetFull;
    const matches = frame => read === 'page' ? frame.assets.some(a => a.assetId === id) : frame.asset.assetId === id;
    const deliver = await holdRead(reader, code, late, matches, () => reader.evaluate(({ id, read, remove }) => {
      window.noteMutation = new Promise(resolve => {
        function listen({ data }) {
          const view = new DataView(data);
          if (view.getUint16(0) !== (remove ? Opcode.S_AssetDeleted : Opcode.S_AssetUpdated)) return;
          const frame = NRCFrames.decodeServerFrame(view);
          if ((frame.assetId ?? frame.asset.assetId) !== id) return;
          ws.removeEventListener('message', listen);
          resolve();
        }
        ws.addEventListener('message', listen);
      });
      if (read === 'full') return NRCAssets.sendGetAsset(0n, id);
      fetchNotesPage(0n, { reset: true });
      return getNotesPaginationState(0n).requestId;
    }, { id, read, remove }));
    if (!late) await deliver();
    await writer.evaluate(({ id, revision, remove }) => new Promise((resolve, reject) => {
      const options = { onSuccess: () => resolve(), onError: reject };
      if (remove) NRCAssets.sendDeleteAsset(0n, id, options);
      else NRCAssets.sendUpdateAsset(0n, id, JSON.stringify({ title: `Plan ${revision}` }),
        `Body ${revision}`, NRCAssets.AssetType.Note, 0, options);
    }), { id, revision, remove });
    await reader.evaluate(() => noteMutation);
    if (late) await deliver();
    return reader.evaluate(id => {
      const note = NRCAssets.roomAssets.get(0n)?.get(id);
      const row = document.querySelector(`.note-card[data-note-id="${id}"] .note-title`);
      return {
        cache: note ? [JSON.parse(note.preview).title, note.payload] : null,
        row: row?.textContent.trim() ?? null,
        detail: document.querySelector('#notePreviewBody')?.textContent.trim() ?? null,
      };
    }, id);
  },
});

const slices = browserHost({
  async open(ctx, connect) {
    const writer = await connect('writer');
    const note = await create(writer, 'Note', { title: 'Shared' }, 'Member');
    const ids = [];
    for (const owner of ['alice', 'bob']) ids.push(await create(writer, 'Slice', {
      version: 1, name: 'Release', owner, outcome: '', closed: false, closed_at: 0, closed_by: '',
    }));
    const reader = await connect('reader');
    expect(await reader.evaluate(() => NRCSlices.requestList({ force: true })), 'initial register').toEqual(true);
    return { writer, reader, note, ids, edges: [null, null] };
  },
  async act({ writer, reader, note, ids, edges }, { slot, late }) {
    const matches = frame => ids.every(id => frame.slices.some(row => row.sliceId === id));
    const deliver = await holdRead(reader, Opcode.S_TaskSliceList, late, matches, () => reader.evaluate(() => {
      window.registerRead = NRCSlices.requestList({ force: true });
    }));
    if (!late) await deliver();
    await reader.evaluate(() => {
      window.refreshed = new Promise(resolve => document.addEventListener('nrc:slices-changed', () => resolve(), { once: true }));
    });
    edges[slot] = await writer.evaluate(({ note, slice, edge }) => new Promise((resolve, reject) => {
      const { TargetType, RelationType } = NRCEdges;
      if (edge !== null) NRCEdges.sendDeleteEdge(0n, edge, { onSuccess: () => resolve(null), onError: reject });
      else NRCEdges.sendCreateEdge(0n, TargetType.Asset, note, TargetType.Asset, slice, RelationType.MemberOf,
        { onSuccess: ({ edge }) => resolve(edge.edgeId), onError: reject });
    }), { note, slice: ids[slot], edge: edges[slot] });
    await reader.evaluate(() => refreshed);
    if (late) await deliver();
    return reader.evaluate(async ({ ids, note }) => {
      const state = NRCSlices.getState();
      return {
        accepted: await registerRead, total: state.total,
        counts: ids.map(id => state.slices.find(row => row.sliceId === id)?.notes),
        links: ids.map(id => NRCSlices.memberRefs(id).filter(ref => ref.id === note && ref.type === NRCEdges.TargetType.Asset).length),
      };
    }, { ids, note });
  },
});

await serve([{
  kind: 'tear-test', id: 'note-revisions', bug: 'deleted-preview', hosts: { notes }, maxSteps: 6,
  state: () => ({ revision: 0, removed: false }),
  choices({ state }) {
    if (state.removed) return [];
    const revision = state.revision + 1;
    return [false, true].flatMap(late => [
      choice({ read: 'page', late, revision, remove: false }),
      choice({ read: 'full', late, revision, remove: false }),
      choice({ read: 'page', late, revision, remove: true }),
      choice({ read: 'full', late, revision, remove: true }),
    ]);
  },
  act(w, action) {
    w.state.revision++;
    w.state.removed = action.remove;
    w.hosts.notes.send(action);
  },
  reply({ state }, sent, result) {
    const row = `Plan ${state.revision}`, detail = `Body ${state.revision}`;
    expect(result, 'note cache, list and open preview').toEqual(state.removed
      ? { cache: null, row: null, detail: null } : { cache: [row, detail], row, detail });
  },
}, {
  kind: 'tear-test', id: 'slice-membership', bug: 'reversed-member', hosts: { slices }, maxSteps: 8,
  state: () => ({ counts: [0, 0] }),
  choices: () => [0, 1].flatMap(slot => [false, true].map(late => choice({ slot, late }))),
  act(w, action) {
    const { slot } = action;
    w.state.counts[slot] = 1 - w.state.counts[slot];
    w.hosts.slices.send(action);
  },
  reply({ state }, { action }, result) {
    expect(result, 'membership by slice ID').toEqual({
      accepted: !action.late, total: 2, counts: state.counts, links: state.counts,
    });
  },
}]);
