package main

import "core:c"
import "core:crypto/sha2"
import "core:encoding/base64"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"
import pr "protocol"
import sql "sqlite"
import db "workspace_db"

CHRONICLE_LEASE :: i64(5 * 60 * 1_000_000_000)
CHRONICLE_DAY :: i64(24 * 60 * 60 * 1_000_000_000)

SQLite_Chronicle_Input :: struct {
	source_id, note_id, captured_at, expires_at, before_version, after_version: string,
	actor_id, actor_name, before_hash, after_hash:                              string,
	operation, attempts:                                                        i64,
	before_present, after_present:                                              bool,
	lengths:                                                                    [6]i64,
}
SQLite_Chronicle_Entry :: struct {
	generation, note_id, created_at, first_at, last_at:         string,
	sources:                                                    []string,
	note_title, summary, model, prompt_version, schema_version: string,
	source_available:                                           bool,
}
SQLite_Chronicle_Gap :: struct {
	first_source, last_source, note_id, first_at, last_at: string,
	note_title, reason:                                    string,
	input_count:                                           i64,
	source_available:                                      bool,
}
SQLite_Chronicle_Response :: struct {
	status:                                                           string,
	error:                                                            string `json:"error,omitempty"`,
	epoch, generation, lease_until, note_id, cursor, deleted_through: string,
	enabled, more:                                                    bool,
	pending, raw_bytes, calls, input_tokens, output_tokens:           i64,
	sources:                                                          []string,
	inputs:                                                           []SQLite_Chronicle_Input,
	entries:                                                          []SQLite_Chronicle_Entry,
	gaps:                                                             []SQLite_Chronicle_Gap,
	can_delete:                                                       bool,
	processing, failed, acknowledged, gap_count, expired:             i64,
	chunk, summary:                                                   string,
}
SQLite_Chronicle_Workspace :: struct {
	enabled:                             bool,
	epoch, disabled, pending, raw_bytes: i64,
	generation:                          u64,
}
// Values are persisted in chronicle_jobs.state. Publication is independent:
// a terminal outcome may wait behind an earlier unresolved source.
SQLite_Chronicle_Job_State :: enum i64 {
	Claimed      = 0,
	Committed    = 1,
	Acknowledged = 2,
	Deleted      = 3,
	Gap          = 4,
}
SQLite_Chronicle_Publication :: enum {
	Unpublished,
	Published,
}
SQLite_Chronicle_Job :: struct {
	epoch, lease_until, reserved, input_tokens, output_tokens: i64,
	reservation_day:                                           i64,
	owner, consumer, result_hash, summary:                     string,
	state:                                                     SQLite_Chronicle_Job_State,
	publication:                                               SQLite_Chronicle_Publication,
}

sqlite_chronicle_receipt_status :: proc(state: SQLite_Chronicle_Job_State, publication: SQLite_Chronicle_Publication) -> string {
	if publication == .Unpublished do return "staged"
	#partial switch state {
	case .Committed:
		return "committed"
	case .Acknowledged:
		return "acknowledged"
	case .Gap:
		return "gap"
	}
	unreachable()
}

// Only the authenticated worker can supply Request.chronicle_access. The same
// check is repeated in the executor; client JSON never supplies capabilities.
process_chronicle :: proc(c: ^NRC_Connection, body: []byte) {
	_, correlation, err := pr.parseChronicleEnvelope(body)
	if err != nil {send_error_response(c, .C_Chronicle, "Invalid chronicle envelope", correlation); return}
	worker_db_submit_command(c, .C_Chronicle, body, correlation)
}

sqlite_chronicle_statement :: proc(store: ^db.Store, query: cstring, workspace: string, values: []SQLite_Projection_Value) -> (s: ^sql.Statement, rc: c.int) {
	rc = sql.prepare_v2(store.db, query, -1, &s, nil)
	if rc != sql.OK do return
	rc = sql.bind_bytes(s, 1, transmute([]byte)workspace)
	for value, i in values {
		if rc != sql.OK do break
		switch v in value {
		case string:
			rc = sql.bind_bytes(s, c.int(i + 2), transmute([]byte)v)
		case i64:
			rc = sql.bind_int64(s, c.int(i + 2), v)
		case u64:
			rc = sql.bind_id(s, c.int(i + 2), v)
		}
	}
	if rc != sql.OK {sql.finalize(s); s = nil}
	return
}
sqlite_chronicle_execute :: proc(store: ^db.Store, query: cstring, workspace: string, values: []SQLite_Projection_Value) -> c.int {
	s, rc := sqlite_chronicle_statement(store, query, workspace, values)
	if rc != sql.OK do return rc
	defer sql.finalize(s)
	rc = sql.step(s)
	return rc == sql.DONE ? sql.OK : rc
}
sqlite_chronicle_hex :: proc(bytes: []byte) -> string {
	result := make([]byte, len(bytes) * 2)
	digits := "0123456789abcdef"
	for b, i in bytes {result[i * 2] = digits[b >> 4]; result[i * 2 + 1] = digits[b & 15]}
	return string(result)
}
sqlite_chronicle_hash :: proc(bytes: []byte) -> [32]byte {
	h: sha2.Context_256
	sha2.init_256(&h); sha2.update(&h, bytes)
	result: [32]byte
	sha2.final(&h, result[:])
	return result
}
sqlite_chronicle_reply :: proc(output: ^db.Command_Output, correlation: u32, response: SQLite_Chronicle_Response, allocator: mem.Allocator) -> c.int {
	payload, err := json.marshal(response)
	if err != nil do return sql.ERROR
	// Command frames outlive this handler and its scratch arena.
	context.allocator = allocator
	buf, rc := db.command_frame(output, 6 + len(payload))
	if rc != sql.OK do return rc
	endian.put_u16(buf, .Big, u16(pr.Opcode.S_Chronicle)); endian.put_u32(buf[2:], .Big, correlation)
	copy(buf[6:], payload)
	return sql.OK
}

