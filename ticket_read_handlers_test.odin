package main

import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import pr "protocol"
import sql "sqlite"
import ws "websocket"
import db "workspace_db"

ticket_test_call :: proc(store: ^db.Store, req: ^db.Request) -> db.Command_Output {
	out := db.Command_Output{limit = 1024 * 1024, reading = store.read_only}
	assert(db.begin(store) == sql.OK)
	assert(sqlite_execute_command(store, req, &out) == sql.OK)
	assert(db.commit(store) == sql.OK)
	return out
}

@(test)
test_sqlite_ticket_rank_search_cursor_after_delete :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "nrc-ticket-rank-*", context.allocator)
	if !testing.expect(t, err == nil) do return
	defer {os.remove_all(dir); delete(dir)}
	name := fmt.aprintf("%s/shard.sqlite3", dir); defer delete(name)
	path := strings.clone_to_cstring(name); defer delete(path)
	store, rc := db.open(path, create = true)
	if !testing.expect_value(t, rc, sql.OK) do return
	defer db.close(&store)
	check :: proc(t: ^testing.T, store: ^db.Store, cursor: Ticket_Cursor, want: string, more: bool) {
		tracker: mem.Tracking_Allocator
		mem.tracking_allocator_init(&tracker, context.allocator)
		defer mem.tracking_allocator_destroy(&tracker)
		defer testing.expect_value(t, len(tracker.allocation_map), 0)
		context.allocator = mem.tracking_allocator(&tracker)
		wire: [1024]byte
		q := Ticket_Query{search="needle", sort="activity", descending=true, omit_total_count=true, limit=1, cursor=cursor}
		data, err := json.marshal(q); defer delete(data)
		assert(err == nil)
		length := pr.serializeTicketQueryRequest(1, data, wire[:]); assert(length > 2)
		req := db.Request{opcode = .C_QueryTickets, workspace = "a", actor = "alice", body = wire[2:length]}
		out := ticket_test_call(store, &req); defer db.destroy_command_output(&out)
		assert(out.count == 1)
		p := out.frames[0].payload
		n, _ := endian.get_u32(p[6:], .Big)
		arena: virtual.Arena
		assert(virtual.arena_init_growing(&arena) == nil)
		defer virtual.arena_destroy(&arena)
		page: Ticket_Page_Metadata
		assert(json.unmarshal(p[10:10+n], &page, allocator=virtual.arena_allocator(&arena)) == nil)
		testing.expect_value(t, page.cursor.id, want)
		testing.expect_value(t, page.has_more, more)
	}
	assert(db.begin(&store) == sql.OK)
	for workspace in ([2]string{"a", "b"}) {
		for id in 1 ..= 3 {
			title := `{"version":1,"title":"Ordinary","status":"open"}` if id == 2 else `{"version":1,"title":"Needle","status":"open"}`
			ticket := pr.Asset{asset_id=u64(id), asset_type=.Ticket, created_at=10,
				preview=task_query_test_bytes(title)}
			assert(sqlite_put_asset(&store, workspace, &ticket, insert_only=true) == sql.OK)
		}
	}
	// This ticket must match through overflow, not through ranked FTS.
	body := strings.repeat("needle ", 3000); defer delete(body)
	for id in 10 ..= 11 {
		entry := pr.Asset{asset_id=u64(id), asset_type=.TicketEntry, parent_type=.Asset, parent_id=2, created_at=10,
			preview=task_query_test_bytes(`{"version":1,"kind":"internal_note"}`),
			payload=task_query_test_bytes(body), payload_raw_len=u32(len(body))}
		assert(sqlite_put_asset(&store, "a", &entry, insert_only=true) == sql.OK)
	}
	assert(db.commit(&store) == sql.OK)
	// Appends to the earlier workspace must not squeeze into a gap before b.
	for id in 100 ..< 180 {
		assert(db.begin(&store) == sql.OK)
		ticket := pr.Asset{asset_id=u64(id), asset_type=.Ticket, created_at=i64(id),
			preview=task_query_test_bytes(`{"version":1,"title":"Ordinary","status":"open"}`)}
		assert(sqlite_put_asset(&store, "a", &ticket, insert_only=true) == sql.OK)
		assert(db.commit(&store) == sql.OK)
	}
	ready, status := sqlite_ticket_rank_search_ready(&store, "a")
	testing.expect(t, ready && status == sql.OK)
	check(t, &store, {}, "3", true)
	assert(db.begin(&store) == sql.OK)
	assert(sql.exec(store.db, "DELETE FROM assets WHERE workspace=x'61' AND id=x'0000000000000003'", nil, nil, nil) == sql.OK)
	assert(db.commit(&store) == sql.OK)
	check(t, &store, {"3", "10", ""}, "2", true)
	check(t, &store, {"2", "10", ""}, "1", false)
}

@(test)
test_sqlite_ticket_reply_reopens :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "nrc-ticket-reopen-*", context.allocator)
	if !testing.expect(t, err == nil) do return
	defer {os.remove_all(dir); delete(dir)}
	name := fmt.aprintf("%s/shard.sqlite3", dir); defer delete(name)
	path := strings.clone_to_cstring(name); defer delete(path)
	store, rc := db.open(path, create = true)
	if !testing.expect_value(t, rc, sql.OK) do return
	defer db.close(&store)

	for status, i in ([?]string{"closed", "resolved"}) {
		workspace := status
		preview := fmt.aprintf(`%s"version":1,"title":"Network","status":"%s","assignee":"bob","company_id":"","contact_id":"","requester":"","requester_name":"","channel":"email"}`, "{", status); defer delete(preview)
		ticket := pr.Asset{asset_id = u64(100 + i), asset_type = .Ticket, preview = task_query_test_bytes(preview), updated_at = 9}
		old_reply := pr.Asset{asset_id = u64(777 + i), asset_type = .TicketEntry, parent_type = .Asset, parent_id = ticket.asset_id, preview = task_query_test_bytes(`{"kind":"customer_reply"}`)}
		assert(db.begin(&store) == sql.OK)
		assert(sqlite_put_asset(&store, workspace, &ticket, insert_only = true) == sql.OK)
		assert(sqlite_put_asset(&store, workspace, &old_reply, insert_only = true) == sql.OK)
		assert(db.commit(&store) == sql.OK)

		for kind in ([?]string{"internal_note", "customer_reply"}) {
			wire: [512]byte
			entry := fmt.aprintf(`%s"version":1,"kind":"%s","author":"Customer"}`, "{", kind); defer delete(entry)
			length := pr.serializeCreateAssetRequest({asset_type = .TicketEntry, parent_type = .Asset, parent_id = ticket.asset_id, preview = task_query_test_bytes(entry), payload = task_query_test_bytes("Reply"), payload_raw_len = 5}, wire[:])
			assert(length > 2)
			req := db.Request{opcode = .C_CreateAsset, workspace = workspace, actor = "customer", timestamp = 10, body = wire[2:length]}
			out := ticket_test_call(&store, &req); defer db.destroy_command_output(&out)
			reopened := kind == "customer_reply"
			if !testing.expect_value(t, out.count, 3 if reopened else 2) do return
			if reopened {
				msg, parse_err := pr.parseAssetUpdatedMessage(out.frames[2].payload)
				testing.expect(t, parse_err == nil && msg.asset.asset_id == ticket.asset_id)
				testing.expect_value(t, string(msg.asset.preview), `{"version":1,"title":"Network","status":"open","assignee":"bob","company_id":"","contact_id":"","requester":"","requester_name":"","channel":"email"}`)
			}
			for sort in ([?]string{"title", "status", "activity"}) {
				filtered := fmt.aprintf(`%s"sort":"%s","status":"%s"}`, "{", sort, "open" if reopened else status); defer delete(filtered)
				// The unfiltered status path has a different response assembly path.
				query := `{"sort":"status"}` if sort == "status" else filtered
				length = pr.serializeTicketQueryRequest(1, task_query_test_bytes(query), wire[:])
				req.opcode, req.actor, req.body = .C_QueryTickets, "bob", wire[2:length]
				page_out := ticket_test_call(&store, &req); defer db.destroy_command_output(&page_out)
				frame := page_out.frames[0].payload
				metadata_size, _ := endian.get_u32(frame[6:], .Big)
				arena: virtual.Arena
				assert(virtual.arena_init_growing(&arena) == nil)
				defer virtual.arena_destroy(&arena)
				page: Ticket_Page_Metadata
				assert(json.unmarshal(frame[10:][:metadata_size], &page, allocator = virtual.arena_allocator(&arena)) == nil)
				if !testing.expectf(t, len(page.activity) == 1, "%s / %s / %s: %s", workspace, kind, sort, frame[10:][:metadata_size]) do return
				testing.expect_value(t, page.activity[0].unread, 1 if reopened else 0)
			}
		}
	}
}

