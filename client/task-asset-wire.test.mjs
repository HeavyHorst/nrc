import test from "node:test";
import assert from "node:assert/strict";
import task from "./protocol-js/task-requests.js";
import asset from "./protocol-js/asset-requests.js";

const hex = frame => Buffer.from(frame).toString("hex");

test("assignee list is a whole workspace-scoped frame with an unsigned big-endian correlation", () => {
  const request = task.encodeListTaskAssignees(0xfedcba98);
  assert.ok(request instanceof ArrayBuffer);
  assert.equal(hex(request), "00390000000000000000fedcba98");
});

test("task update preserves unchanged attachments, clear sentinels, UTF-8 fields and full-width IDs", () => {
  const request = task.encodeUpdateTask(0n, 0x8000000000000001n, "é", "", 2, "李", 255, 255,
    "", -1n, 0xffffffffffffffffn, null, "P", 0xfedcba98);
  assert.equal(hex(request), ["0015", "0000000000000000", "8000000000000001", "0002c3a9", "0000",
    "02", "0003e69d8e", "ffff", "0000", "ffffffffffffffff", "ffffffffffffffff", "ffff", "fedcba98", "000150"].join(""));
});

test("asset creation writes the parent version only when supplied", () => {
  const args = [0n, 5, 0, 0n, '', 0, 0, new Uint8Array(), [], 0xfedcba98];
  const plain = asset.encodeCreateAsset(...args);
  assert.equal(plain.byteLength, 37);
  assert.equal(new DataView(plain).getUint32(33), 0xfedcba98);
  assert.equal(hex(asset.encodeCreateAsset(...args, null)), hex(plain));
  assert.equal(hex(asset.encodeCreateAsset(...args, 0x123456789abcdefn)), hex(plain) + '0123456789abcdef');
});

test("asset page without a cursor keeps its legacy zero padding after the correlation", () => {
  assert.equal(hex(asset.encodeListAssetsPaged(0n, 5, false, 50, null, null, 0xfedcba98)),
    ["0023", "0000000000000000", "0005", "00", "0032", "00", "fedcba98", "0000000000000000"].join(""));
  assert.equal(hex(asset.encodeListAssetsPaged(0n, 5, true, 50, -1n, 0xffffffffffffffffn, 0xfedcba98)),
    ["0023", "0000000000000000", "0005", "01", "0032", "01", "ffffffffffffffff", "ffffffffffffffff", "fedcba98"].join(""));
});

test("payload lengths refer to decoded bytes, not characters or compressed length", () => {
  const utf8 = new TextEncoder().encode("hé");
  const codec = { compress: () => Uint8Array.of(42), decompress: () => utf8 };
  const { payloadEncoding, payloadRawLen, payloadBytes } = asset.encodeAssetPayloadForWire("hé", codec);
  assert.equal(payloadEncoding, 1);
  assert.equal(payloadRawLen, 3);
  assert.equal(asset.decodeAssetPayloadFromWire(payloadEncoding, payloadRawLen, payloadBytes, codec), "hé");
  assert.throws(() => asset.decodeAssetPayloadFromWire(payloadEncoding, 1, payloadBytes, codec), /length mismatch/);
});