sqlite_execute_chronicle :: proc(store: ^db.Store, request: ^db.Request, output: ^db.Command_Output) -> c.int {
	if store.read_only || sql.get_autocommit(store.db) != 0 do return sql.MISUSE
	output_allocator := context.allocator
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil do return sql.NOMEM
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	q, correlation, err := pr.parseChronicleRequest(request.body)
	r := SQLite_Chronicle_Response {
		status = "invalid",
	}
	if err != nil do return sqlite_chronicle_reply(output, correlation, r, output_allocator)
	read := q.op == "history" || q.op == "status" || q.op == "gaps"
	admin := q.op == "delete" || q.op == "requeue"
	needed := read ? pr.CHRONICLE_ACCESS_READ : (admin ? pr.CHRONICLE_ACCESS_DELETE : pr.CHRONICLE_ACCESS_SERVICE)
	if request.chronicle_access & needed == 0 || request.subject == "" {
		r.status = "forbidden"
		return sqlite_chronicle_reply(output, correlation, r, output_allocator)
	}
	if !read && !admin && q.consumer != pr.CHRONICLE_CONSUMER_VERSION do return sqlite_chronicle_reply(output, correlation, r, output_allocator)
	// Use trusted execution time, never the worker admission timestamp or JSON.
	now := nrc_time_unix_nanos()
	w: SQLite_Chronicle_Workspace
	s, rc := sqlite_chronicle_statement(
		store,
		`SELECT enabled,epoch,disabled_through_epoch,pending_inputs,raw_bytes,claim_generation
 FROM chronicle_workspaces WHERE workspace=?1`,
		request.workspace,
		nil,
	)
	if rc != sql.OK do return rc
	defer sql.finalize(s)
	rc = sql.step(s)
	if rc != sql.ROW && rc != sql.DONE do return rc
	if rc == sql.ROW {
		w.enabled = sql.column_int64(s, 0) == 1; w.epoch = sql.column_int64(s, 1); w.disabled = sql.column_int64(s, 2)
		w.pending = sql.column_int64(s, 3); w.raw_bytes = sql.column_int64(s, 4)
		w.generation, rc = sql.column_id(s, 5); if rc != sql.OK do return rc
	}
	if rc = sql.reset(s); rc != sql.OK do return rc
	r.epoch = fmt.aprintf("%d", w.epoch); r.enabled = w.enabled; r.pending = w.pending; r.raw_bytes = w.raw_bytes
	switch q.op {
	case "status":
		r.can_delete = request.chronicle_access & pr.CHRONICLE_ACCESS_DELETE != 0
		if rc = sqlite_chronicle_status(store, request.workspace, q, w, now, &r); rc != sql.OK do return rc
		r.status = "ok"
		budget, budget_rc := sqlite_chronicle_statement(
			store,
			"SELECT calls,input_tokens,output_tokens FROM chronicle_budgets WHERE workspace=?1 AND day=?2",
			request.workspace,
			{now / CHRONICLE_DAY},
		)
		if budget_rc != sql.OK do return budget_rc
		defer sql.finalize(budget)
		rc = sql.step(budget)
		if rc ==
		   sql.ROW {r.calls = sql.column_int64(budget, 0); r.input_tokens = sql.column_int64(budget, 1); r.output_tokens = sql.column_int64(budget, 2)} else if rc != sql.DONE do return rc
		rc = sql.OK
	case "history":
		rc = sqlite_chronicle_history(store, request.workspace, q, &r)
	case "gaps":
		rc = sqlite_chronicle_gaps(store, request.workspace, q, &r)
	case "requeue":
		if !w.enabled {r.status = "disabled"; break}
		source, _ := strconv.parse_u64(q.sources[0])
		// Release only the permanent pause. Attempts, TTL and budget survive.
		update, update_rc := sqlite_chronicle_statement(
			store,
			`UPDATE chronicle_inputs SET retry_at=0 WHERE workspace=?1 AND source_id=?2
 AND state=0 AND retry_at=expires_at AND expires_at>?3 AND epoch>?4 RETURNING note_id`,
			request.workspace,
			{source, now, w.disabled},
		)
		if update_rc != sql.OK do return update_rc
		defer sql.finalize(update)
		rc = sql.step(update)
		if rc == sql.DONE {r.status = "not_parked"; rc = sql.OK; break}
		if rc != sql.ROW do return rc
		note, note_rc := sql.column_id(update, 0); if note_rc != sql.OK do return note_rc
		if rc = sql.step(update); rc != sql.DONE do return rc
		rc = sql.OK
		r.status = "requeued"; r.sources = q.sources; r.note_id = fmt.aprintf("%d", note)
	case "delete":
		if q.note_id == "" || q.note_id == "0" do break
		if w.epoch == 0 {r.status = "deleted"; r.deleted_through = "0"; break}
		rc = sqlite_chronicle_delete(store, request.workspace, q, now, &r)
	case "list", "claim":
		if q.limit == 0 || q.limit > 32 do break
		if !w.enabled {r.status = "disabled"; break}
		if rc = db.cleanup_chronicle_batch(store, now); rc != sql.OK do return rc
		if rc = db.publish_chronicle(store, request.workspace); rc != sql.OK do return rc
		if q.op ==
		   "list" {rc = sqlite_chronicle_list(store, request.workspace, q, w, now, &r)} else {rc = sqlite_chronicle_claim(store, request, q, w, now, &r)}
	case "chunk", "reserve", "commit", "retry":
		rc = sqlite_chronicle_job_command(store, request, q, w, now, &r)
	}
	if rc != sql.OK do return rc
	return sqlite_chronicle_reply(output, correlation, r, output_allocator)
}

sqlite_chronicle_list :: proc(
	store: ^db.Store,
	workspace: string,
	q: pr.Chronicle_Request,
	w: SQLite_Chronicle_Workspace,
	now: i64,
	r: ^SQLite_Chronicle_Response,
) -> c.int {
	cursor, _ := strconv.parse_u64(q.cursor)
	s, rc := sqlite_chronicle_statement(
		store,
		`SELECT i.source_id,i.note_id,i.captured_at,i.expires_at,i.before_version,i.after_version,
 i.actor_id,i.actor_name,i.before_hash,i.after_hash,i.operation,i.attempts,i.before_present,i.after_present,
 length(r.before_title),length(r.before_format),length(r.before_body),length(r.after_title),length(r.after_format),length(r.after_body)
 FROM chronicle_inputs i INDEXED BY chronicle_pending_order JOIN chronicle_raw r USING(workspace,source_id)
 WHERE i.workspace=?1 AND i.state=0 AND i.source_id>?2 AND i.expires_at>?3 AND i.epoch>?4 AND i.retry_at!=i.expires_at
 AND NOT EXISTS(SELECT 1 FROM chronicle_job_inputs ji INDEXED BY chronicle_job_input_source CROSS JOIN chronicle_jobs j USING(workspace,generation)
 WHERE ji.workspace=i.workspace AND ji.source_id=i.source_id AND j.state=0 AND j.epoch=?6 AND j.lease_until>?3)
 ORDER BY i.source_id LIMIT ?5`,
		workspace,
		{cursor, now, w.disabled, i64(q.limit) + 1, w.epoch},
	)
	if rc != sql.OK do return rc
	defer sql.finalize(s)
	rows := make([dynamic]SQLite_Chronicle_Input)
	for {
		rc = sql.step(s); if rc == sql.DONE do break
		if rc != sql.ROW do return rc
		if len(rows) == int(q.limit) {r.more = true; break}
		row: SQLite_Chronicle_Input
		id, id_rc := sql.column_id(s, 0); if id_rc != sql.OK do return id_rc
		note, note_rc := sql.column_id(s, 1); if note_rc != sql.OK do return note_rc
		row.source_id = fmt.aprintf("%d", id); row.note_id = fmt.aprintf("%d", note)
		row.captured_at = fmt.aprintf("%d", sql.column_int64(s, 2)); row.expires_at = fmt.aprintf("%d", sql.column_int64(s, 3))
		row.before_version = fmt.aprintf("%d", sql.column_int64(s, 4)); row.after_version = fmt.aprintf("%d", sql.column_int64(s, 5))
		row.actor_id = strings.clone(string(sql.column_bytes_view(s, 6))); row.actor_name = strings.clone(string(sql.column_bytes_view(s, 7)))
		row.before_hash = sqlite_chronicle_hex(sql.column_bytes_view(s, 8)); row.after_hash = sqlite_chronicle_hex(sql.column_bytes_view(s, 9))
		row.operation = sql.column_int64(s, 10); row.attempts = sql.column_int64(s, 11)
		row.before_present = sql.column_int64(s, 12) == 1; row.after_present = sql.column_int64(s, 13) == 1
		for &length, i in row.lengths do length = sql.column_int64(s, c.int(14 + i))
		append(&rows, row); r.cursor = row.source_id
	}
	r.inputs = rows[:]; r.status = "ok"
	return sql.OK
}

