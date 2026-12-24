(function (root, factory) {
  if (typeof module === "object" && module.exports) module.exports = factory(require("./opcodes.js"));
  else root.NRCTransactionRequests = factory(root.NRCOpcodes);
})(typeof window !== "undefined" ? window : globalThis, function (Opcode) {
  "use strict";

  const TRANSACTION_WIRE_VERSION = 1;
  const TRANSACTION_FAILED_NONE = 0xffff;
  const TRANSACTION_MAX_PREVIEW_LENGTH = 4096;
  const TRANSACTION_MAX_PAYLOAD_LENGTH = 65535;

  const TransactionOpcode = {
    Apply: Opcode.C_ApplyTransaction,
  };

  const TransactionOperation = {
    TaskCreate: 1,
    AssetCreate: 3,
    AssetPatch: 4,
    EdgeCreate: 5,
    TaskDelete: 6,
    AssetDelete: 7,
  };

  const TransactionEntity = {
    Task: 1,
    Asset: 2,
  };

  const TransactionReference = {
    Existing: 0,
    CreatedBy: 1,
  };
  const transactionTextEncoder = new TextEncoder();

  function transactionUint64(value, name) {
    let result;
    try {
      result = BigInt(value);
    } catch (_) {
      throw new TypeError(`${name} must be an unsigned 64-bit integer`);
    }
    if (result < 0n || result > 0xffffffffffffffffn) {
      throw new RangeError(`${name} must be an unsigned 64-bit integer`);
    }
    return result;
  }

  function transactionUint16(value, name) {
    if (!Number.isInteger(value) || value < 0 || value > 0xffff) {
      throw new RangeError(`${name} must be an unsigned 16-bit integer`);
    }
    return value;
  }

  function writeTransactionReference(view, offset, kind, value, entity = TransactionEntity.Asset) {
    view.setUint8(offset, kind);
    view.setUint8(offset + 1, entity);
    view.setUint16(offset + 2, 0, false);
    view.setBigUint64(offset + 4, value, false);
    return offset + 12;
  }

  function prepareLinkedAsset(assetType, preview, payload, companyId) {
    const companyIdValue = transactionUint64(companyId, "companyId");
    transactionUint16(assetType, "assetType");
    if (assetType < 1 || assetType > 10 || assetType === 4 || assetType === 7) {
      throw new RangeError("assetType is not transaction-creatable");
    }
    if (typeof preview !== "string" || typeof payload !== "string") {
      throw new TypeError("preview and payload must be strings");
    }

    const previewBytes = transactionTextEncoder.encode(preview);
    const payloadBytes = transactionTextEncoder.encode(payload);
    if (previewBytes.length > TRANSACTION_MAX_PREVIEW_LENGTH) {
      throw new RangeError(`Preview exceeds max length (${previewBytes.length} > ${TRANSACTION_MAX_PREVIEW_LENGTH})`);
    }
    if (payloadBytes.length > TRANSACTION_MAX_PAYLOAD_LENGTH) {
      throw new RangeError(`Payload exceeds max length (${payloadBytes.length} > ${TRANSACTION_MAX_PAYLOAD_LENGTH})`);
    }
    return { assetType, companyIdValue, previewBytes, payloadBytes };
  }

  function createLinkedAsset({ assetType, companyIdValue, previewBytes, payloadBytes }, correlationId) {
    if (!Number.isInteger(correlationId) || correlationId <= 0 || correlationId > 0xffffffff) {
      throw new RangeError("generateCorrelationId returned an invalid correlation ID");
    }

    const assetBodyLength = 21 + previewBytes.length + payloadBytes.length;
    const edgeBodyLength = 34;
    const buffer = new ArrayBuffer(2 + 8 + 6 + assetBodyLength + 6 + edgeBodyLength);
    const view = new DataView(buffer);
    let offset = 0;

    view.setUint16(offset, TransactionOpcode.Apply, false); offset += 2;
    view.setUint8(offset, TRANSACTION_WIRE_VERSION); offset += 1;
    view.setUint8(offset, 0); offset += 1;
    view.setUint16(offset, 2, false); offset += 2;
    view.setUint32(offset, correlationId, false); offset += 4;

    view.setUint8(offset, TransactionOperation.AssetCreate); offset += 1;
    view.setUint8(offset, 0); offset += 1;
    view.setUint32(offset, assetBodyLength, false); offset += 4;
    view.setBigUint64(offset, 0n, false); offset += 8;
    view.setUint16(offset, assetType, false); offset += 2;
    view.setUint16(offset, 0, false); offset += 2; // ParentType.None
    view.setUint8(offset, 0); offset += 1; // PayloadEncoding.Plain
    view.setUint32(offset, payloadBytes.length, false); offset += 4;
    view.setUint16(offset, previewBytes.length, false); offset += 2;
    new Uint8Array(buffer, offset, previewBytes.length).set(previewBytes); offset += previewBytes.length;
    view.setUint16(offset, payloadBytes.length, false); offset += 2;
    new Uint8Array(buffer, offset, payloadBytes.length).set(payloadBytes); offset += payloadBytes.length;

    view.setUint8(offset, TransactionOperation.EdgeCreate); offset += 1;
    view.setUint8(offset, 0); offset += 1;
    view.setUint32(offset, edgeBodyLength, false); offset += 4;
    view.setBigUint64(offset, 0n, false); offset += 8;
    offset = writeTransactionReference(view, offset, TransactionReference.CreatedBy, 0n);
    offset = writeTransactionReference(view, offset, TransactionReference.Existing, companyIdValue);
    view.setUint16(offset, 7, false); // RelationType.MemberOf: the contact/activity belongs to the company
    return buffer;
  }

  function prepareSliceTask(title, description, sliceId) {
    const slice = transactionUint64(sliceId, "sliceId");
    if (!slice) throw new RangeError("sliceId must be nonzero");
    const titleBytes = transactionTextEncoder.encode(title);
    const descriptionBytes = transactionTextEncoder.encode(description);
    if (!title.trim() || titleBytes.length > 256 || descriptionBytes.length > 4096) {
      throw new RangeError("Title is required (max 256 bytes); description max 4096 bytes");
    }
    return { slice, titleBytes, descriptionBytes };
  }

  function createSliceTask({ slice, titleBytes, descriptionBytes }, correlationId) {
    const taskLength = 40 + titleBytes.length + descriptionBytes.length;
    const buffer = new ArrayBuffer(10 + 6 + taskLength + 6 + 34);
    const view = new DataView(buffer);
    view.setUint16(0, TransactionOpcode.Apply);
    view.setUint8(2, TRANSACTION_WIRE_VERSION);
    view.setUint16(4, 2);
    view.setUint32(6, correlationId);
    view.setUint8(10, TransactionOperation.TaskCreate);
    view.setUint32(12, taskLength);
    view.setUint8(25, 128); // Backlog, normal priority, no due date or blocker.
    writeTransactionReference(view, 36, TransactionReference.Existing, 0n, TransactionEntity.Task);
    let offset = 48;
    for (const bytes of [titleBytes, descriptionBytes, new Uint8Array(), new Uint8Array()]) {
      view.setUint16(offset, bytes.length); offset += 2;
      new Uint8Array(buffer, offset, bytes.length).set(bytes); offset += bytes.length;
    }
    view.setUint8(offset, TransactionOperation.EdgeCreate);
    view.setUint32(offset + 2, 34);
    offset += 14; // operation header and workspace scope
    offset = writeTransactionReference(view, offset, TransactionReference.CreatedBy, 0n, TransactionEntity.Task);
    offset = writeTransactionReference(view, offset, TransactionReference.Existing, slice);
    view.setUint16(offset, 7); // MemberOf
    return buffer;
  }

  function guardedDelete(type, id, updatedAt, correlationId) {
    if (type !== TransactionOperation.TaskDelete && type !== TransactionOperation.AssetDelete) {
      throw new TypeError("Expected TaskDelete or AssetDelete");
    }
    if (typeof id !== "bigint" || id <= 0n || id > 0xffffffffffffffffn) throw new RangeError("Invalid record ID");
    // Zero disables the server's guard. Never coerce a missing or rounded revision.
    if (typeof updatedAt !== "bigint" || updatedAt <= 0n || updatedAt > 0x7fffffffffffffffn) {
      throw new RangeError("Record version unavailable. Refresh before deleting.");
    }
    const buffer = new ArrayBuffer(44);
    const view = new DataView(buffer);
    view.setUint16(0, TransactionOpcode.Apply);
    view.setUint8(2, TRANSACTION_WIRE_VERSION);
    view.setUint16(4, 1);
    view.setUint32(6, correlationId);
    view.setUint8(10, type);
    view.setUint32(12, 28);
    // Workspace scope (zero), followed by the existing entity and if_updated_at.
    writeTransactionReference(view, 24, TransactionReference.Existing, id,
      type === TransactionOperation.TaskDelete ? TransactionEntity.Task : TransactionEntity.Asset);
    view.setBigInt64(36, updatedAt);
    return buffer;
  }

  function prepareAssetPatch(preview, payload) {
    if (preview === null && payload === null) {
      throw new TypeError("preview or payload must be provided");
    }
    if (preview !== null && typeof preview !== "string" || payload !== null && typeof payload !== "string") {
      throw new TypeError("preview and payload must be strings or null");
    }
    const previewBytes = preview === null ? null : transactionTextEncoder.encode(preview);
    const payloadBytes = payload === null ? null : transactionTextEncoder.encode(payload);
    const previewLength = previewBytes?.length || 0;
    const payloadLength = payloadBytes?.length || 0;
    if (previewLength > TRANSACTION_MAX_PREVIEW_LENGTH || payloadLength > TRANSACTION_MAX_PAYLOAD_LENGTH) {
      throw new RangeError("File metadata exceeds protocol limits");
    }
    return { previewBytes, payloadBytes, previewLength, payloadLength };
  }

  function assetMetadataPatch(asset, { previewBytes, payloadBytes, previewLength, payloadLength }, correlationId) {
    const present = (previewBytes ? 1 : 0) | (payloadBytes ? 2 : 0);
    const bodyLength = 29 + (previewBytes ? 2 + previewLength : 0) + (payloadBytes ? 7 + payloadLength : 0);
    const buffer = new ArrayBuffer(16 + bodyLength);
    const view = new DataView(buffer);
    view.setUint16(0, TransactionOpcode.Apply);
    view.setUint8(2, TRANSACTION_WIRE_VERSION);
    view.setUint16(4, 1);
    view.setUint32(6, correlationId);
    view.setUint8(10, TransactionOperation.AssetPatch);
    view.setUint32(12, bodyLength);
    view.setBigUint64(16, 0n);
    writeTransactionReference(view, 24, TransactionReference.Existing, BigInt(asset.assetId));
    view.setBigInt64(36, BigInt(asset.updatedAt));
    view.setUint8(44, present); // Attachments are intentionally unchanged.
    let offset = 45;
    if (previewBytes) {
      view.setUint16(offset, previewLength); offset += 2;
      new Uint8Array(buffer, offset, previewLength).set(previewBytes); offset += previewLength;
    }
    if (payloadBytes) {
      view.setUint8(offset++, 0);
      view.setUint32(offset, payloadLength); offset += 4;
      view.setUint16(offset, payloadLength); offset += 2;
      new Uint8Array(buffer, offset, payloadLength).set(payloadBytes);
    }
    return buffer;
  }

  return { TransactionOpcode, TransactionOperation, TRANSACTION_FAILED_NONE, prepareLinkedAsset, createLinkedAsset,
    prepareSliceTask, createSliceTask, prepareAssetPatch, assetMetadataPatch, guardedDelete };
});