@(test)
test_sqlite_ticket_batch_reply_reopens :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "nrc-ticket-batch-*", context.allocator)
	if !testing.expect(t, err == nil) do return
	defer {os.remove_all(dir); delete(dir)}
	name := fmt.aprintf("%s/shard.sqlite3", dir); defer delete(name)
	path := strings.clone_to_cstring(name); defer delete(path)
	store, rc := db.open(path, create = true)
	if !testing.expect_value(t, rc, sql.OK) do return
	defer db.close(&store)
	closed :: `{"version":1,"title":"Network","status":"closed","assignee":"bob","company_id":"","contact_id":"","requester":"","requester_name":"","channel":"email"}`
	opened :: `{"version":1,"title":"Network","status":"open","assignee":"bob","company_id":"","contact_id":"","requester":"","requester_name":"","channel":"email"}`
	entry :: `{"version":1,"kind":"customer_reply","author":"Customer"}`
	for workspace, i in ([?]string{"reply-first", "patch-first", "forward-parent"}) {
		forward := i == 2
		base := u64(100 * (i + 1))
		seed := pr.Asset{asset_id = base, asset_type = .Ticket, preview = task_query_test_bytes(closed)}
		assert(db.begin(&store) == sql.OK)
		assert(sqlite_put_asset(&store, workspace, &seed, insert_only = true) == sql.OK)
		assert(db.commit(&store) == sql.OK)
		root := base + 2 if forward else base
		parent := pr.TransactionReference{.Existing, .Asset, root}
		if forward do parent = {.CreatedBy, .Asset, 1}
		reply, other, wire: [512]byte
		n := pr.serializeTransactionAssetCreate({asset_type = .TicketEntry, parent_type = .Asset, parent = parent, preview = task_query_test_bytes(entry), payload = task_query_test_bytes("Reply"), payload_raw_len = 5}, reply[:])
		m := pr.serializeTransactionAssetCreate({asset_type = .Ticket, preview = task_query_test_bytes(closed)}, other[:]) if forward else pr.serializeTransactionAssetPatch({asset = parent, present = pr.TRANSACTION_ASSET_PATCH_PREVIEW, preview = task_query_test_bytes(opened)}, other[:])
		ops := [2]pr.TransactionOperation{{.AssetCreate, reply[:n]}, {.AssetCreate if forward else .AssetPatch, other[:m]}}
		if i == 1 do ops[0], ops[1] = ops[1], ops[0]
		length := pr.serializeApplyTransactionRequest(1, ops[:], wire[:])
		req := db.Request{opcode = .C_ApplyTransaction, workspace = workspace, actor = "bob", timestamp = 10, body = wire[2:length]}
		out := ticket_test_call(&store, &req); defer db.destroy_command_output(&out)
		result: []byte
		for frame in out.frames[:out.count] {
			if pr.get_opcode(frame.payload) == .S_TransactionResult {result = frame.payload; break}
		}
		if !testing.expectf(t, len(result) >= 12, "%s missing transaction result", workspace) do return
		failed, _ := endian.get_u16(result[8:], .Big)
		if !testing.expectf(t, result[3] == u8(pr.TransactionResultStatus.Committed), "%s rejected at operation %d", workspace, failed) do return
		latest := fmt.aprint(base + 1); defer delete(latest)
		for through, unread in ([?]u64{base + 99, base + 1}) {
			marker := [1]db.Ticket_Read_Cursor{{id = root, through = through}}
			length = pr.serializeTicketQueryRequest(2, task_query_test_bytes(`{"mode":"read","read_snapshot":1,"read_start":true,"read_end":true}`), wire[:])
			req.opcode, req.body, req.ticket_reads = .C_QueryTickets, wire[2:length], marker[:]
			upload := ticket_test_call(&store, &req); defer db.destroy_command_output(&upload)
			testing.expect_value(t, len(upload.ticket_reads), unread)
			for sort in ([?]string{"title", "status", "activity", "priority"}) {
				query := fmt.aprintf(`%s"sort":"%s","search_results":true,"ids":["%d"]}`, "{", sort, root); defer delete(query)
				length = pr.serializeTicketQueryRequest(3, task_query_test_bytes(query), wire[:])
				req.body, req.ticket_reads = wire[2:length], upload.ticket_reads
				page_out := ticket_test_call(&store, &req); defer db.destroy_command_output(&page_out)
				frame := page_out.frames[0].payload
				if !testing.expect_value(t, pr.get_opcode(frame), .S_TicketPage) do return
				metadata_size, _ := endian.get_u32(frame[6:], .Big)
				arena: virtual.Arena
				assert(virtual.arena_init_growing(&arena) == nil)
				defer virtual.arena_destroy(&arena)
				page: Ticket_Page_Metadata
				assert(json.unmarshal(frame[10:][:metadata_size], &page, allocator = virtual.arena_allocator(&arena)) == nil)
				if !testing.expectf(t, len(page.activity) == 1, "%s / %s: %s", workspace, sort, frame[10:][:metadata_size]) do return
				testing.expect_value(t, page.activity[0].latest, latest)
				testing.expect_value(t, page.activity[0].unread, 1 - unread)
			}
		}
	}
}

@(test)
test_sqlite_ticket_company_page_tracks_link_changes :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "nrc-ticket-company-*", context.allocator)
	if !testing.expect(t, err == nil) do return
	defer {os.remove_all(dir); delete(dir)}
	name := fmt.aprintf("%s/shard.sqlite3", dir); defer delete(name)
	path := strings.clone_to_cstring(name); defer delete(path)
	store, rc := db.open(path, create = true)
	if !testing.expect_value(t, rc, sql.OK) do return
	defer db.close(&store)
	workspace :: "tickets"
	preview :: `{"version":1,"title":"Ticket","status":"open","assignee":"Änne","company_id":"20","contact_id":"20","requester":"","requester_name":""}`
	attachment := [1]pr.Attachment{{file_id = task_query_test_bytes("f1"), filename = task_query_test_bytes("details.txt"), size = 123}}
	ticket := pr.Asset {
		asset_id    = 10,
		asset_type  = .Ticket,
		created_at  = -5,
		preview     = task_query_test_bytes(preview),
		attachments = attachment[:],
	}
	company := pr.Asset {
		asset_id   = 20,
		asset_type = .CustomerCompany,
		preview    = task_query_test_bytes(`{"version":1,"title":"Äpfel"}`),
	}
	check :: proc(
		t: ^testing.T,
		store: ^db.Store,
		key: string,
		total: int,
		activity := Ticket_Activity{waiting = true, latest = "10", timestamp = "-5"},
		sort := "company_id",
		through := u64(10),
	) {
		wire: [128]byte
		query := fmt.aprintf(`%s"sort":"%s","limit":1}`, "{", sort); defer delete(query)
		n := pr.serializeTicketQueryRequest(1, task_query_test_bytes(query), wire[:])
		reads := [1]db.Ticket_Read_Cursor{{id = 10, through = through}}
		request := db.Request {
			opcode       = .C_QueryTickets,
			workspace    = "tickets",
			body         = wire[2:n],
			ticket_reads = reads[:],
		}
		output := db.Command_Output {
			limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE + size_of(db.Command_Frame),
		}
		defer db.destroy_command_output(&output)
		if !testing.expect_value(t, sqlite_query_tickets(store, &request, &output), sql.OK) do return
		if !testing.expect_value(t, output.count, 1) do return
		frame := output.frames[0].payload
		if !testing.expect_value(t, pr.get_opcode(frame), .S_TicketPage) do return
		length, _ := endian.get_u32(frame[6:], .Big)
		arena: virtual.Arena
		assert(virtual.arena_init_growing(&arena) == nil)
		defer virtual.arena_destroy(&arena)
		page: Ticket_Page_Metadata
		assert(json.unmarshal(frame[10:][:length], &page, allocator = virtual.arena_allocator(&arena)) == nil)
		testing.expect_value(t, page.total_count, total)
		testing.expect_value(t, page.cursor.text, key)
		testing.expect_value(t, page.cursor.id, "10" if total > 0 else "")
		if total > 0 {
			if !testing.expect_value(t, len(page.activity), 1) do return
			testing.expect_value(t, page.activity[0], activity)
			attachments: [1]pr.Attachment
			asset, end, parse_err := pr.parseAssetFromPayload(frame, 13 + int(length), attachments[:])
			if !testing.expect_value(t, parse_err, nil) do return
			testing.expect_value(t, end, len(frame))
			testing.expect_value(t, asset.asset_id, u64(10))
			testing.expect_value(t, string(asset.preview), preview)
			if !testing.expect_value(t, len(asset.attachments), 1) do return
			testing.expect_value(t, string(asset.attachments[0].filename), "details.txt")
			testing.expect_value(t, asset.attachments[0].size, u64(123))
		}
	}
	assert(db.begin(&store) == sql.OK)
	assert(sqlite_put_asset(&store, workspace, &ticket, insert_only = true) == sql.OK)
	check(t, &store, "# 20", 1)
	check(t, &store, "# 20", 1, sort = "contact_id")
	check(t, &store, "änne", 1, sort = "assignee")
	assert(sqlite_put_asset(&store, workspace, &company, insert_only = true) == sql.OK)
	check(t, &store, "äpfel", 1)
	check(t, &store, "äpfel", 1, sort = "contact_id")
	assert(db.commit(&store) == sql.OK)
	// The migrated shard must read correctly before the builder fills its index.
	assert(db.begin(&store) == sql.OK)
	assert(
		sql.exec(
			store.db,
			"DELETE FROM ticket_company_sort; DELETE FROM ticket_register_sort; INSERT INTO ticket_company_backfill VALUES(1)",
			nil,
			nil,
			nil,
		) ==
		sql.OK,
	)
	check(t, &store, "äpfel", 1)
	check(t, &store, "äpfel", 1, sort = "contact_id")
	check(t, &store, "open", 1, sort = "status")
	assert(db.commit(&store) == sql.OK)
	assert(sqlite_rebuild_projections(&store) == sql.OK)
	assert(db.begin(&store) == sql.OK)
	check(t, &store, "äpfel", 1)
	check(t, &store, "äpfel", 1, sort = "contact_id")
	assert(db.commit(&store) == sql.OK)
	assert(db.begin(&store) == sql.OK)
	company.preview = task_query_test_bytes(`{"version":1,"title":"Zebra"}`)
	assert(sqlite_put_asset(&store, workspace, &company) == sql.OK)
	entry := pr.Asset {
		asset_type  = .TicketEntry,
		parent_type = .Asset,
		parent_id   = ticket.asset_id,
	}
	for kind, i in ([?]string{`{"kind":"customer_reply"}`, `{"kind":"customer_reply"}`, `{"kind":"public_reply"}`, `{"kind":"customer_reply"}`}) {
		entry.asset_id, entry.created_at = u64(11 + i), i64(-2 - i)
		entry.preview = task_query_test_bytes(kind)
		assert(sqlite_put_asset(&store, "foreign" if i == 3 else workspace, &entry, insert_only = true) == sql.OK)
	}
	check(t, &store, "zebra", 1, {unread = 1, latest = "12", timestamp = "-2"}, through = 11)
	check(t, &store, "zebra", 1, {unread = 1, latest = "12", timestamp = "-2"}, sort = "contact_id", through = 11)
	db.rollback(&store)
	assert(db.begin(&store) == sql.OK)
	check(t, &store, "äpfel", 1)
	assert(sqlite_projection_write(&store, "DELETE FROM assets WHERE workspace=?1 AND id=?2", workspace, &company, nil) == sql.OK)
	check(t, &store, "# 20", 1)
	check(t, &store, "# 20", 1, sort = "contact_id")
	assert(sqlite_projection_write(&store, "DELETE FROM assets WHERE workspace=?1 AND id=?2", workspace, &ticket, nil) == sql.OK)
	check(t, &store, "", 0)
	assert(db.commit(&store) == sql.OK)
}