sqlite_chronicle_claim :: proc(
	store: ^db.Store,
	request: ^db.Request,
	q: pr.Chronicle_Request,
	w: SQLite_Chronicle_Workspace,
	now: i64,
	r: ^SQLite_Chronicle_Response,
) -> c.int {
	// Only abandoned claims may be removed. Completed, unpublished receipts
	// survive leases, raw TTL and enabled restarts without a second inference.
	rc := sqlite_chronicle_execute(
		store,
		`DELETE FROM chronicle_jobs WHERE workspace=?1 AND state=0
 AND (epoch!=?2 OR lease_until<=?3 OR EXISTS(SELECT 1 FROM chronicle_job_inputs ji
 LEFT JOIN chronicle_inputs i USING(workspace,source_id)
 WHERE ji.workspace=chronicle_jobs.workspace AND ji.generation=chronicle_jobs.generation AND (i.state!=0 OR i.source_id IS NULL)))`,
		request.workspace,
		{w.epoch, now},
	)
	if rc != sql.OK do return rc
	active, active_rc := sqlite_chronicle_statement(
		store,
		`SELECT (SELECT count(*) FROM chronicle_jobs WHERE workspace=?1 AND state=0)
 +(SELECT count(*) FROM chronicle_jobs WHERE workspace=?1 AND state IN(1,2,4) AND publication_generation IS NULL)`,
		request.workspace,
		nil,
	)
	if active_rc != sql.OK do return active_rc
	defer sql.finalize(active)
	rc = sql.step(active)
	if rc != sql.ROW do return rc
	occupied := sql.column_int64(active, 0)
	if occupied >= db.CHRONICLE_WINDOW {r.status = "busy"; return sql.OK}
	if rc = sql.reset(active); rc != sql.OK do return rc
	head, head_rc := sqlite_chronicle_statement(
		store,
		`SELECT i.note_id,i.source_id,i.retry_at=i.expires_at FROM chronicle_inputs i INDEXED BY chronicle_pending_order WHERE i.workspace=?1 AND i.state=0
 AND NOT EXISTS(SELECT 1 FROM chronicle_job_inputs ji JOIN chronicle_jobs j USING(workspace,generation)
 WHERE ji.workspace=i.workspace AND ji.source_id=i.source_id AND j.state=0)
 ORDER BY i.source_id`,
		request.workspace,
		nil,
	)
	if head_rc != sql.OK do return head_rc
	defer sql.finalize(head)
	r.status = occupied > 0 ? "busy" : "empty"
	for {
		rc = sql.step(head)
		if rc == sql.DONE do return sql.OK
		if rc != sql.ROW do return rc
		if sql.column_int64(head, 2) == 0 do break
		r.status = "parked"
	}
	r.status = "invalid"
	note, note_rc := sql.column_id(head, 0); if note_rc != sql.OK do return note_rc
	first_source, first_rc := sql.column_id(head, 1); if first_rc != sql.OK do return first_rc
	if q.cursor != "" && q.cursor != fmt.aprintf("%d", first_source) {r.status = "changed"; return sql.OK}
	if rc = sql.reset(head); rc != sql.OK do return rc
	if q.note_id != "" && q.note_id != fmt.aprintf("%d", note) {r.status = "changed"; return sql.OK}
	s, select_rc := sqlite_chronicle_statement(
		store,
		`SELECT i.source_id,i.before_hash,i.after_hash,i.captured_at,i.expires_at,i.epoch,i.retry_at,i.note_id,
 EXISTS(SELECT 1 FROM chronicle_job_inputs ji
 WHERE ji.workspace=i.workspace AND ji.source_id>=?3 AND ji.source_id<=i.source_id)
 FROM chronicle_inputs i INDEXED BY chronicle_pending_order WHERE i.workspace=?1 AND i.state=0 AND i.source_id>=?3 ORDER BY i.source_id LIMIT ?2`,
		request.workspace,
		{i64(q.limit), first_source},
	)
	if select_rc != sql.OK do return select_rc
	defer sql.finalize(s)
	sources: [32]struct {
		id:            u64,
		before, after: string,
	}
	count := 0
	lease := min(now, max(i64) - CHRONICLE_LEASE) + CHRONICLE_LEASE
	first_at, last_at := max(i64), min(i64)
	for {
		rc = sql.step(s); if rc == sql.DONE do break
		if rc != sql.ROW do return rc
		input_note, input_note_rc := sql.column_id(s, 7)
		if input_note_rc != sql.OK do return input_note_rc
		// A requeued source can precede even a published receipt. Never
		// merge across it or a live claim, even for the same note.
		if input_note != note || sql.column_int64(s, 8) != 0 do break
		if sql.column_int64(s, 4) <= now || sql.column_int64(s, 5) <= w.disabled {r.status = "expired"; break}
		id, id_rc := sql.column_id(s, 0); if id_rc != sql.OK do return id_rc
		if sql.column_int64(s, 6) > now {
			r.status = sql.column_int64(s, 6) == sql.column_int64(s, 4) ? "parked" : "backoff"
			break
		}
		sources[count] = {id, strings.clone(string(sql.column_bytes_view(s, 1))), strings.clone(string(sql.column_bytes_view(s, 2)))}
		count += 1; lease = min(lease, sql.column_int64(s, 4))
		first_at = min(first_at, sql.column_int64(s, 3)); last_at = max(last_at, sql.column_int64(s, 3))
	}
	if rc = sql.reset(s); rc != sql.OK do return rc
	if count == 0 do return sql.OK
	if w.generation == max(u64) do return sql.FULL
	generation := w.generation + 1
	// Length-frame binary hashes directly; JSON's UTF-8 replacement must never
	// make different binary source hashes share an idempotency identity.
	h: sha2.Context_256
	sha2.init_256(&h)
	for value in ([2]string{request.workspace, q.consumer}) {
		length: [8]byte; endian.put_u64(length[:], .Big, u64(len(value)))
		sha2.update(&h, length[:]); sha2.update(&h, transmute([]byte)value)
	}
	for source in sources[:count] {
		id: [8]byte; endian.put_u64(id[:], .Big, source.id); sha2.update(&h, id[:])
		for value in ([2]string{source.before, source.after}) {
			length := [1]byte{byte(len(value))}; sha2.update(&h, length[:]); sha2.update(&h, transmute([]byte)value)
		}
	}
	digest: [32]byte; sha2.final(&h, digest[:])
	if rc = sqlite_chronicle_execute(store, `INSERT INTO chronicle_jobs
 (workspace,generation,note_id,epoch,owner,consumer,lease_until,source_key,created_at,first_at,last_at)
 VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11)`, request.workspace, {generation, note, w.epoch, request.subject, q.consumer, lease, string(digest[:]), now, first_at, last_at}); rc != sql.OK do return rc
	ids := make([]string, count)
	for source, i in sources[:count] {
		if rc = sqlite_chronicle_execute(store, "INSERT INTO chronicle_job_inputs VALUES(?1,?2,?3,?4,?5,?6)", request.workspace, {generation, i64(i), source.id, source.before, source.after}); rc != sql.OK do return rc
		ids[i] = fmt.aprintf("%d", source.id)
	}
	if rc = sqlite_chronicle_execute(store, "UPDATE chronicle_workspaces SET claim_generation=?2 WHERE workspace=?1", request.workspace, {generation}); rc != sql.OK do return rc
	r.status = "claimed"; r.generation = fmt.aprintf("%d", generation); r.lease_until = fmt.aprintf("%d", lease); r.note_id = fmt.aprintf("%d", note); r.sources = ids
	return sql.OK
}

