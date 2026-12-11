(function (root, factory) {
  if (typeof module === "object" && module.exports) module.exports = factory(require("./opcodes.js"));
  else root.NRCGraphRequests = factory(root.NRCOpcodes);
})(typeof window !== "undefined" ? window : globalThis, function (Opcode) {
  "use strict";

  const EdgeOriginOpcode = {
    Create: Opcode.C_CreateEdge, Delete: Opcode.C_DeleteEdge, List: Opcode.C_ListEdges,
    ListAll: Opcode.C_ListAllEdges, GraphQuery: Opcode.C_GraphQuery,
    GraphPath: Opcode.C_GraphShortestPath, GraphDegree: Opcode.C_GraphDegree,
    GraphCommon: Opcode.C_GraphCommonNeighbors, ListAllPaged: Opcode.C_ListAllEdgesPaged, ListPaged: Opcode.C_ListEdgesPaged,
  };

  // Every graph request has a workspace prefix and a trailing correlation ID.
  function frame(size, opcode, convId, correlationId) {
    const view = new DataView(new ArrayBuffer(size));
    view.setUint16(0, opcode);
    view.setBigUint64(2, BigInt(convId));
    view.setUint32(size - 4, correlationId);
    return view;
  }

  function endpoint(view, offset, type, id) {
    view.setUint16(offset, type);
    view.setBigUint64(offset + 2, BigInt(id));
  }

  function createEdge(convId, sourceType, sourceId, targetType, targetId, relation, correlationId) {
    const view = frame(36, EdgeOriginOpcode.Create, convId, correlationId);
    endpoint(view, 10, sourceType, sourceId);
    endpoint(view, 20, targetType, targetId);
    view.setUint16(30, relation);
    return view.buffer;
  }

  function deleteEdge(convId, edgeId, correlationId) {
    const view = frame(22, EdgeOriginOpcode.Delete, convId, correlationId);
    view.setBigUint64(10, BigInt(edgeId));
    return view.buffer;
  }

  function listEdges(convId, targetType, targetId, correlationId) {
    const view = frame(24, EdgeOriginOpcode.List, convId, correlationId);
    endpoint(view, 10, targetType, targetId);
    return view.buffer;
  }

  function listAllEdges(convId, correlationId) {
    return frame(14, EdgeOriginOpcode.ListAll, convId, correlationId).buffer;
  }

  function listAllEdgesPaged(convId, limit, cursor, correlationId) {
    const view = frame(24, EdgeOriginOpcode.ListAllPaged, convId, correlationId);
    view.setUint16(10, limit);
    view.setBigUint64(12, BigInt(cursor));
    return view.buffer;
  }

  function listEdgesPaged(convId, targetType, targetId, limit, cursor, correlationId) {
    const view = frame(34, EdgeOriginOpcode.ListPaged, convId, correlationId);
    endpoint(view, 10, targetType, targetId);
    view.setUint16(20, limit);
    view.setBigUint64(22, cursor);
    return view.buffer;
  }

  function graphQuery(convId, startType, startId, maxDepth, relationMask, direction, flags, correlationId) {
    const view = frame(29, EdgeOriginOpcode.GraphQuery, convId, correlationId);
    endpoint(view, 10, startType, startId);
    view.setUint8(20, maxDepth);
    view.setUint16(21, relationMask);
    view.setUint8(23, direction);
    view.setUint8(24, flags);
    return view.buffer;
  }

  function shortestPath(convId, fromType, fromId, toType, toId, relationMask, direction, maxDepth, flags, correlationId) {
    const view = frame(39, EdgeOriginOpcode.GraphPath, convId, correlationId);
    endpoint(view, 10, fromType, fromId);
    endpoint(view, 20, toType, toId);
    view.setUint16(30, relationMask);
    view.setUint8(32, direction);
    view.setUint8(33, maxDepth);
    view.setUint8(34, flags);
    return view.buffer;
  }

  function degreeQuery(convId, topN, typeFilter, relationMask, correlationId) {
    const view = frame(20, EdgeOriginOpcode.GraphDegree, convId, correlationId);
    view.setUint16(10, topN);
    view.setUint16(12, typeFilter);
    view.setUint16(14, relationMask);
    return view.buffer;
  }

  function commonNeighbors(convId, aType, aId, bType, bId, relationMask, direction, correlationId) {
    const view = frame(37, EdgeOriginOpcode.GraphCommon, convId, correlationId);
    endpoint(view, 10, aType, aId);
    endpoint(view, 20, bType, bId);
    view.setUint16(30, relationMask);
    view.setUint8(32, direction);
    return view.buffer;
  }

  function listSlices(convId, limit, correlationId, cursor, { owner, query, project, group }, includeClosed) {
    const encoder = new TextEncoder();
    const ownerBytes = encoder.encode(owner ?? "");
    const nameBytes = encoder.encode(String(query ?? "").trim());
    const projectBytes = encoder.encode(project || "");
    const hasName = nameBytes.length > 0;
    // opcode, conv id, the two flags, the owner and its length, the name flag and
    // its length, the page bound, the cursor flag, the correlation id, the
    // project and its length, and the review counts opt-in.
    const buffer = new ArrayBuffer(27 + ownerBytes.length + nameBytes.length + (cursor ? 17 : 0) + projectBytes.length + (group ? 8 : 0));
    const view = new DataView(buffer);
    view.setUint16(0, Opcode.C_ListTaskSlices, false);
    view.setBigUint64(2, convId, false);
    view.setUint8(10, includeClosed ? 1 : 0);
    view.setUint8(11, owner !== null && owner !== undefined ? 1 : 0);
    view.setUint16(12, ownerBytes.length, false);
    let offset = 14;
    new Uint8Array(buffer, offset, ownerBytes.length).set(ownerBytes);
    offset += ownerBytes.length;
    view.setUint8(offset, hasName ? 1 : 0);
    offset += 1;
    view.setUint16(offset, nameBytes.length, false);
    offset += 2;
    new Uint8Array(buffer, offset, nameBytes.length).set(nameBytes);
    offset += nameBytes.length;
    view.setUint16(offset, limit, false);
    offset += 2;
    view.setUint8(offset, cursor ? 1 : 0);
    offset += 1;
    if (cursor) {
      view.setUint8(offset, cursor.closed ? 1 : 0);
      offset += 1;
      view.setBigInt64(offset, BigInt(cursor.sortAt), false);
      offset += 8;
      view.setBigUint64(offset, BigInt(cursor.sliceId), false);
      offset += 8;
    }
    view.setUint32(offset, correlationId, false);
    offset += 4;
    view.setUint16(offset, projectBytes.length, false);
    offset += 2;
    new Uint8Array(buffer, offset, projectBytes.length).set(projectBytes);
    offset += projectBytes.length;
    view.setUint8(offset++, group ? 7 : 3);
    if (group) view.setBigUint64(offset, BigInt(group), false);
    return buffer;
  }
  return { listSlices, EdgeOriginOpcode, createEdge, deleteEdge, listEdges, listAllEdges, listAllEdgesPaged,
    listEdgesPaged, graphQuery, shortestPath, degreeQuery, commonNeighbors };
});
