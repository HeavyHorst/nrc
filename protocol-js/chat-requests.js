(function (root, factory) {
  if (typeof module === 'object' && module.exports) module.exports = factory(require('./opcodes.js'));
  else root.NRCChatWire = factory(root.NRCOpcodes);
})(typeof window !== 'undefined' ? window : globalThis, function (op) {
  'use strict';
  function frame(opcode, size) {
    const view = new DataView(new ArrayBuffer(size));
    view.setUint16(0, opcode);
    return view;
  }
  function subscriptions(opcode, ids, correlationId) {
    const view = frame(opcode, 4 + ids.length * 8 + (correlationId === undefined ? 0 : 4));
    view.setUint16(2, ids.length);
    ids.forEach((id, i) => view.setBigUint64(4 + i * 8, id));
    if (correlationId !== undefined) view.setUint32(view.byteLength - 4, correlationId);
    return view.buffer;
  }
  return {
    encodeStartDM(username, correlationId) {
      const bytes = new TextEncoder().encode(username);
      const v = frame(op.C_StartDM, 8 + bytes.length);
      v.setUint16(2, bytes.length);
      new Uint8Array(v.buffer, 4).set(bytes);
      v.setUint32(4 + bytes.length, correlationId);
      return v.buffer;
    },
    encodeListDMs(correlationId) {
      const v = frame(op.C_ListDMs, 6);
      v.setUint32(2, correlationId);
      return v.buffer;
    },
    encodeLeaveDM(id, correlationId) {
      const v = frame(op.C_LeaveDM, 14);
      v.setBigUint64(2, id);
      v.setUint32(10, correlationId);
      return v.buffer;
    },
    encodeLegacyMessage(id, requestId, type, content) {
      const v = frame(op.C_SendMessage, 17 + content.length);
      v.setBigUint64(2, id);
      v.setUint32(10, requestId);
      v.setUint8(14, type);
      v.setUint16(15, content.length);
      new Uint8Array(v.buffer, 17).set(content);
      return v.buffer;
    },
    encodeLegacySubscribe: ids => subscriptions(op.C_SubscribeConvs, ids),
    encodeUnsubscribe: (ids, correlationId) => subscriptions(op.C_UnsubscribeConvs, ids, correlationId),
    encodePing(timestamp) {
      const v = frame(op.C_Ping, 10);
      v.setBigUint64(2, timestamp);
      return v.buffer;
    },
  };
});