sqlite_chronicle_retry_at :: proc(now, attempts: i64, generation: u64) -> i64 {
	// Five is a saturated backoff level, not a terminal attempt limit. Keep
	// retrying the same input within its TTL and the durable daily budgets.
	delay := attempts >= 5 ? i64(15 * 60 * 1_000_000_000) : i64(1 << u64(attempts)) * 1_000_000_000
	delay += i64(generation % 500) * 1_000_000
	return min(now, max(i64) - delay) + delay
}

sqlite_chronicle_job_command :: proc(
	store: ^db.Store,
	request: ^db.Request,
	q: pr.Chronicle_Request,
	w: SQLite_Chronicle_Workspace,
	now: i64,
	r: ^SQLite_Chronicle_Response,
) -> c.int {
	generation, gen_ok := strconv.parse_u64(q.generation)
	epoch, epoch_ok := strconv.parse_i64(q.epoch)
	if !gen_ok || generation == 0 || !epoch_ok || epoch <= 0 do return sql.OK
	s, rc := sqlite_chronicle_statement(
		store,
		`SELECT note_id,epoch,owner,consumer,lease_until,state,reserved,input_tokens,output_tokens,result_hash,summary,reservation_day
 ,publication_generation IS NOT NULL FROM chronicle_jobs WHERE workspace=?1 AND generation=?2`,
		request.workspace,
		{generation},
	)
	if rc != sql.OK do return rc
	defer sql.finalize(s)
	rc = sql.step(s)
	if rc == sql.DONE {r.status = "expired"; return sql.OK}
	if rc != sql.ROW do return rc
	job: SQLite_Chronicle_Job
	_, rc = sql.column_id(s, 0); if rc != sql.OK do return rc
	job.epoch = sql.column_int64(
		s,
		1,
	); job.owner = strings.clone(string(sql.column_bytes_view(s, 2))); job.consumer = strings.clone(string(sql.column_bytes_view(s, 3)))
	job.lease_until = sql.column_int64(s, 4); job.state = SQLite_Chronicle_Job_State(sql.column_int64(s, 5)); job.reserved = sql.column_int64(s, 6)
	job.input_tokens = sql.column_int64(s, 7); job.output_tokens = sql.column_int64(s, 8)
	job.result_hash = strings.clone(string(sql.column_bytes_view(s, 9))); job.summary = strings.clone(string(sql.column_bytes_view(s, 10)))
	job.reservation_day = sql.column_int64(s, 11)
	job.publication = sql.column_int64(s, 12) != 0 ? .Published : .Unpublished
	if rc = sql.reset(s); rc != sql.OK do return rc
	if job.owner != request.subject || job.consumer != q.consumer || job.epoch != epoch {r.status = "forbidden"; return sql.OK}
	// Deletion wins over fingerprint comparisons and all success replay. No
	// deleted prose is read by this response, even after disable/re-enable.
	if job.state == .Deleted {r.status = "deleted"; return sql.OK}
	inputs, input_rc := sqlite_chronicle_statement(
		store,
		`SELECT j.source_id,j.before_hash,j.after_hash,i.source_id,i.state,i.expires_at,i.epoch,i.before_hash,i.after_hash,i.attempts
 FROM chronicle_job_inputs j LEFT JOIN chronicle_inputs i ON i.workspace=j.workspace AND i.source_id=j.source_id
 WHERE j.workspace=?1 AND j.generation=?2 ORDER BY j.ordinal`,
		request.workspace,
		{generation},
	)
	if input_rc != sql.OK do return input_rc
	defer sql.finalize(inputs)
	ids: [32]u64
	count, attempts := 0, i64(0)
	eligible := job.state == .Claimed && w.enabled && w.epoch == epoch && job.lease_until > now
	for {
		rc = sql.step(inputs); if rc == sql.DONE do break
		if rc != sql.ROW do return rc
		if count == len(ids) do return sql.CORRUPT
		ids[count], rc = sql.column_id(inputs, 0); if rc != sql.OK do return rc
		if len(sql.column_bytes_view(inputs, 3)) != 8 ||
		   sql.column_int64(inputs, 4) != 0 ||
		   sql.column_int64(inputs, 5) <= now ||
		   sql.column_int64(inputs, 6) <= w.disabled ||
		   string(sql.column_bytes_view(inputs, 1)) != string(sql.column_bytes_view(inputs, 7)) ||
		   string(sql.column_bytes_view(inputs, 2)) != string(sql.column_bytes_view(inputs, 8)) {
			eligible = false
		}
		attempts = max(attempts, sql.column_int64(inputs, 9)); count += 1
	}
	if rc = sql.reset(inputs); rc != sql.OK do return rc
	if count == 0 do return sql.CORRUPT
	if q.op != "chunk" {
		if len(q.sources) != count do return sql.OK
		for id, i in ids[:count] {if q.sources[i] != fmt.aprintf("%d", id) do return sql.OK}
	}
	// Hash only semantically committed fields, not JSON order, correlation or
	// irrelevant request fields. Source identity is fixed by the immutable job.
	fingerprint: [32]byte
	if q.op == "commit" {
		valid := false
		switch q.outcome {
		case "result":
			valid = len(strings.trim_space(q.summary)) > 0 && q.model != "" && q.prompt_version != "" && q.schema_version != "" && q.reason == ""
		case "ack":
			valid = q.summary == "" && q.model != "" && q.prompt_version != "" && q.schema_version != "" && q.reason == ""
		case "gap":
			valid = count == 1 && q.summary == "" && q.reason == "token_limit" && q.model == "" && q.prompt_version == "" && q.schema_version == ""
		}
		if !valid do return sql.OK
		payload, marshal_err := json.marshal(struct {
			outcome, summary, model, prompt_version, schema_version, reason: string,
			input_tokens, output_tokens:                                     u32,
		}{q.outcome, q.summary, q.model, q.prompt_version, q.schema_version, q.reason, q.input_tokens, q.output_tokens})
		if marshal_err != nil do return sql.ERROR
		fingerprint = sqlite_chronicle_hash(payload)
		if job.state != .Claimed {
			if job.result_hash != string(fingerprint[:]) {r.status = "conflict"; return sql.OK}
			r.status = sqlite_chronicle_receipt_status(job.state, job.publication)
			r.summary = job.summary; r.generation = q.generation
			return sql.OK
		}
	}
	if !eligible {r.status = "expired"; return sql.OK}
	// Zero/zero means unknown usage (including legacy/fake consumers). Partial
	// or over-reservation reports must never release budget or finish the job.
	settle := (q.op == "commit" || q.op == "retry") && (q.input_tokens != 0 || q.output_tokens != 0)
	if settle &&
	   (job.reserved != 1 ||
			   q.input_tokens == 0 ||
			   q.output_tokens == 0 ||
			   i64(q.input_tokens) > job.input_tokens ||
			   i64(q.output_tokens) > job.output_tokens) {
		return sql.OK
	}
	switch q.op {
	case "chunk":
		source, source_ok := strconv.parse_u64(q.cursor)
		member := false; for id in ids[:count] do if source == id do member = true
		if !source_ok || !member || q.field > 5 || q.length == 0 || int(q.length) > db.CHRONICLE_CHUNK_BYTES do return sql.OK
		buffer: [db.CHRONICLE_CHUNK_BYTES]byte
		n, found, chunk_rc := db.read_chronicle_chunk(
			store,
			request.workspace,
			source,
			epoch,
			now,
			db.Chronicle_Raw_Field(q.field),
			int(q.offset),
			buffer[:int(q.length)],
		)
		if chunk_rc != sql.OK do return chunk_rc
		if !found {r.status = "expired"; return sql.OK}
		encoded, encode_err := base64.encode(buffer[:n]); if encode_err != nil do return sql.ERROR
		r.chunk = encoded; r.status = "ok"
	case "reserve":
		if q.input_tokens == 0 || q.input_tokens > 128000 || q.output_tokens != 1000 do return sql.OK
		if job.reserved == 1 {
			r.status = (job.input_tokens == i64(q.input_tokens) && job.output_tokens == i64(q.output_tokens)) ? "reserved" : "conflict"
			return sql.OK
		}
		day := now / CHRONICLE_DAY
		if rc = sqlite_chronicle_execute(store, `INSERT INTO chronicle_budgets VALUES(?1,?2,0,0,0)
 ON CONFLICT(workspace) DO UPDATE SET day=excluded.day,calls=0,input_tokens=0,output_tokens=0 WHERE chronicle_budgets.day<excluded.day`, request.workspace, {day}); rc != sql.OK do return rc
		budget, budget_rc := sqlite_chronicle_statement(
			store,
			`UPDATE chronicle_budgets SET calls=calls+1,input_tokens=input_tokens+?3,output_tokens=output_tokens+?4
 WHERE workspace=?1 AND day=?2 AND input_tokens<=8000000-?3 AND output_tokens<=500000-?4 RETURNING calls`,
			request.workspace,
			{day, i64(q.input_tokens), i64(q.output_tokens)},
		)
		if budget_rc != sql.OK do return budget_rc
		defer sql.finalize(budget)
		rc = sql.step(budget)
		if rc == sql.DONE {r.status = "budget"; return sql.OK}
		if rc != sql.ROW do return rc
		if rc = sql.step(budget); rc != sql.DONE do return rc
		// Persist the pause with the reservation, not only on a retry release:
		// an abandoned fifth/later call must not buy fast retries on restart.
		retry_at := sqlite_chronicle_retry_at(now, min(attempts + 1, 5), generation)
		for id in ids[:count] {
			if rc = sqlite_chronicle_execute(store, "UPDATE chronicle_inputs SET attempts=min(attempts+1,5),retry_at=max(retry_at,?3) WHERE workspace=?1 AND source_id=?2", request.workspace, {id, retry_at}); rc != sql.OK do return rc
		}
		if rc = sqlite_chronicle_execute(store, "UPDATE chronicle_jobs SET reserved=1,input_tokens=?3,output_tokens=?4,reservation_day=?5 WHERE workspace=?1 AND generation=?2", request.workspace, {generation, i64(q.input_tokens), i64(q.output_tokens), day}); rc != sql.OK do return rc
		r.status = "reserved"
	case "retry":
		if job.reserved == 0 && q.reason != "rebatch" do return sql.OK
		if job.reserved == 1 && q.reason != "temporary" && q.reason != "timeout" && q.reason != "invalid_output" && q.reason != "permanent" do return sql.OK
		if job.reserved == 1 {
			retry_at := sqlite_chronicle_retry_at(now, attempts, generation)
			if q.reason == "permanent" do retry_at = -1
			for id in ids[:count] {
				// Deterministic provider failures remain pending and visible, but
				// cannot spend more attempts after a service/server restart.
				if rc = sqlite_chronicle_execute(store, "UPDATE chronicle_inputs SET retry_at=CASE WHEN ?3<0 THEN expires_at ELSE ?3 END WHERE workspace=?1 AND source_id=?2", request.workspace, {id, retry_at}); rc != sql.OK do return rc
			}
		}
		if rc = sqlite_chronicle_execute(store, "DELETE FROM chronicle_jobs WHERE workspace=?1 AND generation=?2", request.workspace, {generation}); rc != sql.OK do return rc
		r.status = q.reason == "permanent" ? "parked" : "released"
		if q.reason == "permanent" do return db.publish_chronicle(store, request.workspace)
	case "commit":
		if (q.outcome == "gap") != (job.reserved == 0) do return sql.OK
		state :=
			q.outcome == "result" ? db.Chronicle_Input_State.Processed : (q.outcome == "ack" ? db.Chronicle_Input_State.Acknowledged : db.Chronicle_Input_State.Gap)
		for id in ids[:count] {
			changed, finish_rc := db.finish_chronicle_input(store, request.workspace, id, epoch, now, state, q.reason)
			if finish_rc != sql.OK do return finish_rc
			if !changed do return sql.CONSTRAINT // Roll back the whole result, never a partial Ack.
		}
		job_state := q.outcome == "result" ? SQLite_Chronicle_Job_State.Committed : (q.outcome == "ack" ? .Acknowledged : .Gap)
		if rc = sqlite_chronicle_execute(store, `UPDATE chronicle_jobs SET state=?3,result_hash=?4,summary=?5,model=?6,prompt_version=?7,schema_version=?8,created_at=?9
 WHERE workspace=?1 AND generation=?2`, request.workspace, {generation, i64(job_state), string(fingerprint[:]), q.summary, q.model, q.prompt_version, q.schema_version, now}); rc != sql.OK do return rc
		if rc = db.publish_chronicle(store, request.workspace); rc != sql.OK do return rc
		published, published_rc := sqlite_chronicle_statement(
			store,
			"SELECT publication_generation IS NOT NULL FROM chronicle_jobs WHERE workspace=?1 AND generation=?2",
			request.workspace,
			{generation},
		)
		if published_rc != sql.OK do return published_rc
		defer sql.finalize(published)
		if rc = sql.step(published); rc != sql.ROW do return rc
		publication: SQLite_Chronicle_Publication = sql.column_int64(published, 0) != 0 ? .Published : .Unpublished
		r.status = sqlite_chronicle_receipt_status(job_state, publication); r.summary = q.summary; r.generation = q.generation
	}
	if settle {
		// This transaction also terminalizes/removes the job. Replays return
		// above, so they cannot refund twice. Never credit a newer UTC day.
		if rc = sqlite_chronicle_execute(store, `UPDATE chronicle_budgets
 SET input_tokens=input_tokens-?3,output_tokens=output_tokens-?4
 WHERE workspace=?1 AND day=?2`, request.workspace, {job.reservation_day, job.input_tokens - i64(q.input_tokens), job.output_tokens - i64(q.output_tokens)}); rc != sql.OK do return rc
	}
	return sql.OK
}