@(test)
test_sqlite_ticket_marker_reconnect :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "nrc-ticket-marker-reconnect-*", context.allocator)
	assert(err == nil)
	defer {os.remove_all(dir); delete(dir)}
	path := fmt.caprintf("%s/shard.sqlite3", dir); defer delete(path)
	store, rc := db.open(path, create = true)
	assert(rc == sql.OK)
	defer db.close(&store)
	assert(db.begin(&store) == sql.OK)
	ticket := pr.Asset{asset_id = 1, asset_type = .Ticket, preview = task_query_test_bytes(`{"title":"Ticket","status":"open"}`)}
	assert(sqlite_put_asset(&store, "tickets", &ticket, insert_only = true) == sql.OK)
	for id in 2 ..= 3 {
		entry := pr.Asset{asset_id = u64(id), asset_type = .TicketEntry, parent_type = .Asset, parent_id = 1,
		                 preview = task_query_test_bytes(`{"version":1,"kind":"customer_reply","author":"Customer"}`),
		                 payload = task_query_test_bytes("Reply"), payload_raw_len = 5}
		assert(sqlite_put_asset(&store, "tickets", &entry, insert_only = true) == sql.OK)
	}
	assert(db.commit(&store) == sql.OK)
	call :: proc(store: ^db.Store, body: string, reads: []db.Ticket_Read_Cursor) -> db.Command_Output {
		wire: [256]byte
		n := pr.serializeTicketQueryRequest(1, task_query_test_bytes(body), wire[:]); assert(n > 2)
		req := db.Request{opcode = .C_QueryTickets, workspace = "tickets", actor = "reader", body = wire[2:n], ticket_reads = reads}
		return ticket_test_call(store, &req)
	}
	marker := [1]db.Ticket_Read_Cursor{{id = 1, through = 3}}
	upload :: `{"mode":"read","read_snapshot":1,"read_start":true,"read_end":true}`
	old := call(&store, upload, marker[:]); defer db.destroy_command_output(&old)
	if !testing.expect_value(t, len(old.ticket_reads), 1) do return
	indexed :: `{"sort":"activity","descending":true}`
	queries := [?]string{
		`{"sort":"title"}`,
		indexed,
		`{"search_results":true,"ids":["1"],"sort":"activity","descending":true}`,
		`{"sort":"status"}`,
	}
	check :: proc(t: ^testing.T, out: ^db.Command_Output, unread: int) {
		if !testing.expect_value(t, out.count, 1) do return
		frame := out.frames[0].payload
		if !testing.expect_value(t, pr.get_opcode(frame), .S_TicketPage) do return
		length, _ := endian.get_u32(frame[6:], .Big)
		arena: virtual.Arena; assert(virtual.arena_init_growing(&arena) == nil)
		defer virtual.arena_destroy(&arena)
		page: Ticket_Page_Metadata
		assert(json.unmarshal(frame[10:][:length], &page, allocator = virtual.arena_allocator(&arena)) == nil)
		if testing.expect_value(t, len(page.activity), 1) do testing.expect_value(t, page.activity[0].unread, unread)
	}
	for query in queries {
		before := call(&store, query, old.ticket_reads); defer db.destroy_command_output(&before)
		check(t, &before, 0)
	}
	ref := pr.TransactionReference{.Existing, .Asset, 3}
	patch, deletion, wire: [256]byte
	patch_len := pr.serializeTransactionAssetPatch({asset = ref, present = pr.TRANSACTION_ASSET_PATCH_PREVIEW, preview = task_query_test_bytes(`{"version":1,"kind":"internal_note","author":"Reader"}`)}, patch[:])
	delete_len := pr.serializeTransactionDelete({entity = ref}, deletion[:], .Asset)
	ops := [?]pr.TransactionOperation{{.AssetPatch, patch[:patch_len]}, {.AssetDelete, deletion[:delete_len]}}
	for op, i in ops {
		n := pr.serializeApplyTransactionRequest(1, {op}, wire[:])
		req := db.Request{opcode = .C_ApplyTransaction, workspace = "tickets", actor = "reader", timestamp = i64(i + 1), body = wire[2:n]}
		out := ticket_test_call(&store, &req); defer db.destroy_command_output(&out)
		want := pr.Opcode.S_AssetUpdated if i == 0 else pr.Opcode.S_AssetDeleted
		notified := false
		for frame in out.frames[:out.count] {
			if pr.get_opcode(frame.payload) == want do notified = frame.audience == .Subscribers
		}
		if !testing.expectf(t, notified, "transaction %v did not notify all subscribers", op.op_type) do return
	}
	fresh := call(&store, upload, marker[:]); defer db.destroy_command_output(&fresh)
	testing.expect_value(t, len(fresh.ticket_reads), 0)
	for query in queries {
		live := call(&store, query, old.ticket_reads); defer db.destroy_command_output(&live)
		reconnected := call(&store, query, fresh.ticket_reads); defer db.destroy_command_output(&reconnected)
		check(t, &live, 2) // The original and the remaining reply have no valid marker.
		check(t, &reconnected, 2)
		if live.count == 1 && reconnected.count == 1 do testing.expect_value(t, string(live.frames[0].payload), string(reconnected.frames[0].payload))
	}
	// The persisted reopening boundary acknowledges reply 2, but not reply 4.
	// Neither a root marker nor the deleted marker may override that boundary.
	assert(db.begin(&store) == sql.OK)
	new_reply := pr.Asset{asset_id = 4, asset_type = .TicketEntry, parent_type = .Asset, parent_id = 1,
	                      preview = task_query_test_bytes(`{"kind":"customer_reply"}`)}
	assert(sqlite_put_asset(&store, "tickets", &new_reply, insert_only = true) == sql.OK)
	assert(sqlite_projection_write(&store, "INSERT INTO ticket_read_floor VALUES(?1,?2,?3)", "tickets", &ticket, {u64(2)}) == sql.OK)
	assert(db.commit(&store) == sql.OK)
	for through in ([?]u64{0, 1, 3, 4}) {
		reads := [1]db.Ticket_Read_Cursor{{id = 1, through = through}}
		page := call(&store, indexed, reads[:] if through != 0 else nil); defer db.destroy_command_output(&page)
		check(t, &page, 0 if through == 4 else 1)
	}
}

