// Internal browser task wire codecs. Transport and request state live in the browser controller.
(function (root, factory) {
  if (typeof module === "object" && module.exports) module.exports = factory(require("./opcodes.js"));
  else root.NRCTaskWire = factory(root.NRCOpcodes);
})(typeof window !== "undefined" ? window : globalThis, function (Opcode) {
  "use strict";

  // MoveTaskFlags.Append: the move asks for the end of the target column, and the
  // position is the server's to fold. Mirrors protocol MoveTaskFlag_APPEND.
  const TASK_MOVE_APPEND = 0x01;

  const encoder = new TextEncoder();

  function encodeCreateTask(convId, title, description, priority, color, externalRef, dueAt, attachments, status, correlationId, project, operationId) {
    if (operationId !== undefined && (!(operationId instanceof Uint8Array) || operationId.length !== 16 || !operationId.some(byte => byte !== 0))) {
      throw new TypeError("CreateTask operationId must be a nonzero 16-byte Uint8Array");
    }
    const titleBytes = encoder.encode(title);
    const descBytes = encoder.encode(description);
    const extRefBytes = encoder.encode(externalRef);
    const projectBytes = encoder.encode(project);
    // Encode attachments
    const encodedAttachments = [];
    for (const att of attachments) {
      const fileIdBytes = encoder.encode(att.fileId);
      const filenameBytes = encoder.encode(att.filename);
      const mimeTypeBytes = encoder.encode(att.mimeType);

      encodedAttachments.push({
        fileId: fileIdBytes,
        filename: filenameBytes,
        size: att.size,
        mimeType: mimeTypeBytes,
        uploadedAt: att.uploadedAt,
      });
    }

    // Calculate buffer size
    // Opcode(2) + conv_id(8) + title_len(2) + title + desc_len(2) + desc + priority(1) + color(1) + ext_ref_len(2) + ext_ref + due_at(8) + att_count(2) + status(1) + correlation_id(4) + project_len(2) + project + optional operation_id(16)
    let bufferSize =
      2 +
      8 +
      2 +
      titleBytes.length +
      2 +
      descBytes.length +
      1 +
      1 +
      2 +
      extRefBytes.length +
      8 +
      2 +
      1 +
      4 +
      2 +
      projectBytes.length +
      (operationId?.length ?? 0);

    // Add attachment sizes
    for (const att of encodedAttachments) {
      bufferSize +=
        2 +
        att.fileId.length +
        2 +
        att.filename.length +
        8 +
        2 +
        att.mimeType.length +
        8;
    }

    const buffer = new ArrayBuffer(bufferSize);
    const view = new DataView(buffer);
    let offset = 0;

    view.setUint16(offset, Opcode.C_CreateTask, false);
    offset += 2;

    view.setBigUint64(offset, BigInt(convId), false);
    offset += 8;

    view.setUint16(offset, titleBytes.length, false);
    offset += 2;
    new Uint8Array(buffer, offset, titleBytes.length).set(titleBytes);
    offset += titleBytes.length;

    view.setUint16(offset, descBytes.length, false);
    offset += 2;
    new Uint8Array(buffer, offset, descBytes.length).set(descBytes);
    offset += descBytes.length;

    view.setUint8(offset, priority);
    offset += 1;

    view.setUint8(offset, color);
    offset += 1;

    view.setUint16(offset, extRefBytes.length, false);
    offset += 2;
    new Uint8Array(buffer, offset, extRefBytes.length).set(extRefBytes);
    offset += extRefBytes.length;

    view.setBigInt64(offset, BigInt(dueAt), false);
    offset += 8;

    // Encode attachments count
    view.setUint16(offset, encodedAttachments.length, false);
    offset += 2;

    // Encode each attachment
    for (const att of encodedAttachments) {
      view.setUint16(offset, att.fileId.length, false);
      offset += 2;
      new Uint8Array(buffer, offset, att.fileId.length).set(att.fileId);
      offset += att.fileId.length;

      view.setUint16(offset, att.filename.length, false);
      offset += 2;
      new Uint8Array(buffer, offset, att.filename.length).set(att.filename);
      offset += att.filename.length;

      view.setBigUint64(offset, att.size, false);
      offset += 8;

      view.setUint16(offset, att.mimeType.length, false);
      offset += 2;
      new Uint8Array(buffer, offset, att.mimeType.length).set(att.mimeType);
      offset += att.mimeType.length;

      view.setBigInt64(offset, att.uploadedAt, false);
      offset += 8;
    }

    // Status (default Backlog=0)
    view.setUint8(offset, status);
    offset += 1;

    view.setUint32(offset, correlationId, false);
    offset += 4;

    view.setUint16(offset, projectBytes.length, false);
    offset += 2;
    new Uint8Array(buffer, offset, projectBytes.length).set(projectBytes);
    offset += projectBytes.length;
    if (operationId) new Uint8Array(buffer, offset).set(operationId);
    return buffer;
  }

  function encodeUpdateTask(convId, taskId, title, description, status, assignee, priority, color, externalRef, dueAt, blockedBy, attachments, project, correlationId) {
    const titleBytes = encoder.encode(title);
    const descBytes = encoder.encode(description);
    const assigneeBytes = encoder.encode(assignee);
    const extRefBytes = encoder.encode(externalRef);
    const projectBytes = encoder.encode(project);

    // Encode attachments
    const encodedAttachments = [];
    for (const att of attachments || []) {
      const fileIdBytes = encoder.encode(att.fileId);
      const filenameBytes = encoder.encode(att.filename);
      const mimeTypeBytes = encoder.encode(att.mimeType);

      encodedAttachments.push({
        fileId: fileIdBytes,
        filename: filenameBytes,
        size: att.size,
        mimeType: mimeTypeBytes,
        uploadedAt: att.uploadedAt,
      });
    }

    // Calculate buffer size
    // Opcode(2) + conv_id(8) + task_id(8) + title_len(2) + title + desc_len(2) + desc +
    // status(1) + assignee_len(2) + assignee + priority(1) + color(1) + ext_ref_len(2) + ext_ref +
    // due_at(8) + blocked_by(8) + att_count(2) + correlation_id(4) + project_len(2) + project
    let bufferSize =
      2 +
      8 +
      8 +
      2 +
      titleBytes.length +
      2 +
      descBytes.length +
      1 +
      2 +
      assigneeBytes.length +
      1 +
      1 +
      2 +
      extRefBytes.length +
      8 +
      8 +
      2 +
      4 +
      2 +
      projectBytes.length;

    // Add attachment sizes
    for (const att of encodedAttachments) {
      bufferSize +=
        2 +
        att.fileId.length +
        2 +
        att.filename.length +
        8 +
        2 +
        att.mimeType.length +
        8;
    }

    const buffer = new ArrayBuffer(bufferSize);
    const view = new DataView(buffer);
    let offset = 0;

    view.setUint16(offset, Opcode.C_UpdateTask, false);
    offset += 2;

    view.setBigUint64(offset, BigInt(convId), false);
    offset += 8;

    view.setBigUint64(offset, BigInt(taskId), false);
    offset += 8;

    view.setUint16(offset, titleBytes.length, false);
    offset += 2;
    new Uint8Array(buffer, offset, titleBytes.length).set(titleBytes);
    offset += titleBytes.length;

    view.setUint16(offset, descBytes.length, false);
    offset += 2;
    new Uint8Array(buffer, offset, descBytes.length).set(descBytes);
    offset += descBytes.length;

    view.setUint8(offset, status);
    offset += 1;

    view.setUint16(offset, assigneeBytes.length, false);
    offset += 2;
    new Uint8Array(buffer, offset, assigneeBytes.length).set(assigneeBytes);
    offset += assigneeBytes.length;

    view.setUint8(offset, priority);
    offset += 1;

    view.setUint8(offset, color);
    offset += 1;

    view.setUint16(offset, extRefBytes.length, false);
    offset += 2;
    new Uint8Array(buffer, offset, extRefBytes.length).set(extRefBytes);
    offset += extRefBytes.length;

    view.setBigInt64(offset, BigInt(dueAt), false);
    offset += 8;

    view.setBigUint64(offset, BigInt(blockedBy), false);
    offset += 8;

    // Encode attachments count
    view.setUint16(offset, attachments === null ? 0xffff : encodedAttachments.length, false);
    offset += 2;

    // Encode each attachment
    for (const att of encodedAttachments) {
      view.setUint16(offset, att.fileId.length, false);
      offset += 2;
      new Uint8Array(buffer, offset, att.fileId.length).set(att.fileId);
      offset += att.fileId.length;

      view.setUint16(offset, att.filename.length, false);
      offset += 2;
      new Uint8Array(buffer, offset, att.filename.length).set(att.filename);
      offset += att.filename.length;

      view.setBigUint64(offset, att.size, false);
      offset += 8;

      view.setUint16(offset, att.mimeType.length, false);
      offset += 2;
      new Uint8Array(buffer, offset, att.mimeType.length).set(att.mimeType);
      offset += att.mimeType.length;

      view.setBigInt64(offset, att.uploadedAt, false);
      offset += 8;
    }

    view.setUint32(offset, correlationId, false);
    offset += 4;

    view.setUint16(offset, projectBytes.length, false);
    offset += 2;
    new Uint8Array(buffer, offset, projectBytes.length).set(projectBytes);
    offset += projectBytes.length;
    return buffer;
  }

  function encodeDeleteTask(convId, taskId, correlationId) {
    // Opcode(2) + conv_id(8) + task_id(8) + correlation_id(4)
    const buffer = new ArrayBuffer(22);
    const view = new DataView(buffer);

    view.setUint16(0, Opcode.C_DeleteTask, false);
    view.setBigUint64(2, BigInt(convId), false);
    view.setBigUint64(10, BigInt(taskId), false);
    view.setUint32(18, correlationId, false);
    return buffer;
  }

  function encodeMoveTask(convId, taskId, status, correlationId) {
    // Opcode(2) + conv_id(8) + task_id(8) + status(1) + flags(1) + order_index(2) + correlation_id(4)
    const buffer = new ArrayBuffer(26);
    const view = new DataView(buffer);

    view.setUint16(0, Opcode.C_MoveTask, false);
    view.setBigUint64(2, BigInt(convId), false);
    view.setBigUint64(10, BigInt(taskId), false);
    view.setUint8(18, status);
    view.setUint8(19, TASK_MOVE_APPEND);
    // The position the flag asks for is the server's to fold.
    view.setUint16(20, 0, false);
    view.setUint32(22, correlationId, false);
    return buffer;
  }

  function encodeGetTasks(convId, correlationId) {
    // Opcode(2) + conv_id(8) + correlation_id(4)
    const buffer = new ArrayBuffer(14);
    const view = new DataView(buffer);

    view.setUint16(0, Opcode.C_GetTasks, false);
    view.setBigUint64(2, BigInt(convId), false);
    view.setUint32(10, correlationId, false);
    return buffer;
  }

  function encodeListTasksPaged(convId, statusMask, limit, hasCursor, cursorSortAt, cursorTaskId, correlationId) {
    const buffer = new ArrayBuffer(2 + 8 + 1 + 2 + 1 + (hasCursor ? 16 : 0) + 4);
    const view = new DataView(buffer);
    let offset = 0;
    view.setUint16(offset, Opcode.C_ListTasksPaged, false); offset += 2;
    view.setBigUint64(offset, BigInt(convId), false); offset += 8;
    view.setUint8(offset, statusMask); offset += 1;
    view.setUint16(offset, limit, false); offset += 2;
    view.setUint8(offset, hasCursor ? 1 : 0); offset += 1;
    if (hasCursor) {
      view.setBigInt64(offset, BigInt(cursorSortAt), false); offset += 8;
      view.setBigUint64(offset, BigInt(cursorTaskId), false); offset += 8;
    }
    view.setUint32(offset, correlationId, false);
    return buffer;
  }

  function encodeGetTask(convId, taskId, correlationId) {
    const buffer = new ArrayBuffer(22);
    const view = new DataView(buffer);
    view.setUint16(0, Opcode.C_GetTask, false);
    view.setBigUint64(2, BigInt(convId), false);
    view.setBigUint64(10, BigInt(taskId), false);
    view.setUint32(18, correlationId, false);
    return buffer;
  }

  function encodeListTaskDependents(taskId, afterTaskId, correlationId) {
    const buffer = new ArrayBuffer(32), view = new DataView(buffer);
    view.setUint16(0, Opcode.C_ListTaskDependents, false);
    view.setBigUint64(2, 0n, false);
    view.setBigUint64(10, taskId, false);
    view.setUint16(18, 50, false);
    view.setBigUint64(20, afterTaskId, false);
    view.setUint32(28, correlationId, false);
    return buffer;
  }

  function encodeGetTasksByIds(ids, correlationId) {
    if (ids.length > 64) throw new RangeError('ID batch exceeds 64 records');
    const buffer = new ArrayBuffer(17 + ids.length * 8);
    const view = new DataView(buffer);
    view.setUint16(0, Opcode.C_GetTasksByIDs, false);
    view.setBigUint64(2, 0n, false);
    view.setUint32(10, correlationId, false);
    view.setUint8(14, 1);
    view.setUint16(15, ids.length, false);
    ids.forEach((id, i) => view.setBigUint64(17 + 8 * i, id, false));
    return buffer;
  }

  const sorts = ["priority", "status", "assignee", "dueAt", "createdAt", "title", "color", "project", "workOrder"];
  function encodeTaskQuery(query, cursor, correlationId) {
    const assignee = encoder.encode(query.assignee ?? "");
    const project = encoder.encode(query.project ?? "");
    const cursorText = encoder.encode(cursor?.text ?? "");
    const buffer = new ArrayBuffer(54 + assignee.length + project.length + cursorText.length + (query.sliceId ? 8 : 0));
    const view = new DataView(buffer);
    let offset = 0;
    const u8 = (v) => view.setUint8(offset++, v);
    const u16 = (v) => { view.setUint16(offset, v, false); offset += 2; };
    const u64 = (v) => { view.setBigUint64(offset, BigInt(v), false); offset += 8; };
    const i64 = (v) => { view.setBigInt64(offset, BigInt(v), false); offset += 8; };
    const bytes = (v) => { u16(v.length); new Uint8Array(buffer, offset, v.length).set(v); offset += v.length; };
    u16(Opcode.C_QueryTasks); u64(0n); u8(query.statusMask); u16(100);
    u8(sorts.indexOf(query.sort)); u8(query.sort !== "workOrder" && query.descending ? 1 : 0);
    u8(query.color ?? 255); u8(query.blocked === null ? 0 : query.blocked ? 1 : 2);
    i64(query.overdueBefore);
    u8(query.assignee !== null ? 1 : 0); bytes(assignee);
    u8(query.project !== null ? 1 : 0); bytes(project);
    u8(cursor ? 1 : 0); i64(cursor?.number ?? 0); bytes(cursorText); u64(cursor?.taskId ?? 0);
    view.setUint32(offset, correlationId, false);
    offset += 4;
    if (query.sliceId) u64(query.sliceId);
    return buffer;
  }

  function encodeListTaskProjects(correlationId) {
    const buffer = new ArrayBuffer(14);
    const view = new DataView(buffer);
    view.setUint16(0, Opcode.C_ListTaskProjects, false); view.setBigUint64(2, 0n, false); view.setUint32(10, correlationId, false);
    return buffer;
  }

  function encodeListTaskAssignees(correlationId) {
    const buffer = new ArrayBuffer(14);
    const view = new DataView(buffer);
    view.setUint16(0, Opcode.C_ListTaskAssignees, false); view.setBigUint64(2, 0n, false); view.setUint32(10, correlationId, false);
    return buffer;
  }

  return {
    encodeCreateTask,
    encodeUpdateTask,
    encodeDeleteTask,
    encodeMoveTask,
    encodeGetTasks,
    encodeListTasksPaged,
    encodeGetTask,
    encodeListTaskDependents,
    encodeGetTasksByIds,
    encodeTaskQuery,
    encodeListTaskProjects,
    encodeListTaskAssignees,
  };
});