// Pending is the logically live unresolved total; processing and failed are
// disjoint subsets. A fifth reserved attempt is still processing while leased.
// Reads never run cleanup or expose raw data merely to refresh these counters.
sqlite_chronicle_status :: proc(
	store: ^db.Store,
	workspace: string,
	q: pr.Chronicle_Request,
	w: SQLite_Chronicle_Workspace,
	now: i64,
	r: ^SQLite_Chronicle_Response,
) -> c.int {
	note, _ := strconv.parse_u64(q.note_id)
	// All counters use the caller's transaction and the same execution time.
	{
		pending_query :: `SELECT count(*) FILTER (WHERE expires_at>?2 AND epoch>?3),
 count(*) FILTER (WHERE expires_at>?2 AND epoch>?3 AND (attempts>=5 OR retry_at=expires_at)),
 count(*) FILTER (WHERE expires_at<=?2 OR epoch<=?3)
 FROM chronicle_inputs INDEXED BY chronicle_pending_status WHERE workspace=?1 AND state=0`
		query: cstring = note == 0 ? pending_query : pending_query + " AND note_id=?4"
		values := [3]SQLite_Projection_Value{now, w.disabled, note}
		s, rc := sqlite_chronicle_statement(store, query, workspace, values[:note == 0 ? 2 : 3])
		if rc != sql.OK do return rc
		defer sql.finalize(s)
		if rc = sql.step(s); rc != sql.ROW do return rc
		r.pending = sql.column_int64(s, 0)
		r.failed = sql.column_int64(s, 1)
		r.expired = sql.column_int64(s, 2)
	}
	{
		// A source can occur in more than one job; count it once, scoped by
		// the input's note. Live attempts being processed are not failures.
		active_query :: `WITH active_sources AS MATERIALIZED (
 SELECT DISTINCT ji.source_id FROM chronicle_jobs j INDEXED BY chronicle_active_job
 CROSS JOIN chronicle_job_inputs ji ON ji.workspace=j.workspace AND ji.generation=j.generation
 WHERE j.workspace=?1 AND j.state=0 AND j.epoch=?4 AND j.lease_until>?2
 ) SELECT count(*),count(*) FILTER (WHERE i.attempts>=5 OR i.retry_at=i.expires_at)
 FROM active_sources a CROSS JOIN chronicle_inputs i ON i.workspace=?1 AND i.source_id=a.source_id
 WHERE i.state=0 AND i.expires_at>?2 AND i.epoch>?3`
		query: cstring = note == 0 ? active_query : active_query + " AND i.note_id=?5"
		values := [4]SQLite_Projection_Value{now, w.disabled, w.epoch, note}
		s, rc := sqlite_chronicle_statement(store, query, workspace, values[:note == 0 ? 3 : 4])
		if rc != sql.OK do return rc
		defer sql.finalize(s)
		if rc = sql.step(s); rc != sql.ROW do return rc
		r.processing = sql.column_int64(s, 0)
		r.failed -= sql.column_int64(s, 1)
	}
	if r.can_delete && r.failed > 0 {
		// Only permanently parked sources are manually retryable. Do not
		// advertise transient failures that will resume on their own.
		parked :: `SELECT source_id FROM chronicle_inputs INDEXED BY chronicle_pending_order WHERE workspace=?1 AND state=0
 AND retry_at=expires_at AND expires_at>?2 AND epoch>?3`
		query: cstring = note == 0 ? parked + " ORDER BY source_id LIMIT 32" : parked + " AND note_id=?4 ORDER BY source_id LIMIT 32"
		values := [3]SQLite_Projection_Value{now, w.disabled, note}
		s, rc := sqlite_chronicle_statement(store, query, workspace, values[:note == 0 ? 2 : 3])
		if rc != sql.OK do return rc
		defer sql.finalize(s)
		ids := make([dynamic]string, 0, 32)
		for {
			rc = sql.step(s); if rc == sql.DONE do break
			if rc != sql.ROW do return rc
			id, id_rc := sql.column_id(s, 0); if id_rc != sql.OK do return id_rc
			append(&ids, fmt.aprintf("%d", id))
		}
		r.sources = ids[:]
	}
	{
		ack_query :: `SELECT count(*) FROM chronicle_inputs INDEXED BY chronicle_ack_note WHERE workspace=?1 AND state=2`
		query: cstring = note == 0 ? ack_query : ack_query + " AND note_id=?2"
		values := [1]SQLite_Projection_Value{note}
		s, rc := sqlite_chronicle_statement(store, query, workspace, values[:note == 0 ? 0 : 1])
		if rc != sql.OK do return rc
		defer sql.finalize(s)
		if rc = sql.step(s); rc != sql.ROW do return rc
		r.acknowledged = sql.column_int64(s, 0)
	}
	gap_query :: `SELECT coalesce(sum(input_count),0) FROM chronicle_gaps WHERE workspace=?1`
	query: cstring = note == 0 ? gap_query : gap_query + " AND (?2=zeroblob(8) OR note_id=?2)"
	values := [1]SQLite_Projection_Value{note}
	gaps, gap_rc := sqlite_chronicle_statement(store, query, workspace, values[:note == 0 ? 0 : 1])
	if gap_rc != sql.OK do return gap_rc
	defer sql.finalize(gaps)
	if rc := sql.step(gaps); rc != sql.ROW do return rc
	r.gap_count = sql.column_int64(gaps, 0)
	return sql.OK
}

