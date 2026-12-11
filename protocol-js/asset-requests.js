// Internal browser asset wire codecs. Transport and request state live in the browser controller.
(function (root, factory) {
  if (typeof module === "object" && module.exports) module.exports = factory(require("./opcodes.js"));
  else root.NRCAssetWire = factory(root.NRCOpcodes);
})(typeof window !== "undefined" ? window : globalThis, function (Opcode) {
  "use strict";

  const MAX_PAYLOAD_LENGTH = 65535; // Payload length is encoded as uint16 on the wire.

  const PayloadEncoding = {
    Plain: 0,
    Zstd: 1,
  };

  const assetTextEncoder = new TextEncoder();
  const assetTextDecoder = new TextDecoder();

  function encodeAssetPayloadForWire(payload, zstdStreamCodec) {
    const rawPayloadBytes = assetTextEncoder.encode(payload);
    if (rawPayloadBytes.length > MAX_PAYLOAD_LENGTH) {
      throw new Error(`Payload exceeds max length (${rawPayloadBytes.length} > ${MAX_PAYLOAD_LENGTH})`);
    }

    const plain = {
      payloadBytes: rawPayloadBytes,
      payloadEncoding: PayloadEncoding.Plain,
      payloadRawLen: rawPayloadBytes.length,
    };
    if (zstdStreamCodec && rawPayloadBytes.length > 0) {
      try {
        const compressed = zstdStreamCodec.compress(rawPayloadBytes, 3, false);
        if (compressed.length <= MAX_PAYLOAD_LENGTH) {
          return {
            payloadBytes: compressed,
            payloadEncoding: PayloadEncoding.Zstd,
            payloadRawLen: rawPayloadBytes.length,
          };
        }

        plain.oversizedCompressedLength = compressed.length;
      } catch (error) {
        plain.compressionError = error;
      }
    }
    return plain;
  }

  function decodeAssetPayloadFromWire(payloadEncoding, payloadRawLen, payloadBytes, zstdStreamCodec) {
    if (payloadEncoding === PayloadEncoding.Plain) {
      if (payloadRawLen !== payloadBytes.length) {
        throw new Error(`Plain payload length mismatch (raw=${payloadRawLen}, wire=${payloadBytes.length})`);
      }
      return assetTextDecoder.decode(payloadBytes);
    }

    if (payloadEncoding === PayloadEncoding.Zstd) {
      if (!zstdStreamCodec) {
        throw new Error("zstd payload received before codec initialization");
      }

      const rawBytes = zstdStreamCodec.decompress(payloadBytes);
      if (rawBytes.length !== payloadRawLen) {
        throw new Error(`Decoded payload length mismatch (raw=${payloadRawLen}, decoded=${rawBytes.length})`);
      }
      return assetTextDecoder.decode(rawBytes);
    }

    throw new Error(`Unsupported payload encoding: ${payloadEncoding}`);
  }

  function normalizedAssetAttachments(attachments = []) {
    return Array.isArray(attachments)
      ? attachments.filter((att) => att && att.fileId).slice(0, 10)
      : [];
  }

  function getAssetAttachmentsWireSize(attachments = []) {
    let size = 2;
    for (const att of normalizedAssetAttachments(attachments)) {
      size +=
        2 + assetTextEncoder.encode(att.fileId || "").length +
        2 + assetTextEncoder.encode(att.filename || "").length +
        8 +
        2 + assetTextEncoder.encode(att.mimeType || "").length +
        8;
    }
    return size;
  }

  function writeAssetAttachments(view, buffer, offset, attachments = []) {
    const normalized = normalizedAssetAttachments(attachments);
    view.setUint16(offset, normalized.length, false);
    offset += 2;
    for (const att of normalized) {
      const fileIdBytes = assetTextEncoder.encode(att.fileId || "");
      const filenameBytes = assetTextEncoder.encode(att.filename || "");
      const mimeTypeBytes = assetTextEncoder.encode(att.mimeType || "");

      view.setUint16(offset, fileIdBytes.length, false);
      offset += 2;
      new Uint8Array(buffer, offset, fileIdBytes.length).set(fileIdBytes);
      offset += fileIdBytes.length;

      view.setUint16(offset, filenameBytes.length, false);
      offset += 2;
      new Uint8Array(buffer, offset, filenameBytes.length).set(filenameBytes);
      offset += filenameBytes.length;

      view.setBigUint64(offset, BigInt(att.size || 0), false);
      offset += 8;

      view.setUint16(offset, mimeTypeBytes.length, false);
      offset += 2;
      new Uint8Array(buffer, offset, mimeTypeBytes.length).set(mimeTypeBytes);
      offset += mimeTypeBytes.length;

      view.setBigInt64(offset, BigInt(att.uploadedAt || 0), false);
      offset += 8;
    }
    return offset;
  }

  function encodeCreateAsset(convId, assetType, parentType, parentId, preview, payloadEncoding, payloadRawLen, payloadBytes, attachments, correlationId, parentVersion = null) {
    const previewBytes = assetTextEncoder.encode(preview);
    // Buffer: Opcode(2) + conv_id(8) + asset_type(2) + parent_type(2) + parent_id(8)
    //       + payload_encoding(1) + payload_raw_len(4)
    //       + preview_len(2) + preview + payload_len(2) + payload + attachments + correlation_id(4)
    const attachmentsSize = getAssetAttachmentsWireSize(attachments);
    const bufferSize =
      2 + 8 + 2 + 2 + 8 + 1 + 4 + 2 + previewBytes.length + 2 + payloadBytes.length + attachmentsSize + 4 + (parentVersion === null ? 0 : 8);

    const buffer = new ArrayBuffer(bufferSize);
    const view = new DataView(buffer);
    let offset = 0;

    view.setUint16(offset, Opcode.C_CreateAsset, false);
    offset += 2;

    view.setBigUint64(offset, BigInt(convId), false);
    offset += 8;

    view.setUint16(offset, assetType, false);
    offset += 2;

    view.setUint16(offset, parentType, false);
    offset += 2;

    view.setBigUint64(offset, BigInt(parentId), false);
    offset += 8;

    view.setUint8(offset, payloadEncoding);
    offset += 1;

    view.setUint32(offset, payloadRawLen, false);
    offset += 4;

    view.setUint16(offset, previewBytes.length, false);
    offset += 2;
    new Uint8Array(buffer, offset, previewBytes.length).set(previewBytes);
    offset += previewBytes.length;

    view.setUint16(offset, payloadBytes.length, false);
    offset += 2;
    new Uint8Array(buffer, offset, payloadBytes.length).set(payloadBytes);
    offset += payloadBytes.length;

    offset = writeAssetAttachments(view, buffer, offset, attachments);

    view.setUint32(offset, correlationId, false);
    if (parentVersion !== null) view.setBigInt64(offset + 4, parentVersion, false);
    return buffer;
  }

  function encodeUpdateAsset(convId, assetId, preview, payloadEncoding, payloadRawLen, payloadBytes, attachments, correlationId) {
    const previewBytes = assetTextEncoder.encode(preview);
    // Buffer: Opcode(2) + conv_id(8) + asset_id(8) + payload_encoding(1) + payload_raw_len(4)
    //       + preview_len(2) + preview + payload_len(2) + payload + attachments + correlation_id(4)
    const attachmentsSize = getAssetAttachmentsWireSize(attachments);
    const bufferSize =
      2 + 8 + 8 + 1 + 4 + 2 + previewBytes.length + 2 + payloadBytes.length + attachmentsSize + 4;

    const buffer = new ArrayBuffer(bufferSize);
    const view = new DataView(buffer);
    let offset = 0;

    view.setUint16(offset, Opcode.C_UpdateAsset, false);
    offset += 2;

    view.setBigUint64(offset, BigInt(convId), false);
    offset += 8;

    view.setBigUint64(offset, BigInt(assetId), false);
    offset += 8;

    view.setUint8(offset, payloadEncoding);
    offset += 1;

    view.setUint32(offset, payloadRawLen, false);
    offset += 4;

    view.setUint16(offset, previewBytes.length, false);
    offset += 2;
    new Uint8Array(buffer, offset, previewBytes.length).set(previewBytes);
    offset += previewBytes.length;

    view.setUint16(offset, payloadBytes.length, false);
    offset += 2;
    new Uint8Array(buffer, offset, payloadBytes.length).set(payloadBytes);
    offset += payloadBytes.length;

    offset = writeAssetAttachments(view, buffer, offset, attachments);

    view.setUint32(offset, correlationId, false);
    return buffer;
  }

  function encodeDeleteAsset(convId, assetId, correlationId) {
    // Buffer: Opcode(2) + conv_id(8) + asset_id(8) + correlation_id(4)
    const buffer = new ArrayBuffer(22);
    const view = new DataView(buffer);

    view.setUint16(0, Opcode.C_DeleteAsset, false);
    view.setBigUint64(2, BigInt(convId), false);
    view.setBigUint64(10, BigInt(assetId), false);
    view.setUint32(18, correlationId, false);
    return buffer;
  }

  function encodeGetAsset(convId, assetId, correlationId) {
    // Buffer: Opcode(2) + conv_id(8) + asset_id(8) + correlation_id(4)
    const buffer = new ArrayBuffer(22);
    const view = new DataView(buffer);

    view.setUint16(0, Opcode.C_GetAsset, false);
    view.setBigUint64(2, BigInt(convId), false);
    view.setBigUint64(10, BigInt(assetId), false);
    view.setUint32(18, correlationId, false);
    return buffer;
  }

  function encodeGetAssetsByIds(ids, fullContent, correlationId) {
    if (ids.length > 64) throw new RangeError('ID batch exceeds 64 records');
    const buffer = new ArrayBuffer(17 + ids.length * 8);
    const view = new DataView(buffer);
    view.setUint16(0, Opcode.C_GetAssetsByIDs, false);
    view.setBigUint64(2, 0n, false);
    view.setUint32(10, correlationId, false);
    view.setUint8(14, fullContent ? 1 : 0);
    view.setUint16(15, ids.length, false);
    ids.forEach((id, i) => view.setBigUint64(17 + 8 * i, id, false));
    return buffer;
  }

  function encodeListAssets(convId, assetType, fullContent, correlationId) {
    // Buffer: Opcode(2) + conv_id(8) + filter_by_type(1) + asset_type(2) + full_content(1) + correlation_id(4)
    const buffer = new ArrayBuffer(18);
    const view = new DataView(buffer);

    view.setUint16(0, Opcode.C_ListAssets, false);
    view.setBigUint64(2, BigInt(convId), false);
    view.setUint8(10, assetType !== null ? 1 : 0);
    view.setUint16(11, assetType !== null ? assetType : 0, false);
    view.setUint8(13, fullContent ? 1 : 0);
    view.setUint32(14, correlationId, false);
    return buffer;
  }

  function encodeListAssetsPaged(convId, assetType, fullContent, limit, cursorUpdatedAt, cursorAssetId, correlationId) {
    // Wire format diverges by cursor presence for compatibility with the server parser:
    // - has_cursor=1: opcode(2) + conv_id(8) + asset_type(2) + full_content(1) + limit(2)
    //               + has_cursor(1) + cursor_updated_at(8) + cursor_asset_id(8) + correlation_id(4)
    // - has_cursor=0: opcode(2) + conv_id(8) + asset_type(2) + full_content(1) + limit(2)
    //               + has_cursor(1) + correlation_id(4) + legacy_padding(8)
    const hasCursor = cursorUpdatedAt !== null && cursorAssetId !== null;
    const buffer = new ArrayBuffer(hasCursor ? 36 : 28);
    const view = new DataView(buffer);

    view.setUint16(0, Opcode.C_ListAssetsPaged, false);
    view.setBigUint64(2, BigInt(convId), false);
    view.setUint16(10, assetType, false);
    view.setUint8(12, fullContent ? 1 : 0);
    view.setUint16(13, limit, false);
    view.setUint8(15, hasCursor ? 1 : 0);
    if (hasCursor) {
      view.setBigInt64(16, BigInt(cursorUpdatedAt), false);
      view.setBigUint64(24, BigInt(cursorAssetId), false);
      view.setUint32(32, correlationId, false);
    } else {
      // correlation_id must be immediate when no cursor is present.
      view.setUint32(16, correlationId, false);
      view.setBigUint64(20, 0n, false);
    }
    return buffer;
  }

  function encodeListAssetsPagedByProject(project, convId, assetType, fullContent, limit, cursorUpdatedAt, cursorAssetId, correlationId) {
    const hasCursor = cursorUpdatedAt !== null && cursorAssetId !== null;
    const projectBytes = assetTextEncoder.encode(project);
    const baseSize = hasCursor ? 34 : 18; // opcode(2) + conv_id(8) + asset_type(2) + full_content(1) + limit(2) + has_cursor(1) + [cursor(16)] + project_len(2)
    const buffer = new ArrayBuffer(baseSize + projectBytes.length + 4);
    const view = new DataView(buffer);

    let offset = 0;
    view.setUint16(offset, Opcode.C_ListAssetsPagedByProject, false);
    offset += 2;
    view.setBigUint64(offset, BigInt(convId), false);
    offset += 8;
    view.setUint16(offset, assetType, false);
    offset += 2;
    view.setUint8(offset, fullContent ? 1 : 0);
    offset += 1;
    view.setUint16(offset, limit, false);
    offset += 2;
    view.setUint8(offset, hasCursor ? 1 : 0);
    offset += 1;
    if (hasCursor) {
      view.setBigInt64(offset, BigInt(cursorUpdatedAt), false);
      offset += 8;
      view.setBigUint64(offset, BigInt(cursorAssetId), false);
      offset += 8;
    }
    view.setUint16(offset, projectBytes.length, false);
    offset += 2;
    new Uint8Array(buffer).set(projectBytes, offset);
    offset += projectBytes.length;
    view.setUint32(offset, correlationId, false);
    return buffer;
  }

  function encodeListAssetsPagedByTag(tag, convId, assetType, fullContent, limit, cursorUpdatedAt, cursorAssetId, correlationId) {
    const hasCursor = cursorUpdatedAt !== null && cursorAssetId !== null;
    const tagBytes = assetTextEncoder.encode(tag);
    const baseSize = hasCursor ? 34 : 18;
    const buffer = new ArrayBuffer(baseSize + tagBytes.length + 4);
    const view = new DataView(buffer);

    let offset = 0;
    view.setUint16(offset, Opcode.C_ListAssetsPagedByTag, false);
    offset += 2;
    view.setBigUint64(offset, BigInt(convId), false);
    offset += 8;
    view.setUint16(offset, assetType, false);
    offset += 2;
    view.setUint8(offset, fullContent ? 1 : 0);
    offset += 1;
    view.setUint16(offset, limit, false);
    offset += 2;
    view.setUint8(offset, hasCursor ? 1 : 0);
    offset += 1;
    if (hasCursor) {
      view.setBigInt64(offset, BigInt(cursorUpdatedAt), false);
      offset += 8;
      view.setBigUint64(offset, BigInt(cursorAssetId), false);
      offset += 8;
    }
    view.setUint16(offset, tagBytes.length, false);
    offset += 2;
    new Uint8Array(buffer).set(tagBytes, offset);
    offset += tagBytes.length;
    view.setUint32(offset, correlationId, false);
    return buffer;
  }

  function encodeListNoteProjects(convId, correlationId) {
    const buffer = new ArrayBuffer(14); // opcode(2) + conv_id(8) + correlation_id(4)
    const view = new DataView(buffer);

    view.setUint16(0, Opcode.C_ListNoteProjects, false);
    view.setBigUint64(2, BigInt(convId), false);
    view.setUint32(10, correlationId, false);
    return buffer;
  }

  function encodeListNoteTags(convId, correlationId) {
    const buffer = new ArrayBuffer(14);
    const view = new DataView(buffer);

    view.setUint16(0, Opcode.C_ListNoteTags, false);
    view.setBigUint64(2, BigInt(convId), false);
    view.setUint32(10, correlationId, false);
    return buffer;
  }

  function encodePersonList(opcode, correlationId) {
    const buffer = new ArrayBuffer(14), view = new DataView(buffer);
    view.setUint16(0, opcode); view.setBigUint64(2, 0n); view.setUint32(10, correlationId);
    return buffer;
  }

  function encodeTicketQueryText(query) {
    return assetTextEncoder.encode(JSON.stringify(query));
  }

  function encodeCustomerSearchText(query) {
    return assetTextEncoder.encode(query ?? "");
  }

  function encodeTicketPage(bytes, correlationId) {
    const buffer = new ArrayBuffer(6 + bytes.length), view = new DataView(buffer);
    view.setUint16(0, Opcode.C_QueryTickets);
    view.setUint32(2, correlationId);
    new Uint8Array(buffer, 6).set(bytes);
    return buffer;
  }

  function encodeCustomerPage(convId, query, options, correlationId) {
    const buffer = new ArrayBuffer(27 + query.length);
    const view = new DataView(buffer);
    view.setUint16(0, Opcode.C_SearchCustomers);
    view.setBigUint64(2, BigInt(convId));
    view.setUint16(10, options.limit ?? 50);
    view.setBigUint64(12, options.afterId ?? 0n);
    view.setUint8(20, options.includeArchived ? 1 : 0);
    view.setUint16(21, query.length);
    new Uint8Array(buffer, 23, query.length).set(query);
    view.setUint32(23 + query.length, correlationId);
    return buffer;
  }

  return {
    MAX_PAYLOAD_LENGTH,
    PayloadEncoding,
    encodeAssetPayloadForWire,
    decodeAssetPayloadFromWire,
    encodeCreateAsset,
    encodeUpdateAsset,
    encodeDeleteAsset,
    encodeGetAsset,
    encodeGetAssetsByIds,
    encodeListAssets,
    encodeListAssetsPaged,
    encodeListAssetsPagedByProject,
    encodeListAssetsPagedByTag,
    encodeListNoteProjects,
    encodeListNoteTags,
    encodePersonList,
    encodeTicketQueryText,
    encodeCustomerSearchText,
    encodeTicketPage,
    encodeCustomerPage,
  };
});
