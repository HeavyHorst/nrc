package main

import "core:c"
import "core:encoding/endian"
import pr "protocol"
import sql "sqlite"
import db "workspace_db"

// Only the correlation and upload timestamps belong to the attempt. Use the
// production codecs so that optional parent versions and projects stay bound.
sqlite_operation_key :: proc(r: ^db.Request) -> (key: db.Operation_Key, correlation: u32, rc: c.int) {
	if len(r.body) < 4 do return {}, 0, sql.CONSTRAINT
	attachments: [pr.MAX_ATTACHMENTS_PER_TASK]pr.Attachment
	buf: []byte
	defer delete(buf)
	n: int
	#partial switch r.opcode {
	case .C_CreateAsset:
		q, err := pr.parseCreateAssetRequest(r.body, attachments[:])
		if err != nil || q.portal_proof.service_key != "" do return {}, 0, sql.CONSTRAINT
		correlation, q.correlation_id = q.correlation_id, 0
		for &a in q.attachments do a.uploaded_at = 0
		buf = make([]byte, pr.getSizeCreateAssetRequest(q))
		n = pr.serializeCreateAssetRequest(q, buf)
	case .C_UpdateAsset:
		q, err := pr.parseUpdateAssetRequest(r.body, attachments[:])
		if err != nil do return {}, 0, sql.CONSTRAINT
		correlation, q.correlation_id = q.correlation_id, 0
		for &a in q.attachments do a.uploaded_at = 0
		buf = make([]byte, pr.getSizeUpdateAssetRequest(q))
		n = pr.serializeUpdateAssetRequest(q, buf)
	case .C_UpdateTask:
		q, err := pr.parseUpdateTaskRequest(r.body, attachments[:])
		if err != nil do return {}, 0, sql.CONSTRAINT
		correlation, q.correlation_id = q.correlation_id, 0
		for &a in q.attachments do a.uploaded_at = 0
		buf = make([]byte, pr.getSizeUpdateTaskRequest(q))
		n = pr.serializeUpdateTaskRequest(q, buf)
	case:
		offset := len(r.body) - 4
		if r.opcode == .C_ApplyTransaction {
			if len(r.body) < 8 do return {}, 0, sql.CONSTRAINT
			offset = 4
		} else if !pr.operation_replay_opcode(r.opcode) do return {}, 0, sql.CONSTRAINT
		correlation, _ = endian.get_u32(r.body[offset:], .Big)
		return db.operation_key(r.workspace, r.subject, r.actor, r.operation_id, r.opcode, r.body, offset, r.if_updated_at), correlation, sql.OK
	}
	if n != len(buf) do return {}, 0, sql.CONSTRAINT
	return db.operation_key(r.workspace, r.subject, r.actor, r.operation_id, r.opcode, buf, if_updated_at = r.if_updated_at), correlation, sql.OK
}

// The executor encloses both the domain write and its receipt in the same
// savepoint. A hit emits only the requester's ACK, never subscriber events.
sqlite_execute_operation :: proc(store: ^db.Store, r: ^db.Request, output: ^db.Command_Output) -> c.int {
	key, correlation, rc := sqlite_operation_key(r)
	if rc != sql.OK do return rc
	defer delete(key.principal)
	buffer: db.Operation_Result
	saved, status := db.lookup_operation(store, &key, buffer[:])
	if status == sql.CONSTRAINT do return sqlite_error_response(output, r.opcode, correlation, "Operation ID already used with different data")
	if status != sql.OK do return status
	if len(saved) != 0 {
		if r.opcode == .C_ApplyTransaction {
			op, _ := endian.get_u16(saved, .Big)
			count, _ := endian.get_u16(r.body[2:], .Big)
			if op != u16(pr.Opcode.S_TransactionResult) ||
			   saved[2] != pr.TRANSACTION_WIRE_VERSION ||
			   saved[3] != 0 ||
			   len(saved) != pr.getSizeTransactionResult(int(count)) ||
			   string(saved[10:12]) != string(r.body[2:4]) {
				return sql.CORRUPT
			}
			buf, err := db.command_frame(output, len(saved))
			if err != sql.OK do return err
			copy(buf, saved)
			endian.put_u32(buf[4:], .Big, correlation)
			return sql.OK
		}
		id, _ := endian.get_u64(saved, .Big)
		if len(saved) != 8 || id == 0 do return sql.CORRUPT
		buf, err := db.command_frame(output, 16)
		if err != sql.OK do return err
		return pr.serializeOperationReplay(r.opcode, id, correlation, buf) == len(buf) ? sql.OK : sql.CONSTRAINT
	}
	if rc = sqlite_dispatch_command(store, r, output); rc != sql.OK do return rc
	if r.opcode == .C_ApplyTransaction {
		// sqlite_apply_transaction appends the result after all event frames.
		result := output.frames[output.count - 1].payload
		if result[3] != u8(pr.TransactionResultStatus.Committed) do return sql.OK
		return db.record_operation(store, &key, result)
	}
	if output.entity_id == 0 do return sql.OK
	endian.put_u64(buffer[:], .Big, output.entity_id)
	return db.record_operation(store, &key, buffer[:8])
}