// Resolve names from metadata in the page transaction, independent of client
// caches. Deleted notes retain only their bounded technical-history label.
sqlite_chronicle_note :: proc(store: ^db.Store, workspace: string, note_id: u64) -> (title: string, available: bool, rc: c.int) {
	s, read_rc := sqlite_chronicle_statement(
		store,
		"SELECT preview FROM assets WHERE workspace=?1 AND id=?2 AND asset_type=?3",
		workspace,
		{note_id, i64(pr.AssetType.Note)},
	)
	if read_rc != sql.OK do return "", false, read_rc
	defer sql.finalize(s)
	rc = sql.step(s)
	if rc == sql.ROW {
		a := pr.Asset {
			asset_type = .Note,
			preview    = sql.column_bytes_view(s, 0),
		}
		title, _ = history_asset_label(&a, context.allocator)
		return title, true, sql.OK
	}
	if rc != sql.DONE do return "", false, rc
	h, history_rc := sqlite_chronicle_statement(
		store,
		`SELECT body FROM history INDEXED BY history_entity
 WHERE workspace=?1 AND entity_kind=2 AND entity_id=?2 AND private_owner=x'' ORDER BY id DESC LIMIT 1`,
		workspace,
		{note_id},
	)
	if history_rc != sql.OK do return "", false, history_rc
	defer sql.finalize(h)
	rc = sql.step(h)
	if rc == sql.DONE do return "", false, sql.OK
	if rc != sql.ROW do return "", false, rc
	event: pr.History_Event
	if json.unmarshal(sql.column_bytes_view(h, 0), &event) != nil do return "", false, sql.CORRUPT
	if event.asset_type == u16(pr.AssetType.Note) do title = pr.history_short_label(event.entity_label, context.allocator)
	return title, false, sql.OK
}

