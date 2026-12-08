package main

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:strconv"
import "core:strings"
import pr "protocol"
import sql "sqlite"
import db "workspace_db"

worker_db_submit_tickets :: proc(c: ^NRC_Connection, body: []byte, req: pr.TicketQueryRequest) {
	if !c.authenticated {send_error_response(c, .C_QueryTickets, "Access denied", req.correlation_id); return}
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {send_error_response(c, .C_QueryTickets, "Ticket query allocation failed", req.correlation_id); return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	q, error := parse_ticket_query(req.query, a)
	if error != "" {send_error_response(c, .C_QueryTickets, error, req.correlation_id); return}
	request := db.Request {
		operation = .Command,
		shard     = int(shard_for_workspace(transmute([]byte)c.workspace_id)),
		opcode    = .C_QueryTickets,
		body      = body,
		timestamp = nrc_time_unix_nanos(),
	}
	if q.mode == "read" {
		if q.read_snapshot == 0 || (!q.read_start && c.ticket_read_upload != q.read_snapshot) {
			send_error_response(c, .C_QueryTickets, "Invalid ticket read upload", req.correlation_id); return
		}
		request.read_generation = c.ticket_read_generation
		if q.read_start {
			if request.read_generation == max(u64) {send_error_response(c, .C_QueryTickets, "Invalid ticket read upload", req.correlation_id); return}
			request.read_generation += 1
		}
		request.ticket_reads = make([]db.Ticket_Read_Cursor, len(q.read), a)
		i := 0
		for key, value in q.read {
			id, id_ok := strconv.parse_u64(key); through, through_ok := strconv.parse_u64(value)
			if !id_ok || !through_ok {send_error_response(c, .C_QueryTickets, "Invalid ticket read cursor", req.correlation_id); return}
			request.ticket_reads[i] = {id, through}; i += 1
		}
	} else if q.read_snapshot != 0 {
		if q.read_snapshot != c.ticket_read_snapshot {send_error_response(c, .C_QueryTickets, "Ticket read snapshot unavailable", req.correlation_id); return}
		request.ticket_reads = c.ticket_read_cursors // The executor copies it during submit.
	}
	admission_error: string
	if !worker_db_submit(
		c,
		request,
		req.correlation_id,
		worker_db_complete_tickets,
		&admission_error,
	) {send_error_response(c, .C_QueryTickets, admission_error, req.correlation_id); return}
	if q.mode == "read" && q.read_start {
		if c.ticket_read_pending == nil do c.ticket_read_pending = make(map[u64]u64)
		clear(&c.ticket_read_pending)
		delete(c.ticket_read_cursors)
		c.ticket_read_cursors = nil
		c.ticket_read_snapshot = 0; c.ticket_read_upload = q.read_snapshot; c.ticket_read_generation = request.read_generation
	}
}

worker_db_complete_tickets :: proc(c: ^NRC_Connection, correlation: u32, job: ^db.Completion) {
	if c == nil do return
	if job.request.read_generation != 0 {
		if job.request.read_generation != c.ticket_read_generation || c.ticket_read_upload == 0 {
			send_error_response(c, .C_QueryTickets, "Ticket read upload superseded", correlation); return
		}
		if job.result.status == sql.OK {
			arena: virtual.Arena
			if virtual.arena_init_growing(&arena) !=
			   nil {c.ticket_read_upload = 0; send_error_response(c, .C_QueryTickets, "Ticket query allocation failed", correlation); return}
			defer virtual.arena_destroy(&arena)
			req, _ := pr.parseTicketQueryRequest(job.request.body)
			q, _ := parse_ticket_query(req.query, virtual.arena_allocator(&arena))
			for read in job.result.command.ticket_reads do c.ticket_read_pending[read.id] = read.through
			if q.read_end {
				c.ticket_read_cursors = make([]db.Ticket_Read_Cursor, len(c.ticket_read_pending))
				i := 0
				for id, through in c.ticket_read_pending {c.ticket_read_cursors[i] = {id, through}; i += 1}
				delete(c.ticket_read_pending)
				c.ticket_read_pending = nil
				slice.sort_by(c.ticket_read_cursors, proc(a, b: db.Ticket_Read_Cursor) -> bool {return a.id < b.id})
				c.ticket_read_snapshot = q.read_snapshot
				c.ticket_read_upload = 0
			}
		} else {
			// A failed chunk cannot later be certified by an already queued end.
			c.ticket_read_snapshot = 0; c.ticket_read_upload = 0
		}
	}
	worker_db_complete_command(c, correlation, job)
}

sqlite_ticket_read_through :: proc(reads: []db.Ticket_Read_Cursor, id: u64) -> u64 {
	i, found := slice.binary_search_by(reads, id, proc(read: db.Ticket_Read_Cursor, id: u64) -> slice.Ordering {
		return .Less if read.id < id else .Greater if read.id > id else .Equal
	})
	return reads[i].through if found else 0
}

sqlite_ticket_upload :: proc(store: ^db.Store, request: ^db.Request, output: ^db.Command_Output) -> c.int {
	// Closed tickets have no personal read state.
	if len(request.ticket_reads) > (output.limit - output.bytes) / size_of(db.Ticket_Read_Cursor) do return sql.TOOBIG
	output.ticket_reads = make([]db.Ticket_Read_Cursor, len(request.ticket_reads))
	output.bytes += len(output.ticket_reads) * size_of(db.Ticket_Read_Cursor)
	s: ^sql.Statement
	rc := sql.prepare_v2(store.db, `SELECT 1 FROM ticket_metadata m
 LEFT JOIN ticket_read_floor f ON f.workspace=m.workspace AND f.asset_id=m.asset_id
 WHERE m.workspace=?1 AND m.asset_id=?2 AND m.status NOT IN ` + SQLITE_TICKET_DONE + `
 AND ((?3=m.asset_id AND f.through IS NULL) OR
 (?3>coalesce(f.through,zeroblob(8)) AND EXISTS(SELECT 1 FROM ticket_entry_metadata e
 WHERE e.workspace=m.workspace AND e.ticket_id=m.asset_id AND e.asset_id=?3 AND e.kind=x'637573746f6d65725f7265706c79')))`, -1, &s, nil)
	if rc != sql.OK do return rc
	defer sql.finalize(s)
	if rc = sql.bind_bytes(s, 1, transmute([]byte)request.workspace); rc != sql.OK do return rc
	count := 0
	for read in request.ticket_reads {
		if rc = sql.bind_id(s, 2, read.id); rc != sql.OK do return rc
		if rc = sql.bind_id(s, 3, read.through); rc != sql.OK do return rc
		rc = sql.step(s)
		if rc != sql.ROW && rc != sql.DONE do return rc
		if rc == sql.ROW {output.ticket_reads[count] = read; count += 1}
		if rc = sql.reset(s); rc != sql.OK do return rc
	}
	output.ticket_reads = output.ticket_reads[:count]
	return sql.OK
}

sqlite_bind_ticket_filters :: proc(s: ^sql.Statement, q: Ticket_Query, now: i64) -> c.int {
	for value, i in ([4]string{q.status, q.assignee, q.company, q.priority}) {
		if value == "" do continue
		if rc := sql.bind_bytes(s, c.int(5 + i), transmute([]byte)value); rc != sql.OK do return rc
	}
	if q.follow_up == "due" do return sql.bind_int64(s, 9, now / 1_000_000)
	return sql.OK
}

TICKET_FTS_NUL :: "\uE000"

// The legacy index remains authoritative when the ranked snapshot is dirty or
// the exact overflow join would exceed its work budget.
sqlite_ticket_rank_search_ready :: proc(store: ^db.Store, workspace: string) -> (bool, c.int) {
	s: ^sql.Statement
	rc := sql.prepare_v2(store.db, `SELECT CASE
 WHEN EXISTS(SELECT 1 FROM ticket_search_backfill) OR EXISTS(SELECT 1 FROM ticket_rank_pending WHERE workspace=?1) THEN 0
 WHEN (SELECT count(*) FROM (SELECT 1 FROM ticket_search_overflow WHERE workspace=?1 LIMIT 65))>64 THEN 0
 ELSE (SELECT count(*)<=2048 AND coalesce(sum(index_bytes),0)<=2097152 FROM (
  SELECT d.index_bytes
  FROM ticket_search_overflow o CROSS JOIN ticket_search_docs d ON d.workspace=o.workspace AND d.ticket_id=o.asset_id
  WHERE o.workspace=?1 LIMIT 2049)) END`, -1, &s, nil)
	if rc != sql.OK do return false, rc
	defer sql.finalize(s)
	if rc = sql.bind_bytes(s, 1, transmute([]byte)workspace); rc != sql.OK do return false, rc
	if rc = sql.step(s); rc != sql.ROW do return false, rc
	return sql.column_int64(s, 0) != 0, sql.OK
}

sqlite_ticket_rank_search_source :: proc(filter: string, has_cursor: bool, a: mem.Allocator) -> cstring {
	seek := " AND (activity,asset_id)<(?3,?2)" if has_cursor else ""
	overflow_seek := " AND (p.last_activity_at,p.asset_id)<(?3,?2)" if has_cursor else ""
	return fmt.caprintf(`WITH ranked AS MATERIALIZED (
 SELECT r.asset_id,r.activity FROM ticket_rank_trigrams f
 CROSS JOIN ticket_search_rank r ON r.rank=f.rowid
 CROSS JOIN ticket_metadata m ON m.workspace=r.workspace AND m.asset_id=r.asset_id
 WHERE ticket_rank_trigrams MATCH ('"'||replace(CAST(?10 AS TEXT),'"','""')||'"')
  AND f.rowid BETWEEN (SELECT rank FROM ticket_search_rank WHERE workspace=?1 ORDER BY activity,asset_id LIMIT 1)
   AND (SELECT rank FROM ticket_search_rank WHERE workspace=?1%s ORDER BY activity DESC,asset_id DESC LIMIT 1)
  AND r.workspace=?1 AND %s ORDER BY f.rowid DESC LIMIT ?4
 ) SELECT asset_id FROM (
 SELECT * FROM ranked UNION ALL
 SELECT o.asset_id,p.last_activity_at FROM ticket_search_overflow o
 CROSS JOIN ticket_activity p ON p.workspace=o.workspace AND p.asset_id=o.asset_id
 CROSS JOIN ticket_metadata m ON m.workspace=o.workspace AND m.asset_id=o.asset_id
 WHERE o.workspace=?1 AND %s%s AND EXISTS(SELECT 1 FROM ticket_rank_documents d
  WHERE d.workspace=o.workspace AND d.ticket_id=o.asset_id AND (instr(d.fields,?10)>0 OR instr(d.body,?10)>0))
 ) ORDER BY activity DESC,asset_id DESC LIMIT ?4`, seek, filter, filter, overflow_seek, allocator = a)
}

// Search the projected fields and canonical bodies without hydrating every
// ticket. Only matching IDs survive this pass, in request-local SQLite storage.
sqlite_ticket_search_ids :: proc(store: ^db.Store, request: ^db.Request, source: cstring, q: Ticket_Query) -> c.int {
	query := strings.to_lower(strings.trim_space(q.search)); defer delete(query)
	// MATCH needs at least three Unicode code points. Quote the entire term
	// (including embedded quotes) so FTS operators remain literal substrings.
	if strings.rune_count(query) >= 3 && !strings.contains(query, "\x00") && !strings.contains(query, TICKET_FTS_NUL) {
		pending: ^sql.Statement
		rc := sql.prepare_v2(store.db, "SELECT 1 FROM ticket_search_backfill", -1, &pending, nil); if rc != sql.OK do return rc
		defer sql.finalize(pending)
		rc = sql.step(pending)
		if rc == sql.DONE {
			hits: ^sql.Statement
			rc = sql.prepare_v2(
				store.db,
				`INSERT OR IGNORE INTO temp.nrc_ticket_hits
 SELECT d.ticket_id FROM ticket_trigrams CROSS JOIN ticket_search_docs d ON d.docid=ticket_trigrams.rowid
 WHERE ticket_trigrams MATCH ('"'||replace(CAST(?2 AS TEXT),'"','""')||'"') AND d.workspace=?1`,
				-1,
				&hits,
				nil,
			)
			if rc != sql.OK do return rc
			defer sql.finalize(hits)
			if rc = sql.bind_bytes(hits, 1, transmute([]byte)request.workspace); rc != sql.OK do return rc
			if rc = sql.bind_bytes(hits, 2, transmute([]byte)query); rc != sql.OK do return rc
			rc = sql.step(hits); return rc == sql.DONE ? sql.OK : rc
		}
		if rc != sql.ROW do return rc
	}
	rows, entries, insert: ^sql.Statement
	rc := sql.prepare_v2(store.db, source, -1, &rows, nil); if rc != sql.OK do return rc
	defer sql.finalize(rows)
	if rc = sql.bind_bytes(rows, 1, transmute([]byte)request.workspace); rc != sql.OK do return rc
	if rc = sqlite_bind_ticket_filters(rows, q, request.timestamp); rc != sql.OK do return rc
	rc = sql.prepare_v2(
		store.db,
		`SELECT a.payload_encoding,a.payload_raw_len,a.payload FROM ticket_entry_metadata e
 CROSS JOIN assets a ON a.workspace=e.workspace AND a.id=e.asset_id WHERE e.workspace=?1 AND e.ticket_id=?2`,
		-1,
		&entries,
		nil,
	)
	if rc != sql.OK do return rc
	defer sql.finalize(entries)
	if rc = sql.bind_bytes(entries, 1, transmute([]byte)request.workspace); rc != sql.OK do return rc
	rc = sql.prepare_v2(store.db, "INSERT INTO temp.nrc_ticket_hits VALUES(?1)", -1, &insert, nil); if rc != sql.OK do return rc
	defer sql.finalize(insert)
	body_matches :: proc(s: ^sql.Statement, col: c.int, query: string) -> bool {
		asset := pr.Asset {
			payload_encoding = pr.PayloadEncoding(sql.column_int64(s, col)),
			payload_raw_len  = u32(sql.column_int64(s, col + 1)),
			payload          = sql.column_bytes_view(s, col + 2),
		}
		return ticket_body_matches(&asset, query)
	}
	for {
		rc = sql.step(rows); if rc == sql.DONE do return sql.OK
		if rc != sql.ROW do return rc
		id, id_rc := sql.column_id(rows, 0); if id_rc != sql.OK do return id_rc
		fields := fmt.aprint(
			string(sql.column_bytes_view(rows, 1)),
			"\n",
			string(sql.column_bytes_view(rows, 2)),
			"\n",
			string(sql.column_bytes_view(rows, 3)),
			"\n#",
			id,
		)
		lower := strings.to_lower(fields); matched := strings.contains(lower, query); delete(lower); delete(fields)
		if !matched do matched = body_matches(rows, 4, query)
		if !matched {
			if rc = sql.bind_id(entries, 2, id); rc != sql.OK do return rc
			for {
				rc = sql.step(entries); if rc == sql.DONE do break
				if rc != sql.ROW do return rc
				if body_matches(entries, 0, query) {matched = true; break}
			}
			if rc = sql.reset(entries); rc != sql.OK do return rc
		}
		if !matched do continue
		if rc = sql.bind_id(insert, 1, id); rc != sql.OK do return rc
		if rc = sql.step(insert); rc != sql.DONE do return rc
		if rc = sql.reset(insert); rc != sql.OK do return rc
	}
}

SQLITE_TICKET_DONE :: `(x'7265736f6c766564',x'636c6f736564')`
SQLITE_TICKET_READ_FLOOR :: `(SELECT through FROM ticket_read_floor WHERE workspace=?1 AND asset_id=?2)`
// Recheck cached markers only for tickets being evaluated: their reply may
// have been deleted or reclassified since the connection uploaded its snapshot.
SQLITE_TICKET_MARKER :: `(SELECT r.through FROM temp.nrc_ticket_reads r WHERE r.id=?2 AND (r.through=?2 OR EXISTS(
 SELECT 1 FROM ticket_entry_metadata e WHERE e.workspace=?1 AND e.asset_id=r.through AND e.ticket_id=?2 AND e.kind=x'637573746f6d65725f7265706c79')))`
SQLITE_TICKET_DIRECT_MARKER :: `(CASE WHEN ?4=?2 OR (?4!=zeroblob(8) AND EXISTS(
 SELECT 1 FROM ticket_entry_metadata e WHERE e.workspace=?1 AND e.asset_id=?4 AND e.ticket_id=?2 AND e.kind=x'637573746f6d65725f7265706c79')) THEN ?4 END)`
SQLITE_TICKET_ROOT_READ :: `(` + SQLITE_TICKET_DIRECT_MARKER + ` IS NOT NULL OR ` + SQLITE_TICKET_READ_FLOOR + ` IS NOT NULL)`
// A marker on the original request acknowledges no replies, even when a
// forward reference gives a reply a lower ID than its ticket.
SQLITE_TICKET_DIRECT_READ :: `max(coalesce(nullif(` + SQLITE_TICKET_DIRECT_MARKER + `,?2),zeroblob(8)),coalesce(` + SQLITE_TICKET_READ_FLOOR + `,zeroblob(8)))`
SQLITE_TICKET_TEMP_READ :: `max(coalesce(nullif(` + SQLITE_TICKET_MARKER + `,?2),zeroblob(8)),coalesce(` + SQLITE_TICKET_READ_FLOOR + `,zeroblob(8)))`

// Seek the newest values; only unread customer replies need a range scan.
SQLITE_TICKET_LATEST_TIME :: `(SELECT created_at FROM ticket_entry_metadata INDEXED BY ticket_entry_time
 WHERE workspace=?1 AND ticket_id=?2 ORDER BY created_at DESC LIMIT 1)`
SQLITE_TICKET_REPLY_SEEKS :: `
 coalesce((SELECT asset_id FROM ticket_entry_metadata INDEXED BY ticket_entry_kind
 WHERE workspace=?1 AND ticket_id=?2 AND kind=x'637573746f6d65725f7265706c79' ORDER BY asset_id DESC LIMIT 1),zeroblob(8)),
 coalesce((SELECT asset_id FROM ticket_entry_metadata INDEXED BY ticket_entry_kind
 WHERE workspace=?1 AND ticket_id=?2 AND kind=x'7075626c69635f7265706c79' ORDER BY asset_id DESC LIMIT 1),zeroblob(8)),
 (SELECT count(*) FROM ticket_entry_metadata INDEXED BY ticket_entry_kind
 WHERE workspace=?1 AND ticket_id=?2 AND kind=x'637573746f6d65725f7265706c79' AND asset_id>`
SQLITE_TICKET_REPLY_ACTIVITY :: SQLITE_TICKET_REPLY_SEEKS + SQLITE_TICKET_DIRECT_READ + `)`

// LIMIT prevents SQLite from flattening the one-row source and repeating its lookups.
SQLITE_TICKET_INDEXED_ACTIVITY :: `SELECT marker IS NOT NULL OR floor IS NOT NULL,
 coalesce((SELECT last_activity_at FROM ticket_activity WHERE workspace=?1 AND asset_id=?2),?3),` +
 SQLITE_TICKET_REPLY_SEEKS + `max(coalesce(nullif(marker,?2),zeroblob(8)),coalesce(floor,zeroblob(8))))
 FROM (SELECT ` + SQLITE_TICKET_DIRECT_MARKER + ` AS marker,` + SQLITE_TICKET_READ_FLOOR + ` AS floor LIMIT 1)`

sqlite_ticket_candidate :: proc(
	store: ^db.Store,
	request: ^db.Request,
	q: Ticket_Query,
	id: u64,
	insert: ^sql.Statement,
	accepted: ^bool,
	read_through: u64,
	prepared_asset: ^SQLite_Asset_Read_Statements,
	prepared_activity: ^^sql.Statement,
	page_arena: ^virtual.Arena,
	page_asset: ^pr.Asset,
	page_activity: ^Ticket_Activity,
	projected: ^sql.Statement,
	indexed_activity := false,
) -> c.int {
	indexed_title := insert == nil && q.sort == "title"
	arena: virtual.Arena
	scratch: virtual.Arena_Temp
	candidate_arena := page_arena
	if page_asset != nil {
		scratch = virtual.arena_temp_begin(page_arena)
	} else {
		if virtual.arena_init_growing(&arena) != nil do return sql.NOMEM
		candidate_arena = &arena
	}
	context.allocator = virtual.arena_allocator(candidate_arena)
	defer {
		if page_asset == nil {
			virtual.arena_destroy(&arena)
		} else if accepted^ {
			virtual.arena_temp_ignore(scratch)
		} else {
			virtual.arena_temp_end(scratch)
		}
	}
	// The ordered scan already supplies the filter fields, so the combined
	// asset and activity statement only runs for candidates that pass them.
	combined := projected != nil && q.mode == "attention"
	asset: pr.Asset
	found: bool
	rc: c.int
	if !combined {
		asset, found, rc = sqlite_read_asset(store, request.workspace, request.actor, id, false, prepared = prepared_asset)
		if rc != sql.OK do return rc
		if !found do return sql.CORRUPT
	}
	m: Ticket_Preview
	follow_up: i64
	if projected != nil {
		// These views live only until the candidate scan advances.
		m.status = string(sql.column_bytes_view(projected, 1))
		m.assignee = string(sql.column_bytes_view(projected, 2))
		m.company_id = string(sql.column_bytes_view(projected, 3))
		m.priority = string(sql.column_bytes_view(projected, 4))
		follow_up = sql.column_int64(projected, 5)
	} else {
		valid: bool
		m, valid = parse_ticket_preview(asset.preview, context.allocator)
		if !valid do return sql.OK
		follow_up, _ = ticket_follow_up_time(m.follow_up_at)
	}
	if m.priority == "" do m.priority = "normal"
	now_ms := request.timestamp / 1_000_000
	due := follow_up > 0 && follow_up <= now_ms
	if q.priority != "" && m.priority != q.priority do return sql.OK
	if q.follow_up == "due" && !due do return sql.OK
	if q.status != "" && m.status != q.status || q.assignee != "" && m.assignee != q.assignee || q.company != "" && m.company_id != q.company do return sql.OK
	if q.mode == "attention" && m.assignee != "" && m.assignee != request.actor do return sql.OK
	local, s: ^sql.Statement
	defer if prepared_activity == nil do sql.finalize(local)
	activity_column: c.int
	if combined {
		if prepared_asset.header == nil {
			query ::
				"SELECT " +
				SQLITE_ASSET_HEADER_COLUMNS +
				",x''," + SQLITE_TICKET_ROOT_READ + ",coalesce(" +
				SQLITE_TICKET_LATEST_TIME +
				",created_at)," +
				SQLITE_TICKET_REPLY_ACTIVITY +
				" FROM assets WHERE workspace=?1 AND id=?2"
			rc = sql.prepare_v2(store.db, query, -1, &prepared_asset.header, nil)
			if rc != sql.OK do return rc
		}
		s = prepared_asset.header
		activity_column = 10
	} else {
		statement := prepared_activity if prepared_activity != nil else &local
		if statement^ == nil {
			query: cstring = `SELECT
 (` + SQLITE_TICKET_MARKER + ` IS NOT NULL OR ` + SQLITE_TICKET_READ_FLOOR + ` IS NOT NULL),
 coalesce(max(created_at),?3),
 coalesce(max(CASE WHEN kind=x'637573746f6d65725f7265706c79' THEN asset_id END),x'0000000000000000'),
 coalesce(max(CASE WHEN kind=x'7075626c69635f7265706c79' THEN asset_id END),x'0000000000000000'),
 coalesce(sum(kind=x'637573746f6d65725f7265706c79' AND asset_id>` + SQLITE_TICKET_TEMP_READ + `),0)
 FROM ticket_entry_metadata INDEXED BY ticket_entry_time WHERE workspace=?1 AND ticket_id=?2`
			if q.mode == "attention" || indexed_title || projected != nil do query = "SELECT " + SQLITE_TICKET_ROOT_READ + ",coalesce(" + SQLITE_TICKET_LATEST_TIME + ",?3)," + SQLITE_TICKET_REPLY_ACTIVITY
			if indexed_activity do query = SQLITE_TICKET_INDEXED_ACTIVITY
			rc = sql.prepare_v2(store.db, query, -1, statement, nil)
			if rc != sql.OK do return rc
		}
		s = statement^
	}
	defer if prepared_activity != nil do sql.reset(s)
	if rc = sql.bind_bytes(s, 1, transmute([]byte)request.workspace); rc != sql.OK do return rc
	if rc = sql.bind_id(s, 2, id); rc != sql.OK do return rc
	if !combined {
		if rc = sql.bind_int64(s, 3, asset.created_at); rc != sql.OK do return rc
	}
	if q.mode == "attention" || indexed_activity || indexed_title || projected != nil {
		if rc = sql.bind_id(s, 4, read_through); rc != sql.OK do return rc
	}
	if rc = sql.step(s); rc != sql.ROW do return sql.CORRUPT if combined && rc == sql.DONE else rc
	if combined {
		defer if prepared_asset.attachments != nil do sql.reset(prepared_asset.attachments)
		asset, found, rc = sqlite_read_asset_row(store, request.workspace, request.actor, id, s, &prepared_asset.attachments)
		if rc != sql.OK do return rc
		if !found do return sql.CORRUPT
	}
	latest, latest_rc := sql.column_id(s, activity_column + 2); if latest_rc != sql.OK do return latest_rc
	reply, reply_rc := sql.column_id(s, activity_column + 3); if reply_rc != sql.OK do return reply_rc
	if latest == 0 do latest = id
	timestamp := max(asset.created_at, sql.column_int64(s, activity_column + 1))
	unread := sql.column_int64(s, activity_column + 4) + (sql.column_int64(s, activity_column) == 0 && string(asset.owner) != request.actor ? 1 : 0)
	if m.status == "closed" || m.status == "resolved" do unread = 0
	paused := latest == id && (m.status == "waiting_customer" || m.status == "resolved" || m.status == "closed")
	waiting := reply <= latest && !paused
	if q.mode == "attention" && !waiting && unread == 0 && !due do return sql.OK
	if insert == nil {
		// A match beyond the limit only establishes that another page exists.
		if page_asset != nil {
			page_asset^ = asset
			page_activity^ = {
				unread        = int(unread),
				waiting       = waiting,
				follow_up_due = due,
				latest        = fmt.aprint(latest),
				timestamp     = fmt.aprint(timestamp),
			}
		}
		accepted^ = true
		return sql.OK
	}
	number: i64; text: string
	switch q.sort {
	case "id":
		number = i64(id) // Preserve the existing signed value cursor.
	case "priority":
		switch m.priority {case "low":
			number = 0; case "normal":
			number = 1; case "high":
			number = 2; case "urgent":
			number = 3}
	case "follow_up_at":
		number = follow_up
	case "activity", "":
		number = timestamp
	case "title":
		text = m.title
	case "status":
		text = m.status
	case "assignee":
		text = m.assignee
	case "company_id", "contact_id":
		value := q.sort == "company_id" ? m.company_id : m.contact_id
		linked_id, _ := strconv.parse_u64(value)
		linked, present, linked_rc := sqlite_read_asset(store, request.workspace, request.actor, linked_id, false)
		if linked_rc != sql.OK do return linked_rc
		name: struct {
			title: string,
		}
		if present do _ = json.unmarshal(linked.preview, &name)
		text = name.title
		if text == "" && value != "" do text = fmt.aprint("#", value)
		if q.sort == "contact_id" && value == "" do text = m.requester_name != "" ? m.requester_name : m.requester
	}
	text = strings.to_lower(text)
	if rc = sql.bind_id(insert, 1, id); rc != sql.OK do return rc
	for value, i in ([4]i64{number, unread, waiting ? 1 : 0, due ? 1 : 0}) {if rc = sql.bind_int64(insert, c.int(i + 2), value); rc != sql.OK do return rc}
	for value, i in ([3]string{text, fmt.aprint(latest), fmt.aprint(timestamp)}) {if rc = sql.bind_bytes(insert, c.int(i + 6), transmute([]byte)value); rc != sql.OK do return rc}
	if rc = sql.step(insert); rc != sql.DONE do return rc
	accepted^ = true
	return sql.reset(insert)
}

// Limit each index range before merging. A cursor can be deep inside one
// company; an OR over the two ranges can walk all earlier IDs in that group.
sqlite_ticket_indexed_page_sql :: proc(sort: string, descending, continued: bool, allocator: mem.Allocator, candidates_only := false) -> cstring {
	table, key, prefix := "ticket_register_sort", "contact_key", "ticket_contact"
	switch sort {
	case "company_id":
		table, key, prefix = "ticket_company_sort", "sort_key", "ticket_company"
	case "status":
		key, prefix = "status_key", "ticket_status"
	case "assignee":
		key, prefix = "assignee_key", "ticket_assignee"
	}
	direction, suffix, comparison := "ASC", "asc", ">"
	if descending {direction, suffix, comparison = "DESC", "desc", "<"}
	index := fmt.aprintf("%s_%s", prefix, suffix, allocator = allocator)
	source: string
	if !continued {
		source = fmt.aprintf(
			`SELECT asset_id,%s AS sort_key FROM %s INDEXED BY %s
 WHERE workspace=?1 ORDER BY sort_key %s,asset_id DESC LIMIT ?4`,
			key,
			table,
			index,
			direction,
			allocator = allocator,
		)
	} else {
		source = fmt.aprintf(
			`SELECT * FROM (
 SELECT asset_id,%s AS sort_key FROM %s INDEXED BY %s
 WHERE workspace=?1 AND %s=?3 AND asset_id<?2 ORDER BY asset_id DESC LIMIT ?4)
 UNION ALL SELECT * FROM (
 SELECT asset_id,%s AS sort_key FROM %s INDEXED BY %s
 WHERE workspace=?1 AND %s%s?3 ORDER BY sort_key %s,asset_id DESC LIMIT ?4)
 ORDER BY sort_key %s,asset_id DESC LIMIT ?4`,
			key,
			table,
			index,
			key,
			key,
			table,
			index,
			key,
			comparison,
			direction,
			direction,
			allocator = allocator,
		)
	}
	if candidates_only do return strings.clone_to_cstring(source, allocator)
	// Seek the newest values for each candidate. Only the unread customer
	// reply count needs to walk a range of entries.
	// MIN(i64) leaves the ticket's own creation time unchanged when it has no entries.
	return strings.clone_to_cstring(
		fmt.aprintf(
			`WITH page AS MATERIALIZED (%s)
 SELECT p.asset_id,p.sort_key,(r.through IS NOT NULL OR f.through IS NOT NULL),
 coalesce((SELECT created_at FROM ticket_entry_metadata INDEXED BY ticket_entry_time
 WHERE workspace=?1 AND ticket_id=p.asset_id ORDER BY created_at DESC LIMIT 1),-9223372036854775808),
 coalesce((SELECT asset_id FROM ticket_entry_metadata INDEXED BY ticket_entry_kind
 WHERE workspace=?1 AND ticket_id=p.asset_id AND kind=x'637573746f6d65725f7265706c79' ORDER BY asset_id DESC LIMIT 1),zeroblob(8)),
 coalesce((SELECT asset_id FROM ticket_entry_metadata INDEXED BY ticket_entry_kind
 WHERE workspace=?1 AND ticket_id=p.asset_id AND kind=x'7075626c69635f7265706c79' ORDER BY asset_id DESC LIMIT 1),zeroblob(8)),
 (SELECT count(*) FROM ticket_entry_metadata INDEXED BY ticket_entry_kind
 WHERE workspace=?1 AND ticket_id=p.asset_id AND kind=x'637573746f6d65725f7265706c79' AND asset_id>max(coalesce(nullif(r.through,p.asset_id),zeroblob(8)),coalesce(f.through,zeroblob(8)))),
 m.status,m.follow_up_at
 FROM page p CROSS JOIN ticket_metadata m ON m.workspace=?1 AND m.asset_id=p.asset_id
 LEFT JOIN temp.nrc_ticket_reads r ON r.id=p.asset_id AND (r.through=p.asset_id OR EXISTS(
 SELECT 1 FROM ticket_entry_metadata e WHERE e.workspace=?1 AND e.asset_id=r.through AND e.ticket_id=p.asset_id AND e.kind=x'637573746f6d65725f7265706c79'))
 LEFT JOIN ticket_read_floor f ON f.workspace=?1 AND f.asset_id=p.asset_id
 ORDER BY p.sort_key %s,p.asset_id DESC`,
			source,
			direction,
			allocator = allocator,
		),
		allocator,
	)
}

sqlite_bind_ticket_indexed_page :: proc(s: ^sql.Statement, workspace, key: string, cursor: u64, limit: int) -> c.int {
	if rc := sql.bind_bytes(s, 1, transmute([]byte)workspace); rc != sql.OK do return rc
	if cursor != 0 {
		if rc := sql.bind_id(s, 2, cursor); rc != sql.OK do return rc
		if rc := sql.bind_bytes(s, 3, transmute([]byte)key); rc != sql.OK do return rc
	}
	return sql.bind_int64(s, 4, i64(limit + 1))
}

sqlite_load_ticket_reads :: proc(store: ^db.Store, reads: []db.Ticket_Read_Cursor, candidates: map[u64]bool) -> c.int {
	if len(reads) == 0 do return sql.OK
	s: ^sql.Statement
	rc := sql.prepare_v2(store.db, "INSERT INTO temp.nrc_ticket_reads VALUES(?1,?2) ON CONFLICT(id) DO UPDATE SET through=excluded.through", -1, &s, nil)
	if rc != sql.OK do return rc
	defer sql.finalize(s)
	for read in reads {
		if candidates != nil && !candidates[read.id] do continue
		if rc = sql.bind_id(s, 1, read.id); rc != sql.OK do return rc
		if rc = sql.bind_id(s, 2, read.through); rc != sql.OK do return rc
		if rc = sql.step(s); rc != sql.DONE do return rc
		if rc = sql.reset(s); rc != sql.OK do return rc
	}
	return sql.OK
}

sqlite_ticket_decimal_digits :: proc(value: u64) -> int {
	digits := 1
	for n := value; n >= 10; n /= 10 {digits += 1}
	return digits
}

sqlite_query_tickets :: proc(store: ^db.Store, request: ^db.Request, output: ^db.Command_Output) -> c.int {
	req, err := pr.parseTicketQueryRequest(request.body); if err != nil do return sql.CONSTRAINT
	backing := context.allocator
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil do return sql.NOMEM
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	q, error := parse_ticket_query(req.query, a)
	if error != "" do return sqlite_command_error(output, .C_QueryTickets, req.correlation_id, error)
	if q.mode == "attention" do q.omit_total_count = true
	page: Ticket_Page_Metadata
	assets: [250]pr.Asset
	count := 0
	if q.mode == "read" {
		if rc := sqlite_ticket_upload(store, request, output); rc != sql.OK do return rc
		if len(output.ticket_reads) < len(request.ticket_reads) {
			discarded := make([dynamic]string, 0, len(request.ticket_reads) - len(output.ticket_reads), a)
			kept := 0
			for read in request.ticket_reads {
				if kept < len(output.ticket_reads) && read == output.ticket_reads[kept] {kept += 1; continue}
				append(&discarded, fmt.aprint(read.id, allocator = a))
			}
			page.discarded_reads = discarded[:]
		}
	} else {
		defer sql.exec(
			store.db,
			"DROP TABLE IF EXISTS temp.nrc_ticket_candidates; DROP TABLE IF EXISTS temp.nrc_ticket_reads; DROP TABLE IF EXISTS temp.nrc_ticket_hits; DROP TABLE IF EXISTS temp.nrc_ticket_requested",
			nil,
			nil,
			nil,
		)
		rc: c.int
		metadata_source := "ticket_metadata m"
		requested: map[u64]bool
		if q.search_results && q.mode != "entries" {
			rc = sql.exec(store.db, "CREATE TEMP TABLE nrc_ticket_requested(id BLOB PRIMARY KEY) WITHOUT ROWID", nil, nil, nil)
			if rc != sql.OK do return rc
			s: ^sql.Statement
			rc = sql.prepare_v2(store.db, "INSERT INTO temp.nrc_ticket_requested VALUES(?1)", -1, &s, nil)
			if rc != sql.OK do return rc
			defer sql.finalize(s)
			requested = make(map[u64]bool, len(q.ids), a)
			for value in q.ids {
				id, _ := strconv.parse_u64(value)
				if requested[id] do continue
				requested[id] = true
				if rc = sql.bind_id(s, 1, id); rc != sql.OK do return rc
				if rc = sql.step(s); rc != sql.DONE do return rc
				if rc = sql.reset(s); rc != sql.OK do return rc
			}
			// Keep the bounded ID set outermost even when a projected filter has an index.
			metadata_source = "temp.nrc_ticket_requested ids CROSS JOIN ticket_metadata m ON m.asset_id=ids.id"
		}
		// Apply projected filters before ranking. Text search and attention still
		// need bodies or per-actor reply state to decide which tickets qualify.
		title_key := q.sort == "title"
		due_order := q.sort == "follow_up_at" && q.follow_up == "due"
		ranked_page :=
			q.mode == "" &&
			!q.search_results &&
			(title_key ? q.cursor.number == "0" || q.cursor.number == "" : q.cursor.text == "" &&
			 (due_order || q.sort == "activity" || q.sort == "" || q.sort == "priority"))
		filter := "m.workspace=?1"
		if q.mode != "entries" {
			filter = fmt.aprintf(
				"%s%s%s%s%s%s",
				filter,
				q.status == "" ? "" : " AND m.status=?5",
				q.assignee == "" ? "" : " AND m.assignee=?6",
				q.company == "" ? "" : " AND m.company_id=?7",
				q.priority == "" ? "" : (q.priority == "normal" ? " AND m.priority IN (x'',?8)" : " AND m.priority=?8"),
				q.follow_up == "due" ? " AND m.follow_up_at>0 AND m.follow_up_at<=?9" : "",
				allocator = a,
			)
		}
		metadata_filter := filter
		projected_text := ranked_page && q.search != "" && q.omit_total_count && q.sort == "activity" && q.descending
		rank_term := ""
		if projected_text {
			term := strings.to_lower(strings.trim_space(q.search), allocator = a)
			if strings.rune_count(term) >= 3 && !strings.contains(term, "\x00") && !strings.contains(term, TICKET_FTS_NUL) {
				ready: bool
				if ready, rc = sqlite_ticket_rank_search_ready(store, request.workspace); rc != sql.OK do return rc
				if ready do rank_term = term
			}
		}
		if q.mode != "entries" && q.search != "" && rank_term == "" {
			rc = sql.exec(store.db, "CREATE TEMP TABLE nrc_ticket_hits(id BLOB PRIMARY KEY) WITHOUT ROWID", nil, nil, nil)
			if rc != sql.OK do return rc
			source := fmt.aprintf(
				`SELECT m.asset_id,m.title,m.requester,m.requester_name,a.payload_encoding,a.payload_raw_len,a.payload
 FROM %s CROSS JOIN assets a ON a.workspace=m.workspace AND a.id=m.asset_id WHERE %s`,
				metadata_source,
				filter,
				allocator = a,
			)
			if rc = sqlite_ticket_search_ids(store, request, strings.clone_to_cstring(source, a), q); rc != sql.OK do return rc
			filter = fmt.aprintf("%s AND m.asset_id IN (SELECT id FROM temp.nrc_ticket_hits)", filter, allocator = a)
		}
		direction := q.descending ? "DESC" : "ASC"; comparison := q.descending ? "<" : ">"
		cursor, _ := strconv.parse_u64(q.cursor.id); number, _ := strconv.parse_i64(q.cursor.number)
		limit := q.limit == 0 ? 50 : q.limit
		indexed_title := ranked_page && title_key && !q.descending && filter == "m.workspace=?1"
		indexed_activity := ranked_page && q.search == "" && (q.sort == "activity" || q.sort == "") && q.descending && filter == "m.workspace=?1"
		indexed_priority := ranked_page && q.sort == "priority" && (filter == "m.workspace=?1" || filter == "m.workspace=?1 AND m.status=?5 AND m.assignee=?6")
		projected_hits := projected_text || (q.search_results && q.mode == "" && q.omit_total_count && q.sort == "activity" &&
			q.descending && q.cursor.text == "" && filter == "m.workspace=?1")
		if !indexed_activity && !indexed_title && !indexed_priority && !projected_hits {
			rc = sql.exec(store.db, "CREATE TEMP TABLE nrc_ticket_reads(id BLOB PRIMARY KEY,through BLOB) WITHOUT ROWID", nil, nil, nil)
			if rc != sql.OK do return rc
		}
		indexed_page := false
		indexed_sort := q.sort == "company_id" || q.sort == "contact_id" || q.sort == "status" || q.sort == "assignee"
		if q.mode == "" &&
		   indexed_sort &&
		   !q.search_results &&
		   q.search == "" &&
		   q.status == "" &&
		   q.assignee == "" &&
		   q.company == "" &&
		   q.priority == "" &&
		   q.follow_up != "due" &&
		   (cursor == 0 || number == 0) {
			s: ^sql.Statement
			private_guard := ""
			if q.sort == "company_id" do private_guard = " AND NOT EXISTS(SELECT 1 FROM ticket_company_sort INDEXED BY ticket_company_private WHERE workspace=?1 AND sort_key IS NULL)"
			if q.sort == "contact_id" do private_guard = " AND NOT EXISTS(SELECT 1 FROM ticket_register_sort INDEXED BY ticket_contact_private WHERE workspace=?1 AND contact_key IS NULL)"
			ready := fmt.aprintf(
				`SELECT NOT EXISTS(SELECT 1 FROM ticket_company_backfill)%s,
 coalesce((SELECT total FROM ticket_company_totals WHERE workspace=?1),0)`,
				private_guard,
				allocator = a,
			)
			rc = sql.prepare_v2(store.db, strings.clone_to_cstring(ready, a), -1, &s, nil)
			if rc != sql.OK do return rc
			defer sql.finalize(s)
			if rc = sql.bind_bytes(s, 1, transmute([]byte)request.workspace); rc != sql.OK do return rc
			if rc = sql.step(s); rc != sql.ROW do return rc
			indexed_page = sql.column_int64(s, 0) != 0
			if indexed_page && !q.omit_total_count do page.total_count = int(sql.column_int64(s, 1))
		}
		candidates := requested
		// The continuation needs two index ranges, so it takes more saved
		// inserts to pay for the extra candidate query.
		min_reads_to_filter := 128 if cursor == 0 else 256
		if indexed_page && len(request.ticket_reads) >= min_reads_to_filter {
			// These index orders do not depend on read markers. Use the exact
			// same cursor range and lookahead as the response query below.
			s: ^sql.Statement
			source := sqlite_ticket_indexed_page_sql(q.sort, q.descending, cursor != 0, a, candidates_only = true)
			rc = sql.prepare_v2(store.db, source, -1, &s, nil)
			if rc != sql.OK do return rc
			defer sql.finalize(s)
			if rc = sqlite_bind_ticket_indexed_page(s, request.workspace, q.cursor.text, cursor, limit); rc != sql.OK do return rc
			candidates = make(map[u64]bool, limit + 1, a)
			for {
				rc = sql.step(s); if rc == sql.DONE do break
				if rc != sql.ROW do return rc
				id, id_rc := sql.column_id(s, 0); if id_rc != sql.OK do return id_rc
				candidates[id] = true
			}
		}
		attention := q.mode == "attention"
		direct_reads := attention || indexed_activity || indexed_title || indexed_priority || projected_hits
		if !direct_reads {
			if rc = sqlite_load_ticket_reads(store, request.ticket_reads, candidates); rc != sql.OK do return rc
		}
		// Other search-result orders can still reuse statements across candidates
		// and response assembly, even when they use temporary read markers.
		reuse_statements := direct_reads || (q.search_results && q.mode != "entries")
		prepared: SQLite_Asset_Read_Statements
		activity_statement: ^sql.Statement
		defer {
			sql.finalize(activity_statement)
			sql.finalize(prepared.attachments)
			sql.finalize(prepared.header)
		}
		fast := attention && q.sort == "id" && q.descending && (cursor == 0 || (number == i64(cursor) && q.cursor.text == ""))
		ordered := fast || indexed_title || indexed_priority || projected_hits
		direct_activity: []Ticket_Activity
		title_keys: [250]string
		priority_keys: [250]i64
		matched := 0
		rows: ^sql.Statement
		defer sql.finalize(rows)
		if indexed_page {
			source := sqlite_ticket_indexed_page_sql(q.sort, q.descending, cursor != 0, a)
			rc = sql.prepare_v2(store.db, source, -1, &rows, nil)
			if rc != sql.OK do return rc
			if rc = sqlite_bind_ticket_indexed_page(rows, request.workspace, q.cursor.text, cursor, limit); rc != sql.OK do return rc
		} else {
			if ordered {
				direct_activity = make([]Ticket_Activity, limit, a)
			} else {
				rc = sql.exec(
					store.db,
					`CREATE TEMP TABLE nrc_ticket_candidates(id BLOB PRIMARY KEY,number INTEGER,unread INTEGER,waiting INTEGER,due INTEGER,text BLOB,latest BLOB,timestamp BLOB) WITHOUT ROWID`,
					nil,
					nil,
					nil,
				)
				if rc != sql.OK do return rc
			}
			if q.mode == "entries" {
				parent, _ := strconv.parse_u64(q.parent)
				key := pr.Asset {
					asset_id = parent,
				}
				// Restrict the scan to this parent's children, not all workspace assets.
				rc = sqlite_projection_write(
					store,
					`INSERT INTO temp.nrc_ticket_candidates SELECT id,created_at,0,0,0,x'',x'',x'' FROM assets INDEXED BY assets_parent
 WHERE workspace=?1 AND parent_id=?2 AND parent_type=?3 AND asset_type=?4`,
					request.workspace,
					&key,
					{i64(pr.ParentType.Asset), i64(pr.AssetType.TicketEntry)},
				)
				if rc != sql.OK do return rc
			} else {
				s: ^sql.Statement; insert: ^sql.Statement
				source: cstring
				if !ranked_page && !fast {
					if q.mode == "attention" do filter = fmt.aprintf("%s AND m.assignee IN (x'',?2)", filter, allocator = a)
					source = strings.clone_to_cstring(fmt.aprintf("SELECT m.asset_id FROM %s WHERE %s", metadata_source, filter, allocator = a), a)
				}
				if fast do source = `SELECT asset_id,status,assignee,company_id,priority,follow_up_at FROM ticket_metadata INDEXED BY ticket_assignee WHERE workspace=?1 AND assignee=?2 AND asset_id<=?3 AND asset_id>=?4
 UNION ALL SELECT asset_id,status,assignee,company_id,priority,follow_up_at FROM ticket_metadata INDEXED BY ticket_assignee WHERE workspace=?1 AND assignee=x'' AND ?2!=x'' AND asset_id<=?3 AND asset_id>=?4 ORDER BY asset_id DESC`
				if fast && q.search != "" do source = `SELECT h.id,m.status,m.assignee,m.company_id,m.priority,m.follow_up_at FROM temp.nrc_ticket_hits h CROSS JOIN ticket_metadata m
 WHERE h.id BETWEEN ?4 AND ?3 AND m.workspace=?1 AND m.asset_id=h.id AND m.assignee IN (x'',?2) ORDER BY h.id DESC`
				if fast && q.search_results {
					query := fmt.aprintf(
						`SELECT ids.id,m.status,m.assignee,m.company_id,m.priority,m.follow_up_at FROM %s
 WHERE ids.id BETWEEN ?4 AND ?3 AND m.workspace=?1 AND m.assignee IN (x'',?2)%s ORDER BY ids.id DESC`,
						metadata_source,
						q.search == "" ? "" : " AND ids.id IN (SELECT id FROM temp.nrc_ticket_hits)",
						allocator = a,
					)
					source = strings.clone_to_cstring(query, a)
				}
				if rank_term != "" {
					source = sqlite_ticket_rank_search_source(metadata_filter, cursor != 0, a)
				} else if projected_text {
					// Try only a bounded cursor-local range. If it cannot fill the
					// page and lookahead, sort the hits instead of scanning the shard.
					seek := " AND (p.last_activity_at,p.asset_id)<(?3,?2)" if cursor != 0 else ""
					source = fmt.caprintf(`WITH nearby AS MATERIALIZED (
 SELECT p.asset_id,p.last_activity_at FROM (
  SELECT p.asset_id,p.last_activity_at FROM ticket_activity p INDEXED BY ticket_activity_order
  WHERE p.workspace=?1%s ORDER BY p.last_activity_at DESC,p.asset_id DESC LIMIT 4*?4
 ) p CROSS JOIN temp.nrc_ticket_hits h ON h.id=p.asset_id
 CROSS JOIN ticket_metadata m ON m.asset_id=p.asset_id
 WHERE %s ORDER BY p.last_activity_at DESC,p.asset_id DESC LIMIT ?4
 ), fallback AS (
 SELECT p.asset_id,p.last_activity_at FROM temp.nrc_ticket_hits h
 CROSS JOIN ticket_metadata m ON m.asset_id=h.id
 CROSS JOIN ticket_activity p ON p.workspace=m.workspace AND p.asset_id=m.asset_id
 WHERE %s%s ORDER BY p.last_activity_at DESC,p.asset_id DESC
 LIMIT CASE WHEN (SELECT count(*) FROM nearby)<?4 THEN ?4 ELSE 0 END
 ) SELECT asset_id FROM (
 SELECT * FROM nearby WHERE (SELECT count(*) FROM nearby)=?4 UNION ALL SELECT * FROM fallback
 ) ORDER BY last_activity_at DESC,asset_id DESC`, seek, metadata_filter, metadata_filter, seek, allocator = a)
				} else if projected_hits {
					// Sort only the supplied IDs. The projection supplies the same
					// cursor key without reading the conversations of off-page hits.
					source = `SELECT p.asset_id FROM temp.nrc_ticket_requested ids
 CROSS JOIN ticket_metadata m ON m.workspace=?1 AND m.asset_id=ids.id
 CROSS JOIN ticket_activity p ON p.workspace=m.workspace AND p.asset_id=m.asset_id
 WHERE ?2=zeroblob(8) OR (p.last_activity_at,p.asset_id)<(?3,?2)
 ORDER BY p.last_activity_at DESC,p.asset_id DESC LIMIT ?4`
				} else if indexed_activity {
					source = `SELECT p.asset_id FROM ticket_activity p INDEXED BY ticket_activity_order
 WHERE p.workspace=?1 AND EXISTS(SELECT 1 FROM ticket_metadata m WHERE m.workspace=p.workspace AND m.asset_id=p.asset_id)
 ORDER BY p.last_activity_at DESC,p.asset_id DESC LIMIT ?4`
					if cursor != 0 do source = `SELECT p.asset_id FROM ticket_activity p INDEXED BY ticket_activity_order
 WHERE p.workspace=?1 AND (p.last_activity_at,p.asset_id)<(?3,?2)
 AND EXISTS(SELECT 1 FROM ticket_metadata m WHERE m.workspace=p.workspace AND m.asset_id=p.asset_id)
 ORDER BY p.last_activity_at DESC,p.asset_id DESC LIMIT ?4`
				} else if indexed_title {
					source = `SELECT asset_id,title_key FROM ticket_metadata INDEXED BY ticket_title_order
 WHERE workspace=?1 ORDER BY title_key,asset_id DESC LIMIT ?4`
					// Bound both ranges before merging: a large title tie must not
					// make a deep cursor scan the preceding IDs again.
					if cursor != 0 do source = `SELECT asset_id,title_key FROM (
 SELECT asset_id,title_key FROM (SELECT asset_id,title_key FROM ticket_metadata INDEXED BY ticket_title_order
  WHERE workspace=?1 AND title_key=?3 AND asset_id<?2 ORDER BY asset_id DESC LIMIT ?4)
 UNION ALL
 SELECT asset_id,title_key FROM (SELECT asset_id,title_key FROM ticket_metadata INDEXED BY ticket_title_order
  WHERE workspace=?1 AND title_key>?3 ORDER BY title_key,asset_id DESC LIMIT ?4)
 ) ORDER BY title_key,asset_id DESC LIMIT ?4`
				} else if indexed_priority {
					index := "ticket_priority_order" if filter == "m.workspace=?1" else "ticket_priority_filtered_order"
					parts: [4]string
					n := 0
					// Within a rank, IDs descend in both directions. Seek past
					// the cursor only in its own rank, and bound each range before merging.
					for rank in 0 ..< 4 {
						if cursor != 0 && (q.descending ? i64(rank) > number : i64(rank) < number) do continue
						bound := " AND m.asset_id<?2" if cursor != 0 && i64(rank) == number else ""
						parts[n] = fmt.aprintf(
							`SELECT * FROM (SELECT m.asset_id id,%d rank FROM ticket_metadata m INDEXED BY %s
 WHERE %s AND m.priority_key=%d%s ORDER BY m.asset_id DESC LIMIT ?4)`,
							rank,
							index,
							filter,
							rank,
							bound,
							allocator = a,
						)
						n += 1
					}
					if n == 0 {
						source = fmt.caprintf(`SELECT m.asset_id FROM ticket_metadata m WHERE %s AND 0 LIMIT ?4`, filter, allocator = a)
					} else {
						source = fmt.caprintf(
							`WITH page AS MATERIALIZED (SELECT id,rank FROM (%s) ORDER BY rank %s,id DESC LIMIT ?4)
 SELECT p.id,m.status,m.assignee,m.company_id,m.priority,m.follow_up_at,p.rank FROM page p CROSS JOIN ticket_metadata m
 WHERE m.workspace=?1 AND m.asset_id=p.id ORDER BY p.rank %s,p.id DESC`,
							strings.join(parts[:n], " UNION ALL ", a),
							direction,
							direction,
							allocator = a,
						)
					}
				} else if ranked_page {
					join := " CROSS JOIN assets a ON a.workspace=m.workspace AND a.id=m.asset_id"
					key := `max(a.created_at,coalesce((SELECT e.created_at FROM ticket_entry_metadata e
 WHERE e.workspace=m.workspace AND e.ticket_id=m.asset_id ORDER BY e.created_at DESC LIMIT 1),a.created_at))`
					switch q.sort {
					case "title":
						join = ""; key = "m.title_key"
					case "priority":
						join = ""; key = "m.priority_key"
					case "follow_up_at":
						join = ""; key = "m.follow_up_at"
					}
					cursor_filter := q.descending ? "?2=zeroblob(8) OR sort_key<?3 OR (sort_key=?3 AND id<?2)" :
					                                "?2=zeroblob(8) OR sort_key>?3 OR (sort_key=?3 AND id<?2)"
					page_filter := filter
					// Both cursor keys are descending in the reverse ticket_follow_up scan.
					if due_order && q.descending && cursor != 0 {
						cursor_filter = "(sort_key,id)<(?3,?2)"
						// For a due cursor the tuple bound also implies follow_up_at<=now.
						// Keep ?9 bound, but let SQLite seek on both keys instead of on time alone.
						if number <= request.timestamp / 1_000_000 {
							page_filter, _ = strings.replace_all(filter, "m.follow_up_at<=?9", "?3<=?9", allocator = a)
						}
					}
					query := fmt.aprintf(
						`SELECT id FROM (SELECT m.asset_id id,%s sort_key FROM ticket_metadata m%s WHERE %s)
 WHERE %s
 ORDER BY sort_key %s,id DESC LIMIT ?4`,
						key,
						join,
						page_filter,
						cursor_filter,
						direction,
						allocator = a,
					)
					source = strings.clone_to_cstring(query, a)
				}
				rc = sql.prepare_v2(store.db, source, -1, &s, nil)
				if rc != sql.OK do return rc
				defer sql.finalize(s)
				if rc = sql.bind_bytes(s, 1, transmute([]byte)request.workspace); rc != sql.OK do return rc
				if rank_term != "" {if rc = sql.bind_bytes(s, 10, transmute([]byte)rank_term); rc != sql.OK do return rc}
				if !fast {
					if rc = sqlite_bind_ticket_filters(s, q, request.timestamp); rc != sql.OK do return rc
				}
				if ranked_page || projected_hits {
					if rc = sql.bind_id(s, 2, cursor); rc != sql.OK do return rc
					if title_key {rc = sql.bind_bytes(s, 3, transmute([]byte)q.cursor.text)} else {rc = sql.bind_int64(s, 3, number)}
					if rc != sql.OK do return rc
					if rc = sql.bind_int64(s, 4, i64(limit + 1)); rc != sql.OK do return rc
				}
				if q.mode == "attention" {
					if rc = sql.bind_bytes(s, 2, transmute([]byte)request.actor); rc != sql.OK do return rc
				}
				defer sql.finalize(insert)
				if !ordered {
					rc = sql.prepare_v2(store.db, "INSERT INTO temp.nrc_ticket_candidates VALUES(?1,?2,?3,?4,?5,?6,?7,?8)", -1, &insert, nil)
					if rc != sql.OK do return rc
				}
				// The wire cursor orders IDs as signed numbers. Seek positive IDs
				// first, then negative IDs, retaining bounded unsigned index scans.
				for phase in 0 ..< (fast ? 2 : 1) {
					if fast {
						if phase == 0 && cursor != 0 && i64(cursor) < 0 do continue
						lower := phase == 0 ? u64(0) : u64(max(i64)) + 1
						upper := phase == 0 ? u64(max(i64)) : max(u64)
						if cursor != 0 && (phase == 0 || i64(cursor) < 0) do upper = cursor - 1
						if upper < lower do continue
						if rc = sql.bind_id(s, 3, upper); rc != sql.OK do return rc
						if rc = sql.bind_id(s, 4, lower); rc != sql.OK do return rc
					}
					for {
						rc = sql.step(s); if rc == sql.DONE do break
						if rc != sql.ROW do return rc
						// These queries already select only matching tickets.
						if (indexed_title || projected_hits) && matched == limit {matched += 1; break}
						id, id_rc := sql.column_id(s, 0); if id_rc != sql.OK do return id_rc
						accepted := false
						// The fast scan already visits IDs in response order. Keep only
						// the page rows; the extra match is just for has_more.
						page_asset := &assets[matched] if ordered && matched < limit else nil
						page_activity := &direct_activity[matched] if ordered && matched < limit else nil
						read := sqlite_ticket_read_through(request.ticket_reads, id) if direct_reads else 0
						rc = sqlite_ticket_candidate(
							store,
							request,
							q,
							id,
							insert,
							&accepted,
							read,
							&prepared if reuse_statements else nil,
							&activity_statement if reuse_statements else nil,
							&arena,
							page_asset,
							page_activity,
							s if fast || indexed_priority else nil,
							indexed_activity || projected_hits,
						)
						if rc != sql.OK do return rc
						if accepted {
							if indexed_title do title_keys[matched] = strings.clone(string(sql.column_bytes_view(s, 1)), a)
							if indexed_priority && matched < limit do priority_keys[matched] = sql.column_int64(s, 6)
							matched += 1
						}
						if ordered && matched > limit do break
					}
					if ordered && matched > limit do break
					if rc = sql.reset(s); rc != sql.OK do return rc
				}
			}
			if !q.omit_total_count {
				s: ^sql.Statement
				count_sql: cstring = "SELECT count(*) FROM temp.nrc_ticket_candidates"
				if ranked_page {
					if filter == "m.workspace=?1" {
						count_sql = "SELECT coalesce((SELECT total FROM ticket_workspace_counts WHERE workspace=?1),0)"
					} else {
						count_sql = strings.clone_to_cstring(fmt.aprintf("SELECT count(*) FROM ticket_metadata m WHERE %s", filter, allocator = a), a)
					}
				}
				rc = sql.prepare_v2(store.db, count_sql, -1, &s, nil); if rc != sql.OK do return rc
				defer sql.finalize(s)
				if ranked_page {
					if rc = sql.bind_bytes(s, 1, transmute([]byte)request.workspace); rc != sql.OK do return rc
					if rc = sqlite_bind_ticket_filters(s, q, request.timestamp); rc != sql.OK do return rc
				}
				if rc = sql.step(s); rc != sql.ROW do return rc
				page.total_count = int(sql.column_int64(s, 0))
			}
			if !ordered {
				query := fmt.aprintf(
					`SELECT id,number,unread,waiting,due,text,latest,timestamp FROM temp.nrc_ticket_candidates
 WHERE ?1=x'0000000000000000' OR number%s?2 OR (number=?2 AND (text%s?3 OR (text=?3 AND id<?1)))
 ORDER BY number %s,text %s,id DESC LIMIT ?4`,
					comparison,
					comparison,
					direction,
					direction,
				)
				defer delete(query)
				text := strings.clone_to_cstring(query); defer delete(text)
				rc = sql.prepare_v2(store.db, text, -1, &rows, nil); if rc != sql.OK do return rc
				if rc = sql.bind_id(rows, 1, cursor); rc != sql.OK do return rc
				if rc = sql.bind_int64(rows, 2, number); rc != sql.OK do return rc
				if rc = sql.bind_bytes(rows, 3, transmute([]byte)q.cursor.text); rc != sql.OK do return rc
				if rc = sql.bind_int64(rows, 4, i64(limit) + 1); rc != sql.OK do return rc
			}
		}
		s := rows
		page.total_count_omitted = q.omit_total_count
		page.activity = make([dynamic]Ticket_Activity, 0, limit, a)
		// The compact JSON array adds just the encoded row and a comma. Keep
		// the cursor separate: its escaped length can change on every row.
		base_json, base_err := json.marshal(page, allocator = a)
		if base_err != nil do return sql.CONSTRAINT
		empty_cursor, empty_cursor_err := json.marshal(page.cursor, allocator = a)
		if empty_cursor_err != nil do return sql.CONSTRAINT
		base_size := pr.getSizeTicketPage({metadata = base_json}) - len(empty_cursor)
		empty_activity_size := 0
		decimal_cursor := fast || indexed_priority
		if decimal_cursor {
			empty_activity, activity_err := json.marshal(Ticket_Activity{}, allocator = a)
			if activity_err != nil do return sql.CONSTRAINT
			empty_activity_size = len(empty_activity)
		}
		rows_size := 0
		budget := min(pr.MAX_PROTOCOL_PAYLOAD_SIZE, output.limit - output.bytes - size_of(db.Command_Frame))
		for {
			id: u64
			if ordered {
				if count == matched do break
				if count == limit {page.has_more = true; break}
				id = assets[count].asset_id
			} else {
				rc = sql.step(s); if rc == sql.DONE do break
				if rc != sql.ROW do return rc
				if count == limit {page.has_more = true; break}
				id_rc: c.int
				id, id_rc = sql.column_id(s, 0); if id_rc != sql.OK do return id_rc
			}
			if !ordered {
				context.allocator = a
				asset, found, read_rc := sqlite_read_asset(
					store,
					request.workspace,
					request.actor,
					id,
					q.mode == "entries",
					prepared = &prepared if indexed_page || reuse_statements else nil,
				)
				if read_rc != sql.OK do return read_rc
				if !found do return sql.CORRUPT
				assets[count] = asset
			}
			activity: Ticket_Activity
			candidate_cursor: Ticket_Cursor
			if ordered {
				activity = direct_activity[count]
				if indexed_title do candidate_cursor = {fmt.aprint(id, allocator = a), "0", title_keys[count]}
				if projected_hits do candidate_cursor = {fmt.aprint(id, allocator = a), activity.timestamp, ""}
			} else if indexed_page {
				latest, latest_rc := sql.column_id(s, 4); if latest_rc != sql.OK do return latest_rc
				reply, reply_rc := sql.column_id(s, 5); if reply_rc != sql.OK do return reply_rc
				if latest == 0 do latest = id
				status := string(sql.column_bytes_view(s, 7))
				paused := latest == id && (status == "waiting_customer" || status == "resolved" || status == "closed")
				unread := 0
				if status != "resolved" && status != "closed" do unread = int(sql.column_int64(s, 6)) + (sql.column_int64(s, 2) == 0 && string(assets[count].owner) != request.actor ? 1 : 0)
				follow_up := sql.column_int64(s, 8)
				activity = {
					unread        = unread,
					waiting       = reply <= latest && !paused,
					follow_up_due = follow_up > 0 && follow_up <= request.timestamp / 1_000_000,
					latest        = fmt.aprint(latest, allocator = a),
					timestamp     = fmt.aprint(max(assets[count].created_at, sql.column_int64(s, 3)), allocator = a),
				}
				candidate_cursor = {fmt.aprint(id, allocator = a), "0", strings.clone(string(sql.column_bytes_view(s, 1)), a)}
			} else {
				activity = {
					unread        = int(sql.column_int64(s, 2)),
					waiting       = sql.column_int64(s, 3) != 0,
					follow_up_due = sql.column_int64(s, 4) != 0,
					latest        = strings.clone(string(sql.column_bytes_view(s, 6)), a),
					timestamp     = strings.clone(string(sql.column_bytes_view(s, 7)), a),
				}
				candidate_cursor = {
					fmt.aprint(id, allocator = a),
					fmt.aprint(sql.column_int64(s, 1), allocator = a),
					strings.clone(string(sql.column_bytes_view(s, 5)), a),
				}
			}
			cursor_size, activity_size: int
			if decimal_cursor {
				// The ID cursor and activity strings contain only decimal digits
				// and optional minus signs, so none require JSON escaping.
				id_digits := sqlite_ticket_decimal_digits(id)
				number_digits := 1 if indexed_priority else id_digits // Priority ranks are 0–3.
				// The wire sort key is signed. Take its magnitude in u64 so min(i64) fits.
				if fast && i64(id) < 0 do number_digits = 1 + sqlite_ticket_decimal_digits(max(u64) - id + 1)
				cursor_size = len(empty_cursor) + id_digits + number_digits
				activity_size = empty_activity_size + len(activity.latest) + len(activity.timestamp)
				// The zero value already accounts for one digit and two `false` values.
				for unread := activity.unread; unread >= 10; unread /= 10 {activity_size += 1}
				if activity.waiting do activity_size -= 1
				if activity.follow_up_due do activity_size -= 1
			} else {
				cursor_json, cursor_err := json.marshal(candidate_cursor)
				if cursor_err != nil do return sql.CONSTRAINT
				defer delete(cursor_json)
				activity_json, activity_err := json.marshal(activity)
				if activity_err != nil do return sql.CONSTRAINT
				defer delete(activity_json)
				cursor_size, activity_size = len(cursor_json), len(activity_json)
			}
			rows_size += activity_size + (count != 0 ? 1 : 0)
			rows_size += q.mode == "entries" ? pr.getSizeAsset(assets[count]) : pr.getSizeAssetHeader(assets[count])
			if base_size + cursor_size + rows_size > budget {
				page.has_more = true
				if count == 0 do return sqlite_command_error(output, .C_QueryTickets, req.correlation_id, "Ticket exceeds page byte limit")
				break
			}
			if !decimal_cursor do page.cursor = candidate_cursor
			append(&page.activity, activity)
			count += 1
		}
		if decimal_cursor && count > 0 {
			id := assets[count - 1].asset_id
			cursor_number := priority_keys[count - 1] if indexed_priority else i64(id)
			page.cursor = {fmt.aprint(id, allocator = a), fmt.aprint(cursor_number, allocator = a), ""}
		}
	}
	if count == 0 do page.activity = nil
	metadata, encode_err := json.marshal(page, allocator = a); if encode_err != nil do return sql.CONSTRAINT
	msg := pr.TicketPage {
		correlation_id = req.correlation_id,
		metadata       = metadata,
		assets         = assets[:count],
		full_content   = q.mode == "entries",
	}
	context.allocator = backing
	buf, rc := db.command_frame(output, pr.getSizeTicketPage(msg)); if rc != sql.OK do return rc
	return pr.serializeTicketPage(msg, buf) == len(buf) ? sql.OK : sql.CONSTRAINT
}