@(test)
test_sqlite_ticket_page_byte_boundary :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "nrc-ticket-budget-*", context.allocator)
	assert(err == nil)
	defer {os.remove_all(dir); delete(dir)}
	name := fmt.aprintf("%s/shard.sqlite3", dir); defer delete(name)
	path := strings.clone_to_cstring(name); defer delete(path)
	store, rc := db.open(path, create = true)
	assert(rc == sql.OK)
	defer db.close(&store)
	assert(db.begin(&store) == sql.OK)
	for preview, i in ([?]string{`{"title":"A"}`, `{"title":"Z\"\\☃"}`}) {
		company := pr.Asset {
			asset_id   = u64(i + 10),
			asset_type = .CustomerCompany,
			preview    = task_query_test_bytes(preview),
		}
		assert(sqlite_put_asset(&store, "tickets", &company, insert_only = true) == sql.OK)
		linked := fmt.aprintf(`%s"company_id":"%d",%s`, "{", company.asset_id, preview[1:]); defer delete(linked)
		ticket := pr.Asset {
			asset_id   = u64(i + 1),
			asset_type = .Ticket,
			preview    = task_query_test_bytes(linked),
		}
		assert(sqlite_put_asset(&store, "tickets", &ticket, insert_only = true) == sql.OK)
	}
	reply := pr.Asset {
		asset_id    = 3,
		asset_type  = .TicketEntry,
		parent_type = .Asset,
		parent_id   = 2,
		preview     = task_query_test_bytes(`{"version":1,"kind":"customer_reply","author":"Customer"}`),
	}
	assert(sqlite_put_asset(&store, "tickets", &reply, insert_only = true) == sql.OK)
	query :: proc(t: ^testing.T, store: ^db.Store, body: string, budget, count: int, cursor: string, more: bool, projected := false) -> int {
		wire: [256]byte
		n := pr.serializeTicketQueryRequest(1, task_query_test_bytes(body), wire[:])
		reads := [1]db.Ticket_Read_Cursor{{id = 2, through = 3}}
		request := db.Request {
			opcode       = .C_QueryTickets,
			workspace    = "tickets",
			body         = wire[2:n],
			actor        = "reader",
			ticket_reads = reads[:],
		}
		output := db.Command_Output {
			limit = budget + size_of(db.Command_Frame),
		}
		defer db.destroy_command_output(&output)
		if !testing.expect_value(t, sqlite_query_tickets(store, &request, &output), sql.OK) do return 0
		if !testing.expect_value(t, output.count, 1) do return 0
		frame := output.frames[0].payload
		if count == 0 {
			if !testing.expect_value(t, pr.get_opcode(frame), .S_ErrorResponse) do return 0
			response, parse_err := pr.parseErrorResponseMessage(frame)
			testing.expect_value(t, parse_err, nil)
			testing.expect_value(t, string(response.error_msg), "Ticket exceeds page byte limit")
			return len(frame)
		}
		if pr.get_opcode(frame) == .S_ErrorResponse {
			response, _ := pr.parseErrorResponseMessage(frame)
			testing.expectf(t, false, "query %s (budget %d): %s", body, budget, string(response.error_msg))
			return 0
		}
		if !testing.expect_value(t, pr.get_opcode(frame), .S_TicketPage) do return 0
		length, _ := endian.get_u32(frame[6:], .Big)
		arena: virtual.Arena
		assert(virtual.arena_init_growing(&arena) == nil)
		defer virtual.arena_destroy(&arena)
		page: Ticket_Page_Metadata
		assert(json.unmarshal(frame[10:][:length], &page, allocator = virtual.arena_allocator(&arena)) == nil)
		rows, _ := endian.get_u16(frame[10 + length:], .Big)
		testing.expect_value(t, int(rows), count)
		testing.expect_value(t, len(page.activity), count)
		for activity, i in page.activity {
			unread := i == 0 && (count == 2 || cursor == "1")
			if projected do unread = i == 1 || (count == 1 && cursor == "1")
			testing.expect_value(t, activity.unread, 1 if unread else 0)
		}
		testing.expect_value(t, page.cursor.id, cursor)
		testing.expect_value(t, page.cursor.text, "" if projected else "a" if cursor == "1" else "z\"\\☃")
		testing.expect_value(t, page.has_more, more)
		testing.expect_value(t, page.total_count, 0 if projected else 2)
		testing.expect_value(t, page.total_count_omitted, projected)
		if projected do testing.expect_value(t, page.cursor.number, "0")
		return len(frame)
	}
	for sort in ([?]string{"title", "company_id"}) {
		body := `{"sort":"title","limit":2}` if sort == "title" else `{"sort":"company_id","limit":2}`
		full_size := query(t, &store, body, pr.MAX_PROTOCOL_PAYLOAD_SIZE, 2, "2", false)
		if full_size == 0 do return
		query(t, &store, body, full_size, 2, "2", false)
		query(t, &store, body, full_size - 1, 1, "1", true)
		next :=
			`{"sort":"title","limit":2,"cursor":{"id":"1","number":"0","text":"a"}}` if sort == "title" else `{"sort":"company_id","limit":2,"cursor":{"id":"1","number":"0","text":"a"}}`
		query(t, &store, next, full_size - 1, 1, "2", false)
	}
	// Both hits have activity time zero; descending ID breaks the tie.
	hits :: `{"search_results":true,"ids":["1","2"],"sort":"activity","descending":true,"limit":2,"omit_total_count":true}`
	full := query(t, &store, hits, pr.MAX_PROTOCOL_PAYLOAD_SIZE, 2, "1", false, projected = true)
	if full == 0 do return
	query(t, &store, hits, full, 2, "1", false, projected = true)
	query(t, &store, hits, full - 1, 1, "2", true, projected = true)
	next :: `{"search_results":true,"ids":["1","2"],"sort":"activity","descending":true,"limit":2,"omit_total_count":true,"cursor":{"id":"2","number":"0","text":""}}`
	query(t, &store, next, full - 1, 1, "1", false, projected = true)
	first :: `{"search_results":true,"ids":["2"],"sort":"activity","descending":true,"limit":2,"omit_total_count":true}`
	first_size := query(t, &store, first, pr.MAX_PROTOCOL_PAYLOAD_SIZE, 1, "2", false, projected = true)
	if first_size == 0 do return
	query(t, &store, hits, first_size - 1, 0, "", false, projected = true)
	assert(db.commit(&store) == sql.OK)
}

@(test)
test_sqlite_ticket_title_page_seeks_across_unicode_ties :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "nrc-ticket-title-*", context.allocator)
	assert(err == nil)
	defer {os.remove_all(dir); delete(dir)}
	path := fmt.caprintf("%s/shard.sqlite3", dir); defer delete(path)
	store, rc := db.open(path, create = true)
	assert(rc == sql.OK)
	defer db.close(&store)
	assert(db.begin(&store) == sql.OK)
	for preview, i in ([?]string{`{"title":"ÄPFEL","status":"open"}`, `{"title":"äpfel","status":"open"}`, `{"title":"Öl","status":"open"}`, `{"title":"ÖL","status":"closed"}`, `{"title":"A","status":"open"}`}) {
		ticket := pr.Asset{asset_type = .Ticket, asset_id = u64(i + 1), preview = task_query_test_bytes(preview)}
		assert(sqlite_put_asset(&store, "elsewhere" if i == 4 else "tickets", &ticket, insert_only = true) == sql.OK)
	}
	check :: proc(t: ^testing.T, store: ^db.Store, body: string, ids: []u64, last: Ticket_Cursor, more: bool, total := 4) {
		wire: [256]byte
		n := pr.serializeTicketQueryRequest(1, task_query_test_bytes(body), wire[:])
		assert(n > 2)
		request := db.Request{opcode = .C_QueryTickets, workspace = "tickets", body = wire[2:n]}
		output := db.Command_Output{limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE + size_of(db.Command_Frame)}
		defer db.destroy_command_output(&output)
		if !testing.expect_value(t, sqlite_query_tickets(store, &request, &output), sql.OK) do return
		if !testing.expect_value(t, output.count, 1) do return
		frame := output.frames[0].payload
		if !testing.expect_value(t, pr.get_opcode(frame), .S_TicketPage) do return
		length, _ := endian.get_u32(frame[6:], .Big)
		arena: virtual.Arena
		assert(virtual.arena_init_growing(&arena) == nil)
		defer virtual.arena_destroy(&arena)
		page: Ticket_Page_Metadata
		assert(json.unmarshal(frame[10:][:length], &page, allocator = virtual.arena_allocator(&arena)) == nil)
		testing.expect_value(t, page.total_count, total)
		testing.expect_value(t, page.has_more, more)
		testing.expect_value(t, page.cursor, last)
		pos := 10 + int(length)
		rows, _ := endian.get_u16(frame[pos:], .Big)
		if !testing.expect_value(t, int(rows), len(ids)) do return
		testing.expect_value(t, frame[pos + 2], 0)
		pos += 3
		for id in ids {
			asset, next, err := pr.parseAssetFromPayload(frame, pos)
			assert(err == nil)
			testing.expect_value(t, asset.asset_id, id)
			pos = next
		}
	}
	check(t, &store, `{"sort":"title","limit":1}`, {2}, {"2", "0", "äpfel"}, true)
	check(t, &store, `{"sort":"title","limit":2,"cursor":{"id":"2","number":"0","text":"äpfel"}}`, {1, 4}, {"4", "0", "öl"}, true)
	check(t, &store, `{"sort":"title","limit":2,"cursor":{"id":"4","number":"0","text":"öl"}}`, {3}, {"3", "0", "öl"}, false)
	check(t, &store, `{"sort":"title","descending":true,"limit":4}`, {4, 3, 2, 1}, {"1", "0", "äpfel"}, false)
	check(t, &store, `{"sort":"title","status":"open","limit":2,"cursor":{"id":"2","number":"0","text":"äpfel"}}`, {1, 3}, {"3", "0", "öl"}, false, 3)
	renamed := pr.Asset{asset_type = .Ticket, asset_id = 3, preview = task_query_test_bytes(`{"title":"A"}`)}
	assert(sqlite_put_asset(&store, "tickets", &renamed) == sql.OK)
	check(t, &store, `{"sort":"title","limit":4}`, {3, 2, 1, 4}, {"4", "0", "öl"}, false)
	assert(db.commit(&store) == sql.OK)
}