sqlite_chronicle_gaps :: proc(store: ^db.Store, workspace: string, q: pr.Chronicle_Request, r: ^SQLite_Chronicle_Response) -> c.int {
	r.cursor = q.cursor == "" ? "0" : q.cursor
	if q.limit == 0 || q.limit > 16 do return sql.OK
	note, _ := strconv.parse_u64(q.note_id); cursor, _ := strconv.parse_u64(q.cursor)
	query: cstring = `SELECT first_source,last_source,note_id,first_at,last_at,reason,input_count
 FROM chronicle_gaps WHERE workspace=?1 AND first_source>?2 ORDER BY first_source LIMIT ?3`
	values := [3]SQLite_Projection_Value{cursor, i64(q.limit) + 1, note}
	value_count := 2
	if note != 0 {
		query = `SELECT first_source,last_source,note_id,first_at,last_at,reason,input_count
 FROM chronicle_gaps INDEXED BY chronicle_gap_note_order
 WHERE workspace=?1 AND first_source>?2 AND note_id=?4 ORDER BY first_source LIMIT ?3`
		value_count = 3
	}
	if q.newest_first {
		query = `SELECT first_source,last_source,note_id,first_at,last_at,reason,input_count
 FROM chronicle_gaps WHERE workspace=?1 AND first_source<?2 ORDER BY first_source DESC LIMIT ?3`
		if cursor == 0 {
			query = `SELECT first_source,last_source,note_id,first_at,last_at,reason,input_count
 FROM chronicle_gaps WHERE workspace=?1 ORDER BY first_source DESC LIMIT ?3`
		}
		if note != 0 {
			query = `SELECT first_source,last_source,note_id,first_at,last_at,reason,input_count
 FROM chronicle_gaps INDEXED BY chronicle_gap_note_order
 WHERE workspace=?1 AND first_source<?2 AND note_id=?4 ORDER BY first_source DESC LIMIT ?3`
			if cursor == 0 {
				query = `SELECT first_source,last_source,note_id,first_at,last_at,reason,input_count
 FROM chronicle_gaps INDEXED BY chronicle_gap_note_order
 WHERE workspace=?1 AND note_id=?4 ORDER BY first_source DESC LIMIT ?3`
			}
		}
	}
	s, rc := sqlite_chronicle_statement(store, query, workspace, values[:value_count])
	if rc != sql.OK do return rc
	defer sql.finalize(s)
	rows := make([dynamic]SQLite_Chronicle_Gap)
	for {
		rc = sql.step(s); if rc == sql.DONE do break
		if rc != sql.ROW do return rc
		if len(rows) == int(q.limit) {r.more = true; break}
		first, first_rc := sql.column_id(s, 0); if first_rc != sql.OK do return first_rc
		last, last_rc := sql.column_id(s, 1); if last_rc != sql.OK do return last_rc
		note_id, note_rc := sql.column_id(s, 2); if note_rc != sql.OK do return note_rc
		row := SQLite_Chronicle_Gap {
			first_source = fmt.aprintf("%d", first),
			last_source  = fmt.aprintf("%d", last),
			note_id      = fmt.aprintf("%d", note_id),
			first_at     = fmt.aprintf("%d", sql.column_int64(s, 3)),
			last_at      = fmt.aprintf("%d", sql.column_int64(s, 4)),
			reason       = strings.clone(string(sql.column_bytes_view(s, 5))),
			input_count  = sql.column_int64(s, 6),
		}
		row.note_title, row.source_available, rc = sqlite_chronicle_note(store, workspace, note_id); if rc != sql.OK do return rc
		append(&rows, row); r.cursor = row.first_source
	}
	r.gaps = rows[:]; r.status = "ok"
	return sql.OK
}

