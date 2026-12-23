package workspace_db

import pr "../protocol"
import sql "../sqlite"
import "core:c"
import "core:encoding/endian"
import "core:fmt"

Create_Task_Error :: enum {
	None,
	Invalid_Task,
	Column_Full,
	Operation_Conflict,
}

// Called inside the executor's write transaction. All reads and writes,
// including both sequence floors and history, commit or roll back together.
// The task is owned by the job, not a worker receive buffer.
create_task :: proc(store: ^Store, workspace: string, task: ^pr.Task, subject: string, operation_id := [16]byte{}, replayed: ^bool = nil) -> (c.int, Create_Task_Error) {
	if replayed != nil do replayed^ = false
	if sql.get_autocommit(store.db) != 0 do return sql.MISUSE, .None
	if task.conv_id != pr.WORKSPACE_DATA_ID || len(task.title) == 0 do return sql.CONSTRAINT, .Invalid_Task
	// Verify that the post-commit ACK is representable before changing anything.
	size := pr.getSizeTaskCreated({task = task^})
	if size > pr.MAX_PROTOCOL_PAYLOAD_SIZE do return sql.TOOBIG, .Invalid_Task
	buffer := make([]byte, size)
	defer delete(buffer)
	// Reuse the validated ACK encoding. Exclude server-assigned fields that
	// differ between attempts; restore them from the original receipt on a hit.
	input := task^
	input.id, input.order_index, input.created_at, input.updated_at = 0, 0, 0, 0
	keyed := operation_id != [16]byte{}
	attachments: [pr.MAX_ATTACHMENTS_PER_TASK]pr.Attachment
	upload_times: [pr.MAX_ATTACHMENTS_PER_TASK * 8]byte
	if keyed {
		if len(task.created_by) > pr.MAX_USERNAME_LENGTH || len(task.attachments) > len(attachments) do return sql.CONSTRAINT, .Invalid_Task
		// A subject can change its display name. Uploading the same content
		// again also gives it a fresh timestamp, but the file ID stays stable.
		input.created_by = nil
		input.attachments = attachments[:len(task.attachments)]
		copy(input.attachments, task.attachments)
		for &att, i in input.attachments {
			endian.put_u64(upload_times[i*8:], .Big, u64(att.uploaded_at))
			att.uploaded_at = 0
		}
	}
	n := pr.serializeTaskCreated({task = input}, buffer)
	if n < 0 do return sql.CONSTRAINT, .Invalid_Task
	key: Operation_Key
	defer delete(key.principal)
	metadata: [20 + pr.MAX_USERNAME_LENGTH + pr.MAX_ATTACHMENTS_PER_TASK * 8]byte
	if keyed {
		key = operation_key(workspace, subject, string(task.created_by), operation_id, .C_CreateTask, buffer[:n])
		result, rc := lookup_operation(store, &key, metadata[:])
		if rc == sql.CONSTRAINT do return rc, .Operation_Conflict
		if rc != sql.OK do return rc, .None
		if len(result) != 0 {
			if len(result) < 20 do return sql.CORRUPT, .None
			length, _ := endian.get_u16(result[18:], .Big)
			if length > pr.MAX_USERNAME_LENGTH || len(result) != 20 + int(length) + len(task.attachments)*8 do return sql.CORRUPT, .None
			task.id, _ = endian.get_u64(result, .Big)
			created, _ := endian.get_u64(result[8:], .Big)
			task.created_at = i64(created)
			task.updated_at = task.created_at
			task.order_index, _ = endian.get_u16(result[16:], .Big)
			creator := result[20:20+length]
			times := result[20+length:]
			if string(creator) != string(task.created_by) {
				owned, err := make([]byte, len(creator))
				if err != nil do return sql.NOMEM, .None
				copy(owned, creator)
				delete(task.created_by)
				task.created_by = owned
			}
			for &att, i in task.attachments {
				stamp, _ := endian.get_u64(times[i*8:], .Big)
				att.uploaded_at = i64(stamp)
			}
			if replayed != nil do replayed^ = true
			return sql.OK, .None
		}
	}
	statement, rc := prepare(store, "SELECT coalesce(max(order_index)+1,0) FROM tasks WHERE workspace=?1 AND status=?2")
	if rc != sql.OK do return rc, .None
	defer sql.finalize(statement)
	if rc = sql.bind_bytes(statement, 1, transmute([]byte)workspace); rc != sql.OK do return rc, .None
	if rc = sql.bind_int64(statement, 2, i64(task.status)); rc != sql.OK do return rc, .None
	if rc = sql.step(statement); rc != sql.ROW do return rc, .None
	order := sql.column_int64(statement, 0)
	if order > i64(max(u16)) do return sql.FULL, .Column_Full
	task.order_index = u16(order)
	task.id, rc = next_id(store)
	if rc != sql.OK do return rc, .None
	if rc = put_task(store, workspace, task); rc != sql.OK do return rc, .None
	if keyed {
		endian.put_u64(metadata[:], .Big, task.id)
		endian.put_u64(metadata[8:], .Big, u64(task.created_at))
		endian.put_u16(metadata[16:], .Big, task.order_index)
		endian.put_u16(metadata[18:], .Big, u16(len(task.created_by)))
		end := 20 + copy(metadata[20:], task.created_by)
		end += copy(metadata[end:], upload_times[:len(task.attachments)*8])
		if rc = record_operation(store, &key, metadata[:end]); rc != sql.OK do return rc, .None
	}
	return append_task_created_history(store, workspace, task, subject), .None
}

append_task_created_history :: proc(store: ^Store, workspace: string, task: ^pr.Task, subject: string, system_unblock := false) -> c.int {
	entity_text := fmt.aprintf("%d", task.id); defer delete(entity_text)
	timestamp := fmt.aprintf("%d", task.created_at); defer delete(timestamp)
	label := pr.history_short_label(string(task.title), context.allocator); defer delete(label)
	actor_id := subject
	service_actor := ""
	defer delete(service_actor)
	if actor_id == "" {service_actor = fmt.aprintf("service:%s", string(task.created_by)); actor_id = service_actor}
	fields := pr.TASK_CREATED_HISTORY_FIELDS
	count := len(fields)
	if system_unblock {
		for field, i in fields {if field == "blocked_by" {copy(fields[i:], fields[i + 1:]); count -= 1; break}}
	}
	event := pr.History_Event {
		timestamp    = timestamp,
		actor_id     = actor_id,
		actor_name   = string(task.created_by),
		entity_type  = "task",
		entity_id    = entity_text,
		entity_label = label,
		action       = "created",
		fields       = fields[:count],
	}
	if rc := append_history_event(store, workspace, event, {1, task.id}); rc != sql.OK do return rc
	if system_unblock {
		event.actor_id = "system"; event.actor_name = "System"; event.action = "updated"; event.fields = {"blocked_by"}
		return append_history_event(store, workspace, event, {1, task.id})
	}
	return sql.OK
}
