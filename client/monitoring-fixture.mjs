// Disposable browser fixture. It replaces transport only; production renders/actions run unchanged.
export function installMonitoringFixture() {
  window.monitorFixture = { old: false, fail: false, empty: false, actions: [], requests: [], incidentRequests: [], pendingStatus: [], pendingHistory: [], pendingRegister: [], historyRequests: [], inspectorRequests: [] };
  const f = window.monitorFixture;
  const now = BigInt(Date.now()) * 1000000n, rev = String(now - 3456000000000000n);
  const config = { version: 1, name: 'Marketplace / API', enabled: true, interval_ns: 60000000000, failures: 5, recoveries: 5, missing: 5, webhooks: ['42'] };
  f.config = config;
  const definition = { kind: 'http', url: 'https://marketplace.example/health', conditions: [{ field: 'status', op: '==', value: 200 }, { field: 'json', path: '/healthy', op: '==', value: true }] };
  f.definition = definition;
  const incident = { version: 1, status: 'firing', monitor_id: '12', instance_id: '31', opened_at: String(now - 300000000000n), closed_at: '', acknowledged_by: '', acknowledged_at: '', assigned_to: '' };
  let incidentRevision = BigInt(rev);
  const asset = id => {
    if (id !== '51' && id !== '52') return { assetId: BigInt(id), assetType: 15, updatedAt: BigInt(f.assetRevision || rev), preview: JSON.stringify(config), payload: f.rawDefinition ?? JSON.stringify(definition) };
    const payload = id === '51' ? f.incidentIdentity ?? '{"instance":"cluster01c:9100","mountpoint":"/"}' : '{"target":"default"}';
    const name = id === '51' ? 'Storage · Disk usage' : 'Marketplace / API';
    const title = `${name} · ${(id === '51' && f.incidentSuffix) || payload}`;
    const lifecycle = id === '52' ? {
      status: 'recovered',
      opened_at: String(BigInt(Date.parse('2026-11-17T23:28:00Z')) * 1000000n),
      closed_at: String(BigInt(Date.parse('2026-11-18T00:04:00Z')) * 1000000n),
    } : {};
    return { assetId: BigInt(id), assetType: 16, updatedAt: incidentRevision, preview: JSON.stringify({ ...incident, ...lifecycle, title, ...f.incidentOverrides?.[id] }), payload };
  };
  NRCAssets.sendGetAsset = (_room, id, callbacks) => { queueMicrotask(() => callbacks.onSuccess({ asset: asset(String(id)) })); return 1; };
  const assets = new Map([[12n, { ...asset('12'), convId: 0n }]]);
  for (const [assetId, title] of [[81n, 'Storage architecture'], [82n, 'Troubleshooting disk usage']]) {
    assets.set(assetId, { convId: 0n, assetId, assetType: 5, preview: JSON.stringify({ title }), payload: 'Check the affected mountpoint and compare it with the last backup.', createdBy: 'rene', createdAt: now, updatedAt: now, attachments: [] });
  }
  NRCAssets.roomAssets.set(0n, assets);
  NRCAssets.sendListAssetsPaged = (_room, type, _full, _limit, _time, _cursor, callbacks) => {
    queueMicrotask(() => callbacks.onSuccess({ hasMore: false, totalCount: 2 })); return 1;
  };
  f.edges = [{ id: 91n, source: 81n, target: 12n, relation: 2 }];
  function writeEdge(view, offset, edge) {
    view.setBigUint64(offset, edge.id);
    view.setUint16(offset + 16, 1); view.setBigUint64(offset + 18, edge.source);
    view.setUint16(offset + 26, 1); view.setBigUint64(offset + 28, edge.target);
    view.setUint16(offset + 36, edge.relation);
  }
  NRCAssets.requestAllAssets = async (_room, _type, { fullContent } = {}) => ({ assets: f.empty ? [] : ['51', '52'].map(id => {
    const record = asset(id);
    return fullContent ? record : { ...record, payload: null };
  }) });
  serverReady = true; currentWorkspaceId = 'fixture';
  ws = { readyState: WebSocket.OPEN, send(buffer) {
    if (new DataView(buffer).getUint16(0) === Opcode.C_Operation) buffer = buffer.slice(18);
    const v = new DataView(buffer), op = v.getUint16(0);
    if (op === 54 || op === 40 || op === 41) {
      const correlation = v.getUint32(v.byteLength - 4);
      let response;
      if (op === 54) {
        const id = v.getBigUint64(12), edges = f.edges.filter(e => e.source === id || e.target === id);
        response = new DataView(new ArrayBuffer(39 + 48 * edges.length));
        response.setUint16(0, 162); response.setUint16(10, 1); response.setBigUint64(12, id);
        response.setUint32(29, edges.length); response.setUint16(33, edges.length); response.setUint32(35, correlation);
        edges.forEach((edge, i) => writeEdge(response, 39 + i * 48, edge));
      } else if (op === 40) {
        const edge = { id: 92n, source: v.getBigUint64(12), target: v.getBigUint64(22), relation: v.getUint16(30) };
        f.edges.push(edge);
        response = new DataView(new ArrayBuffer(54));
        response.setUint16(0, 150); writeEdge(response, 2, edge); response.setUint32(50, correlation);
      } else {
        f.edges = f.edges.filter(e => e.id !== v.getBigUint64(10));
        response = new DataView(buffer.slice(0)); response.setUint16(0, 151);
      }
      queueMicrotask(() => handleBinaryMessage(response.buffer)); return;
    }
    if (op === 79) {
      const opened = v.getBigInt64(6), cursor = v.getBigUint64(14), limit = v.getUint8(22);
      const priority = v.getUint8(23);
      const rank = a => Number(JSON.parse(a.preview).status === 'firing');
      f.incidentRequests.push({ opened: String(opened), cursor: String(cursor), limit, priority });
      const assets = f.empty ? [] : f.incidentRows || ['51', '52'].map(asset);
      const matching = assets.filter(a => {
        const at = BigInt(JSON.parse(a.preview).opened_at);
        return !cursor || rank(a) < priority || rank(a) === priority && (at < opened || at === opened && a.assetId < cursor);
      }).sort((a, b) => {
        const at = BigInt(JSON.parse(a.preview).opened_at), bt = BigInt(JSON.parse(b.preview).opened_at);
        return rank(b) - rank(a) || (at > bt ? -1 : at < bt ? 1 : a.assetId > b.assetId ? -1 : a.assetId < b.assetId ? 1 : 0);
      });
      const selected = matching.slice(0, limit), last = selected.at(-1);
      const page = { version: 1, cursor_priority: last ? rank(last) : priority, cursor_id: String(last?.assetId || cursor), cursor_opened_at: last ? JSON.parse(last.preview).opened_at : String(opened), has_more: matching.length > limit,
        rows: selected.map(a => ({ id: String(a.assetId), preview: a.preview, payload: a.payload })) };
      const body = new TextEncoder().encode(JSON.stringify(page)), response = new DataView(new ArrayBuffer(6 + body.length));
      response.setUint16(0, 184); response.setUint32(2, v.getUint32(2)); new Uint8Array(response.buffer, 6).set(body);
      queueMicrotask(() => handleBinaryMessage(response.buffer)); return;
    }
    if (op !== 73 && op !== 70) return;
    const correlation = v.getUint32(2);
    const statusSequence = f.statusSequence || '17';
    f.requests.push({ op, id: String(v.getBigUint64(6)), cursor: op === 73 ? String(v.getBigUint64(14)) : '', retired: op === 73 && v.getUint8(32) === 1 });
    queueMicrotask(() => {
      if (op === 70) {
        if (v.getBigUint64(14) !== incidentRevision) throw new Error('Wrong revision in incident action');
        const action = v.getUint8(22), assignee = new TextDecoder().decode(new Uint8Array(buffer, 25));
        f.actions.push({ action, assignee });
        if (action === 0) { incident.acknowledged_by = 'rene'; incident.acknowledged_at = String(now); }
        else incident.assigned_to = assignee;
        incidentRevision++;
        const receipt = new DataView(new ArrayBuffer(23)); receipt.setUint16(0, 176); receipt.setUint32(2, correlation); receipt.setBigUint64(6, 51n); receipt.setBigUint64(14, incidentRevision);
        handleBinaryMessage(receipt.buffer); return;
      }
      const monitor = v.getBigUint64(6), cursor = v.getBigUint64(14);
      const base = { revision: f.statusRevision || rev, sequence: statusSequence, evaluated_at: String(now), seen_at: String(now), counts: [1, 0, 0, 0, 0, 0, 0, 0, 0], status: 'firing' };
      const row = monitor === 0n ? { ...base, id: cursor ? '13' : '12', monitor_id: cursor ? '13' : '12', name: cursor ? 'Backup / Storage' : config.name } :
        { ...base, id: '31', monitor_id: String(monitor), identity: f.identity || '{"target":"default"}', failures: f.failures ?? 5, recoveries: f.recoveries ?? 0, value: f.value === undefined ? 0 : f.value, incident_id: '51' };
      if (monitor === 0n && cursor) { row.status = f.secondState || 'healthy'; row.counts = [0, 0, 0, 0, 0, 0, row.status === 'healthy' ? 2 : 0, row.status === 'paused' ? 2 : 0, 0]; }
      const page = { version: 1, monitor_id: String(monitor), at: String(now), cursor_id: row.id, cursor_rank: 0, has_more: !f.empty && monitor === 0n && !cursor, rows: f.empty ? [] : [row] };
      if (monitor !== 0n && !f.legacyStatus) page.config_revision = f.pageRevision || f.assetRevision || rev;
      if (monitor === 0n && f.overviewIDs) {
        const start = cursor ? f.overviewIDs.indexOf(String(cursor)) + 1 : 0;
        page.rows = f.overviewIDs.slice(start, start + 16).map(id => ({ ...row, id, monitor_id: id, name: `Monitor ${id}`, status: id === f.firingID ? 'firing' : 'healthy', counts: Array.from({ length: 9 }, (_, i) => Number(i === (id === f.firingID ? 0 : 6))) }));
        page.cursor_id = page.rows.at(-1)?.id || '0'; page.has_more = start + 16 < f.overviewIDs.length;
        if (!cursor && f.overviewAfterFirst) { f.overviewIDs = f.overviewAfterFirst; delete f.overviewAfterFirst; }
      }
      if (monitor !== 0n && f.instancePages) {
        row.id = cursor ? '42' : '41';
        row.identity = f.instanceLabels?.[cursor ? 1 : 0] ?? `${v.getUint8(32) ? 'included' : 'active'}-${cursor ? 'next' : 'first'}`;
        page.cursor_id = row.id;
        page.has_more = !cursor;
      }
      if (monitor === 0n && v.byteLength > 33) {
        const state = v.getUint8(33), search = new TextDecoder().decode(new Uint8Array(buffer, 34)).toLowerCase();
        f.requests.at(-1).search = search; f.requests.at(-1).state = state;
        if (search || state) {
          const second = f.secondState || 'healthy';
          const all = f.overviewIDs ? f.overviewIDs.map(id => ({ ...base, id, monitor_id: id, name: `Monitor ${id}`, status: id === f.firingID ? 'firing' : 'healthy' })) : [
            { ...base, id: '12', monitor_id: '12', name: config.name },
            { ...base, id: '13', monitor_id: '13', name: 'Backup / Storage', status: second, counts: [0, 0, 0, 0, 0, 0, second === 'healthy' ? 2 : 0, second === 'paused' ? 2 : 0, 0] },
          ];
          const matching = f.empty ? [] : all.filter(r => (!search || r.name.toLowerCase().includes(search) || r.id === search.replace(/^#/, '')) && (!state || state === 1 && !['healthy', 'paused'].includes(r.status) || state === 2 && r.status === 'healthy' || state === 3 && r.status === 'paused'));
          const start = cursor ? matching.findIndex(r => r.id === String(cursor)) + 1 : 0;
          page.rows = matching.slice(start, start + 16); page.has_more = start + 16 < matching.length; page.cursor_id = page.rows.at(-1)?.id || '0';
        }
      }
      const body = new TextEncoder().encode(JSON.stringify(page)), response = new DataView(new ArrayBuffer(6 + body.length));
      response.setUint16(0, 179); response.setUint32(2, correlation); new Uint8Array(response.buffer, 6).set(body);
      const deliver = () => handleBinaryMessage(response.buffer);
      if (monitor !== 0n && f.deferInstances || monitor === 0n && f.deferOverview) f.pendingStatus.push(deliver);
      else deliver();
    });
  } };
  const nativeFetch = window.fetch;
  window.fetch = async (input, options) => {
    const url = new URL(input, location.href);
    if (!url.pathname.startsWith('/monitoring/history/')) return nativeFetch(input, options);
    if (options.headers['X-NRC-Workspace'] !== (f.workspace || 'fixture') || url.searchParams.has('workspace')) throw new Error('Invalid history workspace');
    if (f.fail) return new Response('busy', { status: 503 });
    const kind = url.pathname.split('/').at(-1);
    if (kind === 'uptime' && url.searchParams.get('resolution') === '1h') {
      f.historyRequests.push(url.href);
      const id = url.pathname.split('/').at(-2), from = Date.parse(url.searchParams.get('from'));
      if (from % 3600000 || ![1, 7, 30].includes((Date.parse(url.searchParams.get('to')) - from) / 86400000) || url.searchParams.has('acceptance')) throw new Error('Invalid overview range');
      const rows = [];
      for (let i = f.registerMode === 'paused' ? 0 : 1; i < 24; i++) {
        for (const identity of ['host-a', 'host-b']) {
          let healthy = 3600, failing = 0, unknown = 0, paused = 0;
          if (i === 1) { healthy = 0; unknown = 3600; }
          if (i === 2 || f.registerMode === 'paused') { healthy = 0; unknown = 0; paused = 3600; }
          if (i === 3 && identity === 'host-a' && !f.registerMode) { healthy = 2700; failing = 900; }
          if (i === 4 && identity === 'host-a' && !f.registerMode) { healthy = 1800; unknown = 1800; }
          rows.push({ bucket_ns: String(BigInt(from + i * 3600000) * 1000000n), revision: rev, identity, healthy_ns: String(healthy * 1e9), failing_ns: String(failing * 1e9), unknown_ns: String(unknown * 1e9), paused_ns: String(paused * 1e9) });
        }
      }
      rows.push({ ...rows[0], revision: '1', identity: 'old-host', healthy_ns: '3600000000000', unknown_ns: '0' });
      const custom = f.registerRows?.map(r => ({ bucket_ns: String(BigInt(from + r.hour * 3600000) * 1000000n), revision: r.old ? rev : f.statusRevision || rev, identity: r.identity, healthy_ns: String((r.healthy || 0) * 1e9), failing_ns: String((r.failing || 0) * 1e9), unknown_ns: String((r.unknown || 0) * 1e9), paused_ns: String((r.paused || 0) * 1e9) }));
      const ids = url.searchParams.get('ids')?.split(',');
      const response = f.registerMode === 'limit' || (f.splitBatch && ids?.length > 1) ? new Response('too large', { status: 422 }) : Response.json(ids ? {
        version: 1, workspace: 'fixture', monitor_id: 'batch', monitor_ids: ids,
        results: ids.map(monitor_id => ({ monitor_id, status: 200, rows: monitor_id === '13' || f.registerMode === 'empty' ? [] : custom || rows })), pending_rollup_hours_global: f.pendingRollups ?? '1',
      } : { version: 1, workspace: 'fixture', monitor_id: id, rows: id === '13' || f.registerMode === 'empty' ? [] : custom || rows, pending_rollup_hours_global: f.pendingRollups ?? '1' });
      if (f.deferRegister) return new Promise(resolve => f.pendingRegister.push(() => resolve(response)));
      return response;
    }
    const base = { run_id: 'attempt-17', revision: f.old ? '1' : rev, sequence: f.sequence || '17', observed_at_ns: String(now), acceptance: f.unknown ? 'unknown' : 'confirmed' };
    if (kind !== 'inspector') throw new Error('Inspector must use the bundled endpoint');
    const chart = definition.kind.startsWith('victoria');
    if (url.search.length - 1 > 8192) return new Response('query too long', { status: 400 });
    if (url.searchParams.get('view') !== (f.expectFullHistory ? null : chart ? 'chart' : 'checks')) throw new Error('Wrong Inspector view');
    if (!f.expectFullHistory && !chart && (url.searchParams.get('revision') !== (f.assetRevision || rev) || url.searchParams.get('sequence') !== (f.statusSequence || '17'))) throw new Error('Wrong current evaluation');
    f.inspectorRequests.push(url.href);
    const rowsFor = kind => f.empty ? [] : kind === 'runs' ? f.runRows?.map(r => ({ ...base, ...r })) || [{ ...base, duration_ns: '125000000', diagnostics: { version: 1, conditions: [
      { index: 0, state: 'fail', actual_type: 'number', actual: '503', expected_number: '200' },
      { index: 1, state: 'pass', actual_type: 'boolean', actual: 'true' },
    ] } }] : kind === 'samples' ? f.sampleRows?.map(({ ago, ...r }) => ({ ...base, observed_at_ns: String(BigInt(Date.parse(url.searchParams.get('to')) - ago * 1000) * 1000000n), identity: url.searchParams.get('identity'), ...r, ...(r.condition == null ? {} : { condition: String(r.condition) }) })) || [{ ...base, identity: '{"target":"default"}', condition: '1', value: 0 }] : f.uptimeRows?.map(r => ({ revision: rev, ...r })) || [
      { revision: rev, healthy_ns: '600000000000', failing_ns: '300000000000', unknown_ns: '300000000000', paused_ns: '0' },
      { revision: '1', healthy_ns: '600000000000', failing_ns: '0', unknown_ns: '0', paused_ns: '0' },
    ];
    const sections = Object.fromEntries(['runs', 'samples', 'uptime'].map(key => {
      const to = key === 'uptime' ? Math.floor(Date.parse(url.searchParams.get('to')) / 300000) * 300000 : Date.parse(url.searchParams.get('to'));
      const from = key === 'uptime' ? to - 86400000 : Date.parse(url.searchParams.get('from'));
      return [key, { status: f.sectionLimit === key ? 422 : 200, rows: f.sectionLimit === key ? [] : rowsFor(key), from: new Date(from).toISOString(), to: new Date(to).toISOString(), pending_rollup_hours_global: f.rollups ?? '1' }];
    }));
    const response = Response.json({ version: 1, workspace: f.workspace || 'fixture', monitor_id: url.pathname.split('/').at(-2), kind, identity: url.searchParams.get('identity'), sections, dropped_process_total: f.drops ?? '2' });
    if (f.deferHistoryKind === kind) return new Promise(resolve => f.pendingHistory.push(() => resolve(response)));
    return response;
  };
  const historyFetch = window.fetch;
  Object.assign(f, { activeHistory: 0, maxActiveHistory: 0, rejectedHistory: 0, admittedHistory: [] });
  window.fetch = async (input, options) => {
    if (!f.enforceAdmission || !new URL(input, location.href).pathname.startsWith('/monitoring/history/')) return historyFetch(input, options);
    if (f.activeHistory === 2) { f.rejectedHistory++; return new Response('history busy', { status: 503 }); }
    f.activeHistory++;
    f.maxActiveHistory = Math.max(f.maxActiveHistory, f.activeHistory);
    f.admittedHistory.push(String(input));
    try { return await historyFetch(input, options); }
    finally { f.activeHistory--; }
  };
}