sqlite_chronicle_history :: proc(store: ^db.Store, workspace: string, q: pr.Chronicle_Request, r: ^SQLite_Chronicle_Response) -> c.int {
	r.cursor = q.cursor == "" ? "0" : q.cursor
	if q.limit == 0 || q.limit > 16 do return sql.OK
	note, _ := strconv.parse_u64(q.note_id); cursor, _ := strconv.parse_u64(q.cursor)
	query: cstring = `SELECT publication_generation,note_id,created_at,first_at,last_at,summary,model,prompt_version,schema_version,generation
 FROM chronicle_jobs INDEXED BY chronicle_result_order WHERE workspace=?1 AND state=1 AND publication_generation IS NOT NULL AND publication_generation>?2 ORDER BY publication_generation LIMIT ?3`
	values := [3]SQLite_Projection_Value{cursor, i64(q.limit) + 1, note}
	value_count := 2
	if note != 0 {
		query = `SELECT publication_generation,note_id,created_at,first_at,last_at,summary,model,prompt_version,schema_version,generation
 FROM chronicle_jobs INDEXED BY chronicle_result_note WHERE workspace=?1 AND state=1 AND publication_generation IS NOT NULL AND publication_generation>?2 AND note_id=?4 ORDER BY publication_generation LIMIT ?3`
		value_count = 3
	}
	if q.newest_first {
		query = `SELECT publication_generation,note_id,created_at,first_at,last_at,summary,model,prompt_version,schema_version,generation
 FROM chronicle_jobs INDEXED BY chronicle_result_order WHERE workspace=?1 AND state=1 AND publication_generation IS NOT NULL AND publication_generation<?2 ORDER BY publication_generation DESC LIMIT ?3`
		if cursor == 0 {
			query = `SELECT publication_generation,note_id,created_at,first_at,last_at,summary,model,prompt_version,schema_version,generation
 FROM chronicle_jobs INDEXED BY chronicle_result_order WHERE workspace=?1 AND state=1 AND publication_generation IS NOT NULL ORDER BY publication_generation DESC LIMIT ?3`
		}
		if note != 0 {
			query = `SELECT publication_generation,note_id,created_at,first_at,last_at,summary,model,prompt_version,schema_version,generation
 FROM chronicle_jobs INDEXED BY chronicle_result_note WHERE workspace=?1 AND state=1 AND publication_generation IS NOT NULL AND publication_generation<?2 AND note_id=?4 ORDER BY publication_generation DESC LIMIT ?3`
			if cursor == 0 {
				query = `SELECT publication_generation,note_id,created_at,first_at,last_at,summary,model,prompt_version,schema_version,generation
 FROM chronicle_jobs INDEXED BY chronicle_result_note WHERE workspace=?1 AND state=1 AND publication_generation IS NOT NULL AND note_id=?4 ORDER BY publication_generation DESC LIMIT ?3`
			}
		}
	}
	s, rc := sqlite_chronicle_statement(store, query, workspace, values[:value_count]); if rc != sql.OK do return rc
	defer sql.finalize(s)
	rows := make([dynamic]SQLite_Chronicle_Entry)
	bytes := 1024
	for {
		rc = sql.step(s); if rc == sql.DONE do break
		if rc != sql.ROW do return rc
		if len(rows) == int(q.limit) {r.more = true; break}
		generation, gen_rc := sql.column_id(s, 0); if gen_rc != sql.OK do return gen_rc
		note_id, note_rc := sql.column_id(s, 1); if note_rc != sql.OK do return note_rc
		claim_generation, claim_rc := sql.column_id(s, 9); if claim_rc != sql.OK do return claim_rc
		entry := SQLite_Chronicle_Entry {
			generation     = fmt.aprintf("%d", generation),
			note_id        = fmt.aprintf("%d", note_id),
			created_at     = fmt.aprintf("%d", sql.column_int64(s, 2)),
			first_at       = fmt.aprintf("%d", sql.column_int64(s, 3)),
			last_at        = fmt.aprintf("%d", sql.column_int64(s, 4)),
			summary        = string(sql.column_bytes_view(s, 5)),
			model          = string(sql.column_bytes_view(s, 6)),
			prompt_version = string(sql.column_bytes_view(s, 7)),
			schema_version = string(sql.column_bytes_view(s, 8)),
		}
		sources, source_rc := sqlite_chronicle_statement(
			store,
			"SELECT source_id FROM chronicle_job_inputs WHERE workspace=?1 AND generation=?2 ORDER BY ordinal",
			workspace,
			{claim_generation},
		)
		if source_rc != sql.OK do return source_rc
		ids := make([dynamic]string)
		for {
			source_rc = sql.step(sources); if source_rc == sql.DONE do break
			if source_rc != sql.ROW {sql.finalize(sources); return source_rc}
			id, id_rc := sql.column_id(sources, 0); if id_rc != sql.OK {sql.finalize(sources); return id_rc}
			append(&ids, fmt.aprintf("%d", id))
		}
		sql.finalize(sources); entry.sources = ids[:]
		entry.note_title, entry.source_available, rc = sqlite_chronicle_note(store, workspace, note_id); if rc != sql.OK do return rc
		encoded, encode_err := json.marshal(entry); if encode_err != nil do return sql.ERROR
		if bytes + len(encoded) > 60000 {r.more = true; break}
		bytes += len(encoded)
		entry.summary = strings.clone(entry.summary); entry.model = strings.clone(entry.model)
		entry.prompt_version = strings.clone(entry.prompt_version); entry.schema_version = strings.clone(entry.schema_version)
		append(&rows, entry); r.cursor = entry.generation
	}
	r.entries = rows[:]; r.status = "ok"
	return sql.OK
}

sqlite_chronicle_delete :: proc(store: ^db.Store, workspace: string, q: pr.Chronicle_Request, now: i64, r: ^SQLite_Chronicle_Response) -> c.int {
	note, _ := strconv.parse_u64(q.note_id)
	s, rc := sqlite_chronicle_statement(store, "SELECT high_water FROM history_sequences WHERE workspace=?1", workspace, nil)
	if rc != sql.OK do return rc
	defer sql.finalize(s)
	rc = sql.step(s)
	watermark: u64
	if rc == sql.ROW {watermark, rc = sql.column_id(s, 0); if rc != sql.OK do return rc} else if rc != sql.DONE do return rc
	if rc = sql.reset(s); rc != sql.OK do return rc
	if rc = sqlite_chronicle_execute(store, `INSERT INTO chronicle_deletions VALUES(?1,?2,?3,?4)
 ON CONFLICT(workspace,note_id) DO UPDATE SET through_source=max(chronicle_deletions.through_source,excluded.through_source),deleted_at=excluded.deleted_at`, workspace, {note, watermark, now}); rc != sql.OK do return rc
	if rc = sqlite_chronicle_execute(store, `UPDATE chronicle_jobs SET state=3,summary=x'',model=x'',prompt_version=x'',schema_version=x''
 WHERE workspace=?1 AND note_id=?2`, workspace, {note}); rc != sql.OK do return rc
	if rc = sqlite_chronicle_execute(store, "UPDATE chronicle_inputs SET state=4,reason=x'64656c65746564' WHERE workspace=?1 AND note_id=?2 AND state=0 AND source_id<=?3", workspace, {note, watermark}); rc != sql.OK do return rc
	if rc = sqlite_chronicle_execute(store, "DELETE FROM chronicle_inputs WHERE workspace=?1 AND note_id=?2 AND state=4 AND source_id<=?3", workspace, {note, watermark}); rc != sql.OK do return rc
	r.status = "deleted"; r.deleted_through = fmt.aprintf("%d", watermark)
	return db.publish_chronicle(store, workspace)
}
