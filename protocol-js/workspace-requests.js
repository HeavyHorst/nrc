// Workspace request codecs. Each encoder returns a complete, independently owned frame.
(function (root, factory) {
  if (typeof module === 'object' && module.exports) module.exports = factory(require('./opcodes.js'));
  else root.NRCWorkspaceRequests = factory(root.NRCOpcodes);
})(typeof window !== 'undefined' ? window : globalThis, function (op) {
  'use strict';
  function encodeHistory(kind, entityId, before, limit, correlationId) {
    const view = new DataView(new ArrayBuffer(33));
    view.setUint16(0, op.C_ListHistory); // Bytes 2..9 are the canonical workspace scope.
    view.setUint8(10, kind); view.setBigUint64(11, BigInt(entityId));
    view.setBigUint64(19, BigInt(before)); view.setUint16(27, limit); view.setUint32(29, correlationId);
    return view.buffer;
  }
  function encodeOverview(correlationId) {
    const view = new DataView(new ArrayBuffer(14));
    view.setUint16(0, op.C_GetWorkspaceOverview); view.setUint32(10, correlationId);
    return view.buffer;
  }
  function encodeCalendar(range, person, projectName, cursor, correlationId) {
    const encoder = new TextEncoder();
    const assignee = encoder.encode(person), project = encoder.encode(projectName);
    const buffer = new ArrayBuffer(54 + assignee.length + project.length), view = new DataView(buffer);
    view.setUint16(0, op.C_QueryCalendar); view.setBigInt64(10, range.start); view.setBigInt64(18, range.end); view.setUint16(26, 100);
    view.setUint8(28, cursor ? 1 : 0); view.setBigInt64(29, cursor?.at ?? 0n);
    view.setUint8(37, cursor?.kind ?? 0); view.setBigUint64(38, cursor?.id ?? 0n);
    let offset = 46;
    for (const bytes of [assignee, project]) {
      view.setUint16(offset, bytes.length); offset += 2;
      new Uint8Array(buffer, offset, bytes.length).set(bytes); offset += bytes.length;
    }
    view.setUint32(offset, correlationId);
    return buffer;
  }
  function encodeJSON(opcode, fields, correlationId) {
    const data = new TextEncoder().encode(JSON.stringify(fields));
    const view = new DataView(new ArrayBuffer(6 + data.length));
    view.setUint16(0, opcode); new Uint8Array(view.buffer, 2, data.length).set(data);
    view.setUint32(data.length + 2, correlationId);
    return view.buffer;
  }
  function monitoringFrame(opcode, length, correlationId) {
    const view = new DataView(new ArrayBuffer(length));
    view.setUint16(0, opcode); view.setUint32(2, correlationId);
    return view;
  }
  function encodeOpenIncidents(cursorId, limit, correlationId) {
    const view = monitoringFrame(op.C_ListOpenIncidents, 15, correlationId);
    view.setBigUint64(6, BigInt(cursorId)); view.setUint8(14, limit);
    return view.buffer;
  }
  function encodeIncidents(cursor, limit, correlationId) {
    const at = BigInt(cursor?.cursor_opened_at ?? 0);
    const id = BigInt(cursor?.cursor_id ?? 0);
    const priority = cursor?.cursor_priority ?? 0;
    if (!Number.isInteger(limit) || limit < 1 || limit > 16 || (priority !== 0 && priority !== 1) ||
        at < 0n || at > 0x7fffffffffffffffn || id < 0n || id > 0xffffffffffffffffn || (at === 0n) !== (id === 0n)) {
      throw new RangeError('Invalid incident history query');
    }
    const view = monitoringFrame(op.C_ListIncidents, 24, correlationId);
    view.setBigInt64(6, at); view.setBigUint64(14, id); view.setUint8(22, limit);
    view.setUint8(23, priority);
    return view.buffer;
  }
  function encodeMonitorStatus(id, cursor, retired, filter, query, correlationId) {
    const monitorId = BigInt(id);
    const search = new TextEncoder().encode(query);
    if (search.length > 256) throw new Error('Search exceeds 256 UTF-8 bytes.');
    const view = monitoringFrame(op.C_QueryMonitorStatus, monitorId === 0n ? 34 + search.length : 33, correlationId);
    view.setBigUint64(6, monitorId); view.setBigUint64(14, BigInt(cursor?.cursor_id || '0'));
    view.setUint8(22, cursor?.cursor_rank || 0); view.setBigUint64(23, BigInt(cursor?.at || '0'));
    view.setUint8(31, 16); view.setUint8(32, Number(retired));
    if (monitorId === 0n) {
      view.setUint8(33, ['all', 'problems', 'healthy', 'paused'].indexOf(filter));
      new Uint8Array(view.buffer, 34).set(search);
    }
    return view.buffer;
  }
  function encodeIncidentAction(id, revision, action, assignee, correlationId) {
    const bytes = new TextEncoder().encode(assignee);
    const view = monitoringFrame(op.C_ActOnIncident, 25 + bytes.length, correlationId);
    view.setBigUint64(6, BigInt(id)); view.setBigUint64(14, BigInt(revision));
    view.setUint8(22, action); view.setUint16(23, bytes.length); new Uint8Array(view.buffer, 25).set(bytes);
    return view.buffer;
  }
  return {
    encodeHistory, encodeOverview, encodeCalendar, encodeOpenIncidents, encodeIncidents, encodeMonitorStatus, encodeIncidentAction,
    encodeChronicle: (fields, id) => encodeJSON(op.C_Chronicle, fields, id),
    encodeReview: (fields, id) => encodeJSON(op.C_Review, fields, id),
    encodeCustomerProject: (fields, id) => encodeJSON(op.C_CustomerProject, fields, id),
    calendarCorrelation: view => view.getUint32(view.byteLength - 4),
    leadingCorrelation: view => view.byteLength >= 6 ? view.getUint32(2) : null,
  };
});