@(test)
test_sqlite_ticket_priority_cursor_seeks_ties_and_rank_boundaries :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "nrc-ticket-priority-*", context.allocator)
	assert(err == nil)
	defer {os.remove_all(dir); delete(dir)}
	path := fmt.caprintf("%s/shard.sqlite3", dir); defer delete(path)
	store, rc := db.open(path, create = true)
	assert(rc == sql.OK)
	defer db.close(&store)
	assert(db.begin(&store) == sql.OK)
	for priority, i in ([?]string{"low", "", "high", "normal", "urgent", "high", "urgent", "urgent"}) {
		preview := fmt.aprintf(
			`%s"title":"Ticket","status":"open","assignee":"%s","priority":"%s","follow_up_at":"1"}`,
			"{",
			"bob" if i == 6 else "alice",
			priority,
		)
		defer delete(preview)
		id := u64(i + 1) if i != 3 else max(u64)
		ticket := pr.Asset {
			asset_type = .Ticket,
			asset_id   = id,
			preview    = task_query_test_bytes(preview),
			owner      = task_query_test_bytes("bob"),
			created_at = -5,
		}
		assert(sqlite_put_asset(&store, "elsewhere" if i == 7 else "tickets", &ticket, insert_only = true) == sql.OK)
	}
	entry := pr.Asset {
		asset_type  = .TicketEntry,
		asset_id    = 20,
		parent_type = .Asset,
		parent_id   = 5,
		created_at  = 7,
		preview     = task_query_test_bytes(`{"version":1,"kind":"customer_reply","author":"Bob"}`),
	}
	assert(sqlite_put_asset(&store, "tickets", &entry, insert_only = true) == sql.OK)
	check :: proc(
		t: ^testing.T,
		store: ^db.Store,
		q: Ticket_Query,
		ids: []u64,
		rank: string,
		more: bool,
		budget := pr.MAX_PROTOCOL_PAYLOAD_SIZE,
	) -> (
		cursor: Ticket_Cursor,
		bytes: int,
	) {
		arena: virtual.Arena
		assert(virtual.arena_init_growing(&arena) == nil)
		defer virtual.arena_destroy(&arena)
		a := virtual.arena_allocator(&arena)
		query, err := json.marshal(q, allocator = a)
		assert(err == nil)
		wire: [1024]byte
		n := pr.serializeTicketQueryRequest(1, query, wire[:])
		assert(n > 2)
		reads := [1]db.Ticket_Read_Cursor{{id = 5, through = 20}}
		request := db.Request {
			opcode       = .C_QueryTickets,
			workspace    = "tickets",
			actor        = "alice",
			body         = wire[2:n],
			ticket_reads = reads[:],
			timestamp    = 2_000_000,
		}
		output := db.Command_Output {
			limit = budget + size_of(db.Command_Frame),
		}
		defer db.destroy_command_output(&output)
		assert(sqlite_query_tickets(store, &request, &output) == sql.OK && output.count == 1)
		frame := output.frames[0].payload
		assert(pr.get_opcode(frame) == .S_TicketPage)
		length, _ := endian.get_u32(frame[6:], .Big)
		page: Ticket_Page_Metadata
		assert(json.unmarshal(frame[10:][:length], &page, allocator = a) == nil)
		testing.expect_value(t, page.total_count, 7 if q.assignee == "" else 6)
		testing.expect_value(t, page.has_more, more)
		pos := 10 + int(length)
		rows, _ := endian.get_u16(frame[pos:], .Big)
		assert(int(rows) == len(ids) && len(page.activity) == len(ids))
		pos += 3
		for id, i in ids {
			asset, next, parse_err := pr.parseAssetFromPayload(frame, pos)
			assert(parse_err == nil)
			testing.expect_value(t, asset.asset_id, id)
			testing.expect_value(
				t,
				page.activity[i],
				Ticket_Activity{1, true, true, fmt.aprint(id, allocator = a), "-5"} if id != 5 else Ticket_Activity{0, true, true, "20", "7"},
			)
			pos = next
		}
		if len(ids) == 0 {
			testing.expect_value(t, page.cursor, Ticket_Cursor{})
			return {}, len(frame)
		}
		last := fmt.aprint(ids[len(ids) - 1])
		testing.expect_value(t, page.cursor, Ticket_Cursor{last, rank, ""})
		return {last, rank, ""}, len(frame)
	}
	q := Ticket_Query {
		sort  = "priority",
		limit = 2,
	}
	cursor, size := check(t, &store, q, {1, max(u64)}, "1", true); defer delete(cursor.id)
	short, _ := check(t, &store, q, {1}, "0", true, size - 2); defer delete(short.id)
	q.cursor = short
	resume, _ := check(t, &store, q, {max(u64), 2}, "1", true); defer delete(resume.id)
	q.cursor = cursor
	next, _ := check(t, &store, q, {2, 6}, "2", true); defer delete(next.id)
	q.cursor = next
	last, _ := check(t, &store, q, {3, 7}, "3", true); defer delete(last.id)
	q.cursor = last
	end, _ := check(t, &store, q, {5}, "3", false); defer delete(end.id)
	q = {
		sort       = "priority",
		status     = "open",
		assignee   = "alice",
		descending = true,
		limit      = 2,
	}
	first_desc, _ := check(t, &store, q, {5, 6}, "2", true); defer delete(first_desc.id)
	q.cursor = first_desc
	next_desc, _ := check(t, &store, q, {3, max(u64)}, "1", true); defer delete(next_desc.id)
	q.cursor = next_desc
	end_desc, _ := check(t, &store, q, {2, 1}, "0", false); defer delete(end_desc.id)
	q.cursor = {"1", "-1", ""}
	check(t, &store, q, {}, "", false)
	assert(db.commit(&store) == sql.OK)
}

