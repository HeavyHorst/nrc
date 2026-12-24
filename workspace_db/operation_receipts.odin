package workspace_db

import pr "../protocol"
import sql "../sqlite"
import "core:c"
import "core:crypto/sha2"
import "core:encoding/endian"
import "core:fmt"

// Receipts survive deletion. Keep IDs and ACK metadata, never a copy of a
// document, comment or task body. A transaction result is the largest receipt.
Operation_Result :: [12 + 10 * pr.MAX_TRANSACTION_OPERATIONS]byte
Operation_Key :: struct {
	workspace, principal: string,
	id:                   [16]byte,
	opcode:               pr.Opcode,
	fingerprint:          [32]byte,
}

operation_key :: proc(
	workspace, subject, actor: string,
	id: [16]byte,
	opcode: pr.Opcode,
	body: []byte,
	correlation_offset := -1,
	if_updated_at: i64 = 0,
) -> (
	key: Operation_Key,
) {
	key.workspace = workspace
	key.principal = subject != "" ? fmt.aprintf("u:%s", subject) : fmt.aprintf("s:%s", actor)
	key.id = id
	key.opcode = opcode
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	// Keep legacy receipts byte-compatible. Guarded commands are workspace
	// scoped, so their canonical body otherwise starts with eight zero bytes.
	if if_updated_at != 0 {
		prefix: [10]byte
		endian.put_u16(prefix[:], .Big, 0xffff)
		endian.put_u64(prefix[2:], .Big, u64(if_updated_at))
		sha2.update(&ctx, prefix[:])
	}
	if correlation_offset < 0 {
		sha2.update(&ctx, body)
	} else {
		// Keep the position of optional trailers in the digest.
		zero: [4]byte
		sha2.update(&ctx, body[:correlation_offset])
		sha2.update(&ctx, zero[:])
		sha2.update(&ctx, body[correlation_offset + 4:])
	}
	sha2.final(&ctx, key.fingerprint[:])
	return
}

@(private)
bind_operation :: proc(stmt: ^sql.Statement, key: ^Operation_Key) -> c.int {
	if rc := sql.bind_bytes(stmt, 1, transmute([]byte)key.workspace); rc != sql.OK do return rc
	if rc := sql.bind_bytes(stmt, 2, transmute([]byte)key.principal); rc != sql.OK do return rc
	return sql.bind_bytes(stmt, 3, key.id[:])
}

lookup_operation :: proc(store: ^Store, key: ^Operation_Key, buffer: []byte) -> (result: []byte, rc: c.int) {
	if sql.get_autocommit(store.db) != 0 do return nil, sql.MISUSE
	stmt, status := prepare(store, `SELECT opcode,fingerprint,result FROM operation_receipts
		WHERE workspace=?1 AND principal=?2 AND operation_id=?3`)
	if status != sql.OK do return nil, status
	defer sql.finalize(stmt)
	if rc = bind_operation(stmt, key); rc != sql.OK do return nil, rc
	rc = sql.step(stmt)
	if rc == sql.DONE do return nil, sql.OK
	if rc != sql.ROW do return nil, rc
	if sql.column_int64(stmt, 0) != i64(key.opcode) || string(sql.column_bytes_view(stmt, 1)) != string(key.fingerprint[:]) {
		return nil, sql.CONSTRAINT
	}
	value := sql.column_bytes_view(stmt, 2)
	if len(value) < 8 || len(value) > len(buffer) do return nil, sql.CORRUPT
	return buffer[:copy(buffer, value)], sql.OK
}

record_operation :: proc(store: ^Store, key: ^Operation_Key, result: []byte) -> c.int {
	if sql.get_autocommit(store.db) != 0 do return sql.MISUSE
	stmt, rc := prepare(store, `INSERT INTO operation_receipts
		(workspace,principal,operation_id,fingerprint,opcode,result) VALUES(?1,?2,?3,?4,?5,?6)`)
	if rc != sql.OK do return rc
	defer sql.finalize(stmt)
	if rc = bind_operation(stmt, key); rc != sql.OK do return rc
	if rc = sql.bind_bytes(stmt, 4, key.fingerprint[:]); rc != sql.OK do return rc
	if rc = sql.bind_int64(stmt, 5, i64(key.opcode)); rc != sql.OK do return rc
	if rc = sql.bind_bytes(stmt, 6, result); rc != sql.OK do return rc
	rc = sql.step(stmt)
	return rc == sql.DONE ? sql.OK : rc
}
