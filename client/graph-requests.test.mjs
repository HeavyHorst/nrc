import test from "node:test";
import assert from "node:assert/strict";
import graph from "./protocol-js/graph-requests.js";

const room = 0x0102030405060708n;
const a = 0xf1f2f3f4f5f6f7f8n;
const b = 0xe1e2e3e4e5e6e7e8n;
const id = 0x81828384;

for (const [name, args, opcode, body] of [
  ["createEdge", [1, a, 2, b, 7], "0028", "0001 f1f2f3f4f5f6f7f8 0002 e1e2e3e4e5e6e7e8 0007"],
  ["deleteEdge", [a], "0029", "f1f2f3f4f5f6f7f8"],
  ["listEdges", [2, a], "002a", "0002 f1f2f3f4f5f6f7f8"],
  ["listAllEdges", [], "002b", ""],
  ["listAllEdgesPaged", [512, b], "0035", "0200 e1e2e3e4e5e6e7e8"],
  ["listEdgesPaged", [2, a, 512, b], "0036", "0002 f1f2f3f4f5f6f7f8 0200 e1e2e3e4e5e6e7e8"],
  ["graphQuery", [1, a, 4, 0x1234, 2, 3], "002c", "0001 f1f2f3f4f5f6f7f8 04 1234 02 03"],
  ["shortestPath", [1, a, 2, b, 0x1234, 2, 4, 3], "002d", "0001 f1f2f3f4f5f6f7f8 0002 e1e2e3e4e5e6e7e8 1234 02 04 03"],
  ["degreeQuery", [512, 2, 0x1234], "002e", "0200 0002 1234"],
  ["commonNeighbors", [1, a, 2, b, 0x1234, 2], "002f", "0001 f1f2f3f4f5f6f7f8 0002 e1e2e3e4e5e6e7e8 1234 02"],
]) {
  test(`${name} encodes a complete big-endian frame`, () => {
    const frame = graph[name](room, ...args, id);
    assert.equal(Buffer.from(frame).toString("hex"), `${opcode}0102030405060708${body}81828384`.replaceAll(" ", ""));
  });
}

test("slice continuation includes a signed sort timestamp, UTF-8 filters and group extension", () => {
  const frame = graph.listSlices(room, 100, id, { closed: true, sortAt: -2n, sliceId: a },
    { owner: "", query: " £ ", project: "é", group: b }, true);
  assert.equal(Buffer.from(frame).toString("hex"), [
    "0038", "0102030405060708", "01", "01", "0000", "01", "0002c2a3", "0064",
    "01", "01", "fffffffffffffffe", "f1f2f3f4f5f6f7f8", "81828384", "0002c3a9", "07", "e1e2e3e4e5e6e7e8",
  ].join(""));
});