@(test)
test_sqlite_ticket_attention_byte_boundary :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "nrc-attention-budget-*", context.allocator)
	assert(err == nil)
	defer {os.remove_all(dir); delete(dir)}
	path := fmt.caprintf("%s/shard.sqlite3", dir); defer delete(path)
	store, rc := db.open(path, create = true)
	assert(rc == sql.OK)
	defer db.close(&store)
	assert(db.begin(&store) == sql.OK)
	for i in 1 ..= 3 {
		filename := fmt.aprintf("file-%d.txt", i); defer delete(filename)
		file_id := fmt.aprintf("file-%d", i); defer delete(file_id)
		attachments := [2]pr.Attachment {
			{file_id = task_query_test_bytes(file_id), filename = task_query_test_bytes(filename), size = u64(i * 11)},
			{file_id = task_query_test_bytes("extra"), filename = task_query_test_bytes("extra.txt"), size = 13},
		}
		preview := `{"version":1,"title":"Ticket","status":"open"}`
		if i == 1 do preview = `{"version":1,"title":"Ticket","status":"open","follow_up_at":"1"}`
		ticket := pr.Asset {
			asset_id    = u64(i),
			asset_type  = .Ticket,
			owner       = task_query_test_bytes("bob"),
			created_at  = -i64(i * 100),
			preview     = task_query_test_bytes(preview),
			attachments = attachments[:3 - i],
		}
		assert(sqlite_put_asset(&store, "tickets", &ticket, insert_only = true) == sql.OK)
	}
	for id in 10 ..< 19 {
		entry := pr.Asset {
			asset_id    = u64(id),
			asset_type  = .TicketEntry,
			parent_type = .Asset,
			parent_id   = 1,
			created_at  = -200,
			preview     = task_query_test_bytes(`{"kind":"customer_reply"}`),
		}
		assert(sqlite_put_asset(&store, "tickets", &entry, insert_only = true) == sql.OK)
	}
	reply := pr.Asset {
		asset_id    = 19,
		asset_type  = .TicketEntry,
		parent_type = .Asset,
		parent_id   = 2,
		created_at  = -50,
		preview     = task_query_test_bytes(`{"kind":"public_reply"}`),
	}
	assert(sqlite_put_asset(&store, "tickets", &reply, insert_only = true) == sql.OK)
	negative_cursor_id :: u64(1) << 63
	check :: proc(t: ^testing.T, store: ^db.Store, body: string, budget: int, ids: []u64, cursor: string, more: bool) -> int {
		wire: [256]byte
		n := pr.serializeTicketQueryRequest(1, task_query_test_bytes(body), wire[:])
		reads := [1]db.Ticket_Read_Cursor{{id = 3, through = 3}}
		req := db.Request {
			opcode       = .C_QueryTickets,
			workspace    = "tickets",
			actor        = "alice",
			timestamp    = 1_000_000,
			body         = wire[2:n],
			ticket_reads = reads[:],
		}
		output := db.Command_Output {
			limit = budget + size_of(db.Command_Frame),
		}
		defer db.destroy_command_output(&output)
		if !testing.expect_value(t, sqlite_query_tickets(store, &req, &output), sql.OK) do return 0
		if !testing.expect_value(t, output.count, 1) do return 0
		frame := output.frames[0].payload
		if !testing.expect_value(t, pr.get_opcode(frame), .S_TicketPage) do return 0
		length, _ := endian.get_u32(frame[6:], .Big)
		pos := 10 + int(length)
		arena: virtual.Arena
		assert(virtual.arena_init_growing(&arena) == nil)
		defer virtual.arena_destroy(&arena)
		context.allocator = virtual.arena_allocator(&arena)
		page: Ticket_Page_Metadata
		assert(json.unmarshal(frame[10:pos], &page) == nil)
		rows, _ := endian.get_u16(frame[pos:], .Big)
		if !testing.expect_value(t, int(rows), len(ids)) || !testing.expect_value(t, len(page.activity), len(ids)) do return 0
		cursor_number := "-9223372036854775808" if cursor == "9223372036854775808" else cursor
		testing.expect_value(t, page.cursor, Ticket_Cursor{cursor, cursor_number, ""})
		testing.expect_value(t, page.has_more, more)
		testing.expect_value(t, page.total_count_omitted, true)
		pos += 3
		for id, i in ids {
			attachments: [2]pr.Attachment
			asset, end, parse_err := pr.parseAssetFromPayload(frame, pos, attachments[:])
			if !testing.expect_value(t, parse_err, nil) do return 0
			pos = end
			testing.expect_value(t, asset.asset_id, id)
			if id == negative_cursor_id {
				testing.expect_value(t, len(asset.attachments), 0)
				testing.expect_value(t, page.activity[i], Ticket_Activity{unread = 1, waiting = true, latest = "9223372036854775808", timestamp = "-400"})
				continue
			}
			if !testing.expect_value(t, len(asset.attachments), 3 - int(id)) do return 0
			if id < 3 {
				testing.expect_value(t, string(asset.attachments[0].filename), fmt.aprintf("file-%d.txt", id))
				testing.expect_value(t, asset.attachments[0].size, id * 11)
			}
			if id == 1 {
				testing.expect_value(t, string(asset.attachments[1].filename), "extra.txt")
				testing.expect_value(t, asset.attachments[1].size, u64(13))
			}
			expected := Ticket_Activity {
				unread    = 0 if id == 3 else 1,
				waiting   = true,
				latest    = fmt.aprint(id),
				timestamp = fmt.aprint(-i64(id * 100)),
			}
			if id == 1 do expected = {
				unread        = 10,
				waiting       = true,
				follow_up_due = true,
				latest        = "18",
				timestamp     = "-100",
			}
			if id == 2 do expected = {
				unread    = 1,
				waiting   = false,
				latest    = "2",
				timestamp = "-50",
			}
			testing.expect_value(t, page.activity[i], expected)
		}
		testing.expect_value(t, pos, len(frame))
		return len(frame)
	}
	body :: `{"mode":"attention","sort":"id","descending":true,"limit":3,"read_snapshot":1}`
	full := check(t, &store, body, pr.MAX_PROTOCOL_PAYLOAD_SIZE, {3, 2, 1}, "1", false)
	if full == 0 do return
	check(t, &store, body, full, {3, 2, 1}, "1", false)
	check(t, &store, body, full - 1, {3, 2}, "2", true)
	check(
		t,
		&store,
		`{"mode":"attention","sort":"id","descending":true,"limit":3,"read_snapshot":1,"cursor":{"id":"2","number":"2"}}`,
		full - 1,
		{1},
		"1",
		false,
	)
	negative_ticket := pr.Asset {
		asset_id   = negative_cursor_id,
		asset_type = .Ticket,
		created_at = -400,
		preview    = task_query_test_bytes(`{"title":"Negative sort key","status":"open"}`),
	}
	assert(sqlite_put_asset(&store, "tickets", &negative_ticket, insert_only = true) == sql.OK)
	signed_body :: `{"mode":"attention","sort":"id","descending":true,"limit":4,"read_snapshot":1}`
	signed_full := check(t, &store, signed_body, pr.MAX_PROTOCOL_PAYLOAD_SIZE, {3, 2, 1, negative_cursor_id}, "9223372036854775808", false)
	if signed_full == 0 do return
	check(t, &store, signed_body, signed_full, {3, 2, 1, negative_cursor_id}, "9223372036854775808", false)
	check(t, &store, signed_body, signed_full - 1, {3, 2, 1}, "1", true)
	assert(db.commit(&store) == sql.OK)
}

worker_db_test_ticket_send :: proc(c: ^NRC_Connection, query: string, correlation: u32) {
	buffer: [65536]byte
	n := pr.serializeTicketQueryRequest(correlation, transmute([]byte)query, buffer[:]); assert(n > 0)
	process_protocol_payload(c, buffer[:n])
}

worker_db_test_ticket_error :: proc(t: ^testing.T, c: ^NRC_Connection, correlation: u32, text: string) {
	if !testing.expect_value(t, send_queue_len(c), 1) do return
	item := send_queue_pop(c); defer frame_lease_dispose(&item.lease)
	frame := frame_lease_data(item.lease); _, h, _ := ws.readFrameHeader(frame)
	expected: [256]byte
	n := pr.serializeErrorResponse({origin_opcode = .C_QueryTickets, correlation_id = correlation, error_msg = transmute([]byte)text}, expected[:])
	testing.expect_value(t, string(frame[h:]), string(expected[:n]))
}

// Expected facts for the fixed fixture below, independent of runtime indexes.
worker_db_test_ticket_fact :: proc(id: u64, q: Ticket_Query) -> (activity: Ticket_Activity, number: i64, text: string) {
	index := id == max(u64) ? 4 : int(id - 1)
	timestamps := [5]i64{90, 20, 30, 40, 90}
	latest := [5]string{"12", "2", "3", "4", "18446744073709551615"}
	times := [5]string{"90", "20", "30", "40", "90"}
	unread := [5]int{3, 0, 1, 1, 1}
	priorities := [5]i64{3, 1, 2, 0, 1}
	follow_ups := [5]i64{0, 1, max(i64), 0, 0}
	titles := [5]string{"äpfel", "beta", "beta", "delta", "omega"}
	statuses := [5]string{"open", "closed", "open", "waiting_customer", "open"}
	assignees := [5]string{"alice", "alice", "bob", "", ""}
	companies := [5]string{"zulu", "# 22", "# 999", "", ""}
	contacts := [5]string{"änne", "guest", "", "visitor@example.test", ""}
	if q.read_snapshot == 7 {unread[0] = 0; unread[3] = 0}
	activity = {
		unread        = unread[index],
		waiting       = index != 1 && index != 3,
		follow_up_due = index == 1,
		latest        = latest[index],
		timestamp     = times[index],
	}
	switch q.sort {
	case "id":
		number = i64(id)
	case "priority":
		number = priorities[index]
	case "follow_up_at":
		number = follow_ups[index]
	case "title":
		text = titles[index]
	case "status":
		text = statuses[index]
	case "assignee":
		text = assignees[index]
	case "company_id":
		text = companies[index]
	case "contact_id":
		text = contacts[index]
	case:
		number = timestamps[index]
	}
	return
}

worker_db_test_ticket_pages :: proc(t: ^testing.T, c: ^NRC_Connection, fixtures: []pr.Asset, initial: Ticket_Query, ids: []u64) {
	q := initial
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil); defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	start := 0
	for {
		query, _ := json.marshal(q, allocator = a)
		worker_db_test_ticket_send(c, string(query), 1300); worker_db_test_pump(t)
		if !testing.expect_value(t, send_queue_len(c), 1) do return
		item := send_queue_pop(c); defer frame_lease_dispose(&item.lease)
		frame := frame_lease_data(item.lease); _, h, _ := ws.readFrameHeader(frame)
		end := min(start + q.limit, len(ids))
		omit_total := q.mode == "attention" || q.omit_total_count
		page := Ticket_Page_Metadata {
			has_more            = end < len(ids),
			total_count         = omit_total ? 0 : len(ids),
			total_count_omitted = omit_total,
		}
		if end > start do page.activity = make([dynamic]Ticket_Activity, 0, end - start, a)
		assets := make([]pr.Asset, end - start, a)
		for id, i in ids[start:end] {
			found := false
			for fixture in fixtures {
				if fixture.asset_id == id {assets[i] = fixture; found = true; break}
			}
			if !testing.expect(t, found) do return
			activity: Ticket_Activity
			number: i64
			text: string
			if q.mode == "entries" {number = assets[i].created_at} else {activity, number, text = worker_db_test_ticket_fact(id, q)}
			append(&page.activity, activity)
			page.cursor = {fmt.aprint(id, allocator = a), fmt.aprint(number, allocator = a), text}
		}
		metadata, _ := json.marshal(page, allocator = a)
		msg := pr.TicketPage {
			correlation_id = 1300,
			metadata       = metadata,
			assets         = assets[:],
			full_content   = q.mode == "entries",
		}
		expected := make([]byte, pr.getSizeTicketPage(msg), a)
		pr.serializeTicketPage(msg, expected)
		if !testing.expect_value(t, string(frame[h:]), string(expected)) do return
		if !page.has_more do break
		q.cursor = page.cursor
		start = end
	}
}

