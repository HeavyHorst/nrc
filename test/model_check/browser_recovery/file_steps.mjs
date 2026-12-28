import { execFileSync } from "node:child_process";
import assert from "node:assert/strict";

// Observe the array consumed by the real .some predicate and its return
// value. The final page alone need not contain every cached incident edge.
export async function instrumentLookup(route) {
  const response = await route.fetch();
  const source = await response.text();
  const lookup = "window.NRCEdges.getEdgesForEntity(room, sourceType, sourceId)";
  const decision = `const existing = ${lookup}.some(`;
  const branch = "if (existing) return done(null);";
  for (const anchor of [decision, branch]) assert.equal(source.split(anchor).length, 2, anchor);
  const body = source.replace(decision, `const scoped = ${lookup}; const existing = scoped.some(`)
    .replace(branch, `window.recordLookup(detail, sourceType, sourceId, fileId, scoped, existing); ${branch}`);
  await route.fulfill({ response, body });
}

// Cut 5 has one writer at a time. Hold each success callback until the
// independent read transaction finishes, before the next request can run.
export async function observeFile(page, workspace, uploads, reopened) {
  await page.exposeFunction("fileStore", () => JSON.parse(execFileSync("python3", ["-c", `
import glob, json, os, sqlite3, sys
scope = (sys.argv[1].encode(),)
root, = glob.glob(os.path.join(os.environ['TMPDIR'], 'nrc-customers-*', 'data'))
for path in glob.glob(root+'/sharded-*/shard_*/workspace.sqlite3'):
    db = sqlite3.connect('file:'+path+'?mode=ro', uri=True)
    db.execute('BEGIN')
    def rows(sql):
        return db.execute(sql+' WHERE workspace=?', scope).fetchall()
    assets = rows('SELECT hex(id),asset_type FROM assets')
    if assets:
        # Exclude the company setup receipt, not the edge with the same numeric ID.
        company, = [entity for entity, kind in assets if kind == 8]
        receipts = rows('SELECT lower(hex(operation_id)),opcode,hex(result) FROM operation_receipts')
        print(json.dumps(dict(assets=assets,
            attachments=rows('SELECT hex(asset_id),CAST(file_id AS TEXT) FROM asset_attachments'),
            edges=rows('SELECT hex(id),source_type,hex(source_id),target_type,hex(target_id),relation FROM edges'),
            receipts=[r for r in receipts if r[1:] != (30,company)])))
        break
else:
    raise ValueError('missing fixture workspace')`, workspace], { encoding: "utf8" })));
  await page.exposeFunction("uploadCount", () => uploads.length);
  await page.evaluate(reopened => {
    window.changes = [];
    function sample(op, fields = {}) {
      const entries = journal();
      const slot = entries.length ? JSON.parse(entries[0][1]) : null;
      changes.push({ op, count: entries.length, stored: slot && [slot.create, slot.link, slot.attachment.fileId], ...fields });
    }
    if (reopened) {
      sample("reopened");
      const read = NRCRecovery.read;
      NRCRecovery.read = name => {
        const record = read(name);
        if (record?.link) {
          sample("restore", { keys: [record.create, record.link] });
          NRCRecovery.read = read;
        }
        return record;
      };
    } else {
      const upload = window.uploadFile;
      window.uploadFile = async (...args) => {
        const attachment = await upload(...args);
        sample("upload", { workspace: currentWorkspaceId, uploads: await uploadCount(), fileId: attachment.fileId, size: Number(attachment.size) });
        return attachment;
      };
    }
    for (const method of ["setItem", "removeItem"]) {
      const original = Storage.prototype[method];
      Storage.prototype[method] = function (name, ...args) {
        const result = original.call(this, name, ...args);
        if (this === localStorage && name.startsWith("nrc:pending:v1:")) sample(method);
        return result;
      };
    }
    const send = ws.send.bind(ws);
    ws.send = packet => {
      send(packet);
      if (!(packet instanceof ArrayBuffer) || packet.byteLength < 20) return;
      const view = new DataView(packet);
      if (view.getUint16(0) !== 81) return;
      const opcode = view.getUint16(18);
      if (opcode === 30 || opcode === 40) sample("send", { opcode, key: [...new Uint8Array(packet, 2, 16)],
        correlation: view.getUint32(packet.byteLength - 4), held: packet.byteLength === window.held?.length });
    };
    for (const [api, method, index] of [[NRCAssets, "sendCreateAsset", 7], [NRCEdges, "sendCreateEdge", 6]]) {
      const original = api[method];
      api[method] = (...args) => {
        const options = args[index];
        args[index] = { ...options, onSuccess: async detail => {
          sample("success", { correlation: detail.correlationId, replay: !!detail.replayed,
            entity: String(detail.asset?.assetId ?? detail.edge?.edgeId), db: await fileStore() });
          options.onSuccess(detail);
        } };
        return original(...args);
      };
    }
    window.recordLookup = (detail, type, source, target, scoped, existing) => {
      sample("lookup", { source: String(source), type, target: String(target), existing,
        page: { type: detail.targetType, source: String(detail.targetId), more: detail.hasMore,
          edges: detail.edges.map(edge => String(edge.edgeId)) },
        scoped: scoped.map(e => [e.sourceType, String(e.sourceId), e.targetType, String(e.targetId), e.relation]) });
    };
    window.lateSuccess = async (bytes, data) => {
      const { edge, correlationId, opcode } = NRCFrames.decodeServerFrame(new DataView(data));
      sample("late", { key: bytes.slice(2, 18), correlation: correlationId, opcode,
        entity: String(edge.edgeId), db: await fileStore() });
    };
  }, reopened);
}