worker_db_test_tickets :: proc(t: ^testing.T, c: ^NRC_Connection, path: cstring) {
	store, rc := db.open(path); if !testing.expect_value(t, rc, sql.OK) do return
	defer db.close(&store)
	attachment := [1]pr.Attachment{{file_id = task_query_test_bytes("f1"), filename = task_query_test_bytes("ticket-one.txt"), size = 137}}
	fixtures := [?]pr.Asset {
		{
			asset_id = 1,
			asset_type = .Ticket,
			created_at = 10,
			preview = task_query_test_bytes(`{"title":"Äpfel","status":"open","assignee":"alice","priority":"urgent","company_id":"20","contact_id":"21"}`),
			payload = task_query_test_bytes("alpha body"),
			attachments = attachment[:],
		},
		{
			asset_id = 2,
			asset_type = .Ticket,
			owner = task_query_test_bytes("alice"),
			created_at = 20,
			preview = task_query_test_bytes(
				`{"title":"beta","status":"closed","assignee":"alice","follow_up_at":"1","company_id":"22","requester_name":"Guest"}`,
			),
			payload = task_query_test_bytes("pageprobe"),
		},
		{
			asset_id = 3,
			asset_type = .Ticket,
			created_at = 30,
			preview = task_query_test_bytes(
				`{"title":"beta","status":"open","assignee":"bob","priority":"high","follow_up_at":"9223372036854775807","company_id":"999"}`,
			),
			payload = task_query_test_bytes("pageprobe"),
		},
		{
			asset_id = 4,
			asset_type = .Ticket,
			created_at = 40,
			preview = task_query_test_bytes(
				`{"title":"delta","status":"waiting_customer","priority":"low","follow_up_at":"01","requester":"visitor@example.test"}`,
			),
		},
		{asset_id = max(u64), asset_type = .Ticket, created_at = 90, preview = task_query_test_bytes(`{"title":"omega","status":"open"}`), payload = task_query_test_bytes("pageprobe")},
		{asset_id = 6, asset_type = .Ticket, preview = task_query_test_bytes("invalid")},
		{
			asset_id = 10,
			asset_type = .TicketEntry,
			parent_type = .Asset,
			parent_id = 1,
			created_at = 80,
			preview = task_query_test_bytes(`{"kind":"customer_reply"}`),
			payload = task_query_test_bytes("reply needle split\x00word afterzero pageprobe"),
		},
		{
			asset_id = 11,
			asset_type = .TicketEntry,
			parent_type = .Asset,
			parent_id = 1,
			created_at = 60,
			preview = task_query_test_bytes(`{"kind":"public_reply"}`),
		},
		{
			asset_id = 12,
			asset_type = .TicketEntry,
			parent_type = .Asset,
			parent_id = 1,
			created_at = 70,
			preview = task_query_test_bytes(`{"kind":"customer_reply"}`),
		},
		{
			asset_id = 13,
			asset_type = .TicketEntry,
			parent_type = .Asset,
			parent_id = 1,
			created_at = 90,
			preview = task_query_test_bytes("invalid"),
			payload = task_query_test_bytes("malformed needle"),
		},
		{
			asset_id = 14,
			asset_type = .TicketEntry,
			parent_type = .Task,
			parent_id = 1,
			created_at = 999,
			preview = task_query_test_bytes(`{"kind":"customer_reply"}`),
		},
		{asset_id = 20, asset_type = .Note, preview = task_query_test_bytes(`{"title":"ZULU"}`)},
		{asset_id = 21, asset_type = .Note, preview = task_query_test_bytes(`{"title":"Änne"}`)},
		{
			asset_id = 22,
			asset_type = .Reminder,
			owner = task_query_test_bytes("bob"),
			preview = task_query_test_bytes(`{"visibility":"personal","title":"secret"}`),
		},
	}
	testing.expect_value(t, db.begin(&store), sql.OK)
	testing.expect_value(t, sql.exec(store.db, "DELETE FROM edges; DELETE FROM assets; DELETE FROM tasks", nil, nil, nil), sql.OK)
	for &fixture in fixtures {
		fixture.payload_raw_len = u32(len(fixture.payload))
		testing.expect_value(t, sqlite_put_asset(&store, c.workspace_id, &fixture), sql.OK)
	}
	testing.expect_value(t, sqlite_put_asset(&store, "foreign-tickets", &fixtures[0]), sql.OK)
	testing.expect_value(t, db.commit(&store), sql.OK)
	M :: max(u64)
	worker_db_test_ticket_pages(t, c, fixtures[:], {search = "splitword", limit = 2}, {})
	worker_db_test_ticket_pages(t, c, fixtures[:], {search = "afterzero", limit = 2}, {1})
	worker_db_test_ticket_pages(t, c, fixtures[:], {search = "split\uE000word", limit = 2}, {})
	worker_db_test_ticket_pages(t, c, fixtures[:], {search_results = true, limit = 1}, {})
	worker_db_test_ticket_pages(
		t, c, fixtures[:],
		{search_results = true, ids = {"1", "0x1", "2", "18446744073709551615", "20", "999", "invalid"}, status = "open", sort = "title", limit = 1},
		{M, 1},
	)
	worker_db_test_ticket_pages(t, c, fixtures[:], {search_results = true, ids = {"2", "4"}, search = "afterzero", limit = 1}, {})
	worker_db_test_ticket_pages(t, c, fixtures[:], {search_results = true, ids = {"1", "4"}, search = " äpf ", limit = 1}, {1})
	worker_db_test_ticket_send(c, `{"search":" äp "}`, 1300)
	worker_db_test_pump(t)
	worker_db_test_ticket_error(t, c, 1300, "Ticket search requires at least 3 characters")
	worker_db_test_ticket_pages(t, c, fixtures[:], {sort = "id", search = "  ", limit = 5}, {max(u64), 1, 2, 3, 4})
	worker_db_test_ticket_pages(
		t, c, fixtures[:],
		{mode = "attention", sort = "id", descending = true, search_results = true, ids = {"18446744073709551615", "1", "3"}, limit = 1},
		{1, M},
	)
	worker_db_test_ticket_pages(t, c, fixtures[:], {mode = "attention", sort = "id", descending = true, search = "afterzero", limit = 1}, {1})
	worker_db_test_ticket_pages(t, c, fixtures[:], {mode = "attention", sort = "id", descending = true, follow_up = "due", limit = 1}, {2})
	worker_db_test_ticket_pages(t, c, fixtures[:], {sort = "follow_up_at", follow_up = "due", priority = "normal", descending = true, limit = 1}, {2})
	worker_db_test_ticket_pages(
		t,
		c,
		fixtures[:],
		{mode = "attention", sort = "id", descending = true, status = "closed", assignee = "alice", company = "22", priority = "normal", limit = 1},
		{2},
	)
	worker_db_test_ticket_pages(
		t,
		c,
		fixtures[:],
		{mode = "attention", sort = "id", search = "afterzero", descending = true, omit_total_count = true, limit = 1, cursor = {"1", "10", ""}},
		{1},
	)
	for f in ([?]struct {
			sort:                  string,
			ascending, descending: [5]u64,
		}{{"id", {M, 1, 2, 3, 4}, {4, 3, 2, 1, M}}, {"activity", {2, 3, 4, M, 1}, {M, 1, 4, 3, 2}}, {"priority", {4, M, 2, 3, 1}, {1, 3, M, 2, 4}}, {"follow_up_at", {M, 4, 1, 2, 3}, {3, 2, M, 4, 1}}, {"title", {3, 2, 4, M, 1}, {1, M, 4, 3, 2}}, {"status", {2, M, 3, 1, 4}, {4, M, 3, 1, 2}}, {"assignee", {M, 4, 2, 1, 3}, {3, 2, 1, M, 4}}, {"company_id", {M, 4, 2, 3, 1}, {1, 3, 2, M, 4}}, {"contact_id", {M, 3, 2, 4, 1}, {1, 4, 2, M, 3}}}) {
		ascending, descending := f.ascending, f.descending
		worker_db_test_ticket_pages(t, c, fixtures[:], {sort = f.sort, limit = 2}, ascending[:])
		worker_db_test_ticket_pages(t, c, fixtures[:], {sort = f.sort, descending = true, limit = 2}, descending[:])
	}
	for f in ([?]struct {
			query: Ticket_Query,
			ids:   []u64,
		}{{{mode = "entries", parent = "1", limit = 2}, {11, 12, 10, 13}}, {{mode = "entries", parent = "999", limit = 2}, {}}, {{mode = "attention", sort = "id", descending = true, limit = 1}, {4, 2, 1, M}}, {{mode = "attention", sort = "id", descending = true, limit = 1, omit_total_count = true}, {4, 2, 1, M}}, {{search = "NEEDLE", limit = 2}, {1}}, {{search = "malformed needle", limit = 2}, {1}}, {{search = "äPFEL", limit = 2}, {1}}, {{search = "absent", limit = 2}, {}}, {{priority = "normal", limit = 1}, {2, M}}, {{follow_up = "due", limit = 1}, {2}}, {{status = "open", assignee = "alice", company = "20", limit = 1}, {1}}, {{search_results = true, ids = {"1", "4", "999"}, limit = 1}, {4, 1}}}) {worker_db_test_ticket_pages(t, c, fixtures[:], f.query, f.ids)}
	worker_db_test_ticket_send(c, `{"mode":"read","read_snapshot":7,"read_start":true,"read":{"4":"4","1":"10","6":"99"}}`, 1301)
	worker_db_test_ticket_send(c, `{"mode":"read","read_snapshot":7,"read_end":true,"read":{"1":"12","999":"99","20":"99"}}`, 1300)
	worker_db_test_pump(t)
	if testing.expect_value(t, send_queue_len(c), 2) {
		for _ in 0 ..< 2 {item := send_queue_pop(c); frame_lease_dispose(&item.lease)}
	}
	testing.expect_value(t, c.ticket_read_snapshot, u32(7)); testing.expect_value(t, len(c.ticket_read_cursors), 2)
	worker_db_test_ticket_pages(t, c, fixtures[:], {sort = "title", limit = 2, read_snapshot = 7}, {3, 2, 4, M, 1})
	text_search := Ticket_Query{search = "pageprobe", sort = "activity", descending = true, limit = 1, omit_total_count = true, read_snapshot = 7}
	// The first cursor splits a timestamp tie; ticket 1 matches through a reply.
	worker_db_test_ticket_pages(t, c, fixtures[:], text_search, {M, 1, 3, 2})
	// More recent FTS hits must not fill the page before the due filter runs.
	text_search.follow_up = "due"
	worker_db_test_ticket_pages(t, c, fixtures[:], text_search, {2})
	text_search.follow_up, text_search.status = "", "open"
	worker_db_test_ticket_pages(t, c, fixtures[:], text_search, {M, 1, 3})
	text_search.search, text_search.status = "alpha body", ""
	worker_db_test_ticket_pages(t, c, fixtures[:], text_search, {1})
	text_search.search = "no-such-ticket-phrase"
	worker_db_test_ticket_pages(t, c, fixtures[:], text_search, {})
	// M and 1 tie at time 90 across the first page boundary. The snapshot
	// changes the badges for 1 and 4, but not for the unmarked M and 3.
	worker_db_test_ticket_pages(
		t, c, fixtures[:],
		{search_results = true, ids = {"1", "4", "3", "18446744073709551615", "6", "999", "0x1"}, sort = "activity", descending = true,
		 limit = 1, omit_total_count = true, read_snapshot = 7},
		{M, 1, 4, 3},
	)
	for omit_total in ([?]bool{false, true}) {
		worker_db_test_ticket_pages(
			t,
			c,
			fixtures[:],
			{mode = "attention", sort = "id", descending = true, limit = 1, omit_total_count = omit_total, read_snapshot = 7},
			{2, 1, M},
		)
	}
	worker_db_test_ticket_send(c, `{"sort":"unread","read_snapshot":7}`, 1300)
	worker_db_test_pump(t)
	worker_db_test_ticket_error(t, c, 1300, "Invalid ticket query")
	// The tied timestamps straddle the cursor; IDs break the tie in unsigned descending order.
	worker_db_test_ticket_pages(t, c, fixtures[:], {sort = "activity", descending = true, limit = 1, read_snapshot = 7}, {M, 1, 4, 3, 2})
	// The second upload supersedes the first before either completion reaches the worker.
	worker_db_test_ticket_send(c, `{"mode":"read","read_snapshot":8,"read_start":true,"read_end":true,"read":{"1":"10"}}`, 1302)
	worker_db_test_ticket_send(c, `{"mode":"read","read_snapshot":8,"read_start":true,"read_end":true,"read":{"2":"2"}}`, 1303)
	worker_db_test_pump(t)
	if testing.expect_value(t, send_queue_len(c), 2) {
		item := send_queue_pop(c); data := frame_lease_data(item.lease); _, h, _ := ws.readFrameHeader(data)
		encoded: [256]byte; n := pr.serializeErrorResponse({origin_opcode = .C_QueryTickets, correlation_id = 1302, error_msg = task_query_test_bytes("Ticket read upload superseded")}, encoded[:])
		testing.expect_value(t, string(data[h:]), string(encoded[:n])); frame_lease_dispose(&item.lease)
		item = send_queue_pop(c); frame_lease_dispose(&item.lease)
	}
	testing.expect_value(t, c.ticket_read_snapshot, u32(8)); testing.expect_value(t, len(c.ticket_read_cursors), 0)
	errors := [3]string{"Ticket read snapshot unavailable", "Invalid ticket read upload", "Invalid ticket query"}
	for query, i in ([3]string{`{"read_snapshot":7}`, `{"mode":"read","read_snapshot":8,"read":{"1":"5"}}`, `{"priority":null}`}) {
		worker_db_test_ticket_send(c, query, u32(1310 + i)); worker_db_test_pump(t)
		worker_db_test_ticket_error(t, c, u32(1310 + i), errors[i])
	}
	// A failed upload chunk must prevent a queued end from certifying it.
	testing.expect_value(t, sql.exec(store.db, "ALTER TABLE ticket_metadata RENAME TO unavailable_ticket_metadata", nil, nil, nil), sql.OK)
	worker_db_test_ticket_send(c, `{"mode":"read","read_snapshot":9,"read_start":true,"read":{"1":"12"}}`, 1320)
	worker_db_test_ticket_send(c, `{"mode":"read","read_snapshot":9,"read_end":true}`, 1321)
	worker_db_test_pump(t)
	if testing.expect_value(t, send_queue_len(c), 2) {
		item := send_queue_pop(c); data := frame_lease_data(item.lease); _, h, _ := ws.readFrameHeader(data)
		encoded: [256]byte
		n := pr.serializeErrorResponse(
			{origin_opcode = .C_QueryTickets, correlation_id = 1320, error_msg = task_query_test_bytes("Failed to query tickets")},
			encoded[:],
		)
		testing.expect_value(t, string(data[h:]), string(encoded[:n])); frame_lease_dispose(&item.lease)
		worker_db_test_ticket_error(t, c, 1321, "Ticket read upload superseded")
	}
	testing.expect_value(t, c.ticket_read_snapshot, u32(0))
	testing.expect_value(t, c.ticket_read_upload, u32(0))
	testing.expect_value(t, sql.exec(store.db, "ALTER TABLE unavailable_ticket_metadata RENAME TO ticket_metadata", nil, nil, nil), sql.OK)

	// A single entry larger than the admitted result cannot produce a looping
	// empty page; the next successful query also proves temporary-table cleanup.
	large: [5000]byte
	oversized := pr.Asset {
		asset_id        = 30,
		asset_type      = .TicketEntry,
		parent_type     = .Asset,
		parent_id       = 30,
		payload         = large[:],
		payload_raw_len = len(large),
	}
	testing.expect_value(t, db.begin(&store), sql.OK)
	testing.expect_value(t, sqlite_put_asset(&store, c.workspace_id, &oversized), sql.OK)
	testing.expect_value(t, db.commit(&store), sql.OK)
	worker_db_test_ticket_send(c, `{"mode":"entries","parent":"30"}`, 1322); worker_db_test_pump(t)
	worker_db_test_ticket_error(t, c, 1322, "Ticket exceeds page byte limit")
	worker_db_test_ticket_pages(t, c, fixtures[:], {sort = "title", limit = 2}, {3, 2, 4, M, 1})
	testing.expect(t, td.database.port.in_flight == 0 && td.database.port.charged_bytes == 0)
}
@(test)
test_ticket_priority_follow_up_validation :: proc(t: ^testing.T) {
	base := `{"version":1,"title":"Ticket","company_id":"","contact_id":"","requester":"","requester_name":"","status":"open","assignee":""`
	valid := [?]string {
		"",
		`,"priority":"low"`,
		`,"priority":"normal"`,
		`,"priority":"high"`,
		`,"priority":"urgent"`,
		`,"follow_up_at":""`,
		`,"follow_up_at":"1"`,
		`,"follow_up_at":"9223372036854775807"`,
		`,"category":""`,
		`,"category":"bug"`,
		`,"category":"support"`,
		`,"category":"feature"`,
		`,"category":"unclear"`,
	}
	invalid := [?]string {
		`,"category":null`,
		`,"category":1`,
		`,"category":"Bug"`,
		`,"category":"other"`,
		`,"category":"bug","category":"support"`,
		`,"priority":""`,
		`,"priority":null`,
		`,"priority":1`,
		`,"priority":"HIGH"`,
		`,"follow_up_at":null`,
		`,"follow_up_at":1`,
		`,"follow_up_at":"0"`,
		`,"follow_up_at":"01"`,
		`,"follow_up_at":"-1"`,
		`,"follow_up_at":"+1"`,
		`,"follow_up_at":" 1"`,
		`,"follow_up_at":"1.0"`,
		`,"follow_up_at":"9223372036854775808"`,
		`,"priority":"low","priority":"high"`,
	}
	for suffix in valid {
		preview := fmt.aprint(base, suffix, "}"); defer delete(preview)
		testing.expectf(t, validate_ticket_asset(.Ticket, .None, 0, .Plain, 0, transmute([]byte)preview, nil), "valid suffix %s", suffix)
	}
	for suffix in invalid {
		preview := fmt.aprint(base, suffix, "}"); defer delete(preview)
		testing.expectf(t, !validate_ticket_asset(.Ticket, .None, 0, .Plain, 0, transmute([]byte)preview, nil), "invalid suffix %s", suffix)
	}
}
