package sqlite_bench

import nrc "../.."

import "../../clock"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"
import pr "../../protocol"
import sql "../../sqlite"
import db "../../workspace_db"

SQLITE_TICKET_BENCH_WORKSPACE :: "ticket-bench"
SQLITE_TICKET_BENCH_CORRELATION :: 73
SQLITE_TICKET_BENCH_TIMESTAMP :: 2_000_000_000
SQLITE_TICKET_BENCH_SAMPLE_NS :: 500_000_000
SQLITE_TICKET_BENCH_PORTAL_REQUESTER :: "customer@example.test"
SQLITE_TICKET_BENCH_PORTAL_ID :: 1
SQLITE_TICKET_BENCH_PORTAL_REVISION :: 2

SQLite_Ticket_Bench_Sample :: struct {
	rounds:  int,
	elapsed: i64,
}

// Single executor commands, without worker admission or network time. Reads
// use a read-only WAL connection; every mutation gets its own FULL commit.
@(test)
benchmark_sqlite_tickets :: proc(t: ^testing.T) {
	enabled := os.get_env("BENCH_SQLITE_TICKETS", context.allocator); defer delete(enabled)
	if enabled != "1" do return
	compare := os.get_env("BENCH_TICKET_COMPANY_50", context.allocator); defer delete(compare)
	sorts := os.get_env("BENCH_TICKET_REGISTER_SORTS", context.allocator); defer delete(sorts)
	attention := os.get_env("BENCH_TICKET_ATTENTION", context.allocator); defer delete(attention)
	activity := os.get_env("BENCH_TICKET_ACTIVITY_100K", context.allocator); defer delete(activity)
	broad := os.get_env("BENCH_TICKET_BROAD_100K", context.allocator); defer delete(broad)
	base := os.get_env("BENCH_SQLITE_DIR", context.allocator); defer delete(base)
	fmt.println("suite,case,tickets,hot_ticket_entries,mode,rounds,elapsed_ns")
	for n in ([3]int{1000, 10000, 100000}) {
		if (activity == "1" || broad == "1") && n != 100000 do continue
		dir, err := os.make_directory_temp(base, "nrc-sqlite-tickets-*", context.allocator)
		if !testing.expect(t, err == nil) do return
		defer {os.remove_all(dir); delete(dir)}
		name := fmt.aprintf("%s/shard.sqlite3", dir); defer delete(name)
		path := strings.clone_to_cstring(name); defer delete(path)
		store, rc := db.open(path, create = true)
		if !testing.expect_value(t, rc, sql.OK) do return
		defer db.close(&store)
		sqlite_ticket_bench_seed(&store, n)
		if activity == "1" || broad == "1" {
			reader, read_rc := db.open(path, read_only = true)
			if !testing.expect_value(t, read_rc, sql.OK) do return
			defer db.close(&reader)
			for block in 0 ..< 10 {
				for variant in 0 ..< 2 {
					markers := 25000 if (block + variant) % 2 != 0 else 0
					mode := "activity_snapshot" if markers > 0 else "activity"
					if broad == "1" do mode = "trigram_broad_snapshot" if markers > 0 else "trigram_broad"
					sqlite_ticket_bench_reads(&reader, n, mode, markers)
				}
			}
			return
		}
		if sorts == "1" || attention == "1" {
			reader, read_rc := db.open(path, read_only = true)
			if !testing.expect_value(t, read_rc, sql.OK) do return
			defer db.close(&reader)
			sqlite_ticket_bench_reads(&reader, n, "attention" if attention == "1" else "register_sorts")
			continue
		}
		if compare == "snapshot" {
			reader, read_rc := db.open(path, read_only = true)
			if !testing.expect_value(t, read_rc, sql.OK) do return
			defer db.close(&reader)
			for markers in ([?]int{0, 100, 127, 128, 255, 256, 1000}) {
				mode := fmt.aprintf("snapshot_50_%d", markers); defer delete(mode)
				sqlite_ticket_bench_reads(&reader, n, mode, markers)
			}
			continue
		}
		if compare == "1" {
			for legacy in ([?]bool{true, false}) {
				marker: cstring = "DELETE FROM ticket_company_backfill"
				if legacy do marker = "INSERT INTO ticket_company_backfill VALUES(1)"
				assert(sql.exec(store.db, marker, nil, nil, nil) == sql.OK)
				reader, read_rc := db.open(path, read_only = true)
				if !testing.expect_value(t, read_rc, sql.OK) do return
				defer db.close(&reader)
				sqlite_ticket_bench_reads(&reader, n, "legacy_50" if legacy else "indexed_50")
			}
			continue
		}
		{
			reader, read_rc := db.open(path, read_only = true)
			if !testing.expect_value(t, read_rc, sql.OK) do return
			defer db.close(&reader)
			sqlite_ticket_bench_reads(&reader, n)
			sqlite_ticket_bench_reads(&reader, n, "trigram_broad_snapshot", n / 4)
			sqlite_ticket_bench_facet(&reader, n)
			sqlite_ticket_bench_read_upload(&reader, n)
		}
		sqlite_ticket_bench_writes(&store, n)
		sqlite_ticket_bench_large_cascade(&store, n)
		sqlite_ticket_bench_portal_writes(&store, n)
	}
}

sqlite_ticket_bench_fanout :: proc(i, n: int) -> int {
	if i == n do return n / 100
	if i == n - 1 do return 12
	return 2
}

sqlite_ticket_bench_entry_id :: proc(n, i, j: int) -> u64 {return u64(n + i * 1024 + j)}
sqlite_ticket_bench_time :: proc(i, j: int) -> i64 {return i64(i * 10_000 + j)}

sqlite_ticket_bench_entry_body :: proc(i, j: int) -> string {
	return "Late needle: check the network" if i % 100 == 0 && j == 2 else "Please check the network"
}

// Alice sees unassigned and own tickets in attention. Other assignees include
// n/100 distinct names on closed tickets. One in 100 tickets has both a short
// body substring (ticket) and a trigram hit (second reply). Keep most threads
// at two entries and measure both fixed and growing hot threads separately.
sqlite_ticket_bench_seed :: proc(store: ^db.Store, n: int) {
	workspace :: SQLITE_TICKET_BENCH_WORKSPACE
	arena: virtual.Arena
	assert(virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	assert(db.begin(store) == sql.OK)
	// The rare links sort first by title in both measured directions, but
	// their numeric IDs would sort last for company and first for contact.
	for title, i in ([4]string{"Zulu Services", "Alpha Services", "Zora Rare", "Ada Regular"}) {
		preview := fmt.aprintf(`%s"version":1,"title":"%s"}`, "{", title)
		a := pr.Asset {
			asset_id   = u64(n + i + 1),
			asset_type = .CustomerCompany if i < 2 else .CustomerContact,
			preview    = transmute([]byte)preview,
		}
		assert(nrc.sqlite_put_asset(store, workspace, &a, insert_only = true) == sql.OK)
	}
	for i in 1 ..= n {
		sqlite_ticket_bench_seed_thread(store, &arena, n, i)
	}
	assert(db.commit(store) == sql.OK)
	pending: ^sql.Statement
	assert(sql.prepare_v2(store.db, "SELECT count(*) FROM ticket_search_backfill", -1, &pending, nil) == sql.OK)
	defer sql.finalize(pending)
	assert(sql.step(pending) == sql.ROW && sql.column_int64(pending, 0) == 0)
}

sqlite_ticket_bench_seed_thread :: proc(store: ^db.Store, arena: ^virtual.Arena, n, i: int) {
	workspace :: SQLITE_TICKET_BENCH_WORKSPACE
	virtual.arena_free_all(arena)
	context.allocator = virtual.arena_allocator(arena)
	status, priority, follow_up := "closed", "normal", ""
	assignee: string
	switch i % 4 {
	case 0:
		assignee, status, priority, follow_up = "alice", "open", "urgent", "1"
	case 1:
		assignee, status = "bob", "open"
	case 3:
		assignee = fmt.aprintf("team-%04d", (i / 4) % (n / 100))
	}
	rare := i % 100 == 0
	preview := fmt.aprintf(
		`%s"version":1,"title":"Request %06d","status":"%s","assignee":"%s","priority":"%s","follow_up_at":"%s","company_id":"%d","contact_id":"%d","requester":"","requester_name":""}`,
		"{",
		i,
		status,
		assignee,
		priority,
		follow_up,
		n + (2 if rare else 1),
		n + (3 if rare else 4),
	)
	body := "Request body with qxy" if i % 100 == 0 else "Request body"
	a := pr.Asset {
		asset_id        = u64(i),
		asset_type      = .Ticket,
		owner           = transmute([]byte)string("bob"),
		created_at      = sqlite_ticket_bench_time(i, 0),
		updated_at      = sqlite_ticket_bench_time(i, 0),
		preview         = transmute([]byte)preview,
		payload         = transmute([]byte)body,
		payload_raw_len = u32(len(body)),
	}
	assert(nrc.sqlite_put_asset(store, workspace, &a, insert_only = true) == sql.OK)
	for j in 1 ..= sqlite_ticket_bench_fanout(i, n) {
		kind := "internal_note"
		if j == 1 {kind = "customer_reply"}
		if j == 2 && i % 4 == 1 {kind = "public_reply"}
		entry := fmt.aprintf(`%s"version":1,"kind":"%s","author":"Bob"}`, "{", kind)
		text := sqlite_ticket_bench_entry_body(i, j)
		a = {
			asset_id        = sqlite_ticket_bench_entry_id(n, i, j),
			asset_type      = .TicketEntry,
			parent_type     = .Asset,
			parent_id       = u64(i),
			owner           = transmute([]byte)string("bob"),
			created_at      = sqlite_ticket_bench_time(i, j),
			updated_at      = sqlite_ticket_bench_time(i, j),
			preview         = transmute([]byte)entry,
			payload         = transmute([]byte)text,
			payload_raw_len = u32(len(text)),
		}
		assert(nrc.sqlite_put_asset(store, workspace, &a, insert_only = true) == sql.OK)
	}
}

sqlite_ticket_bench_request :: proc(wire: []byte) -> db.Request {
	return {
		operation = .Command,
		opcode = pr.get_opcode(wire),
		body = wire[2:],
		workspace = SQLITE_TICKET_BENCH_WORKSPACE,
		actor = "alice",
		subject = "staff:alice",
		timestamp = SQLITE_TICKET_BENCH_TIMESTAMP,
	}
}

sqlite_ticket_bench_call :: proc(store: ^db.Store, req: ^db.Request, sample: ^SQLite_Ticket_Bench_Sample = nil) -> db.Command_Output {
	output := db.Command_Output {
		limit   = 1024 * 1024,
		reading = store.read_only,
	}
	start := clock.now_monotonic()
	begin_rc := db.begin(store)
	command_rc := nrc.sqlite_execute_task_command(store, req, &output) if begin_rc == sql.OK else begin_rc
	commit_rc := db.commit(store) if command_rc == sql.OK else command_rc
	elapsed := time.diff(start, clock.now_monotonic())
	if commit_rc != sql.OK {
		why := fmt.aprintf("%v: SQLite %d (%s)", req.opcode, commit_rc, sql.errmsg(store.db)); defer delete(why)
		if begin_rc == sql.OK do db.rollback(store)
		assert(false, why)
	}
	if sample != nil {sample.rounds += 1; sample.elapsed += i64(elapsed)}
	return output
}

sqlite_ticket_bench_print :: proc(label: string, n: int, mode: string, sample: SQLite_Ticket_Bench_Sample) {
	fmt.printf("SQLITE_TICKETS,%s,%d,%d,%s,%d,%d\n", label, n, sqlite_ticket_bench_fanout(n, n), mode, sample.rounds, sample.elapsed)
}

sqlite_ticket_bench_query :: proc(q: nrc.Ticket_Query, buffer: []byte) -> db.Request {
	data, err := json.marshal(q); defer delete(data)
	assert(err == nil)
	l := pr.serializeTicketQueryRequest(SQLITE_TICKET_BENCH_CORRELATION, data, buffer)
	assert(l > 2)
	return sqlite_ticket_bench_request(buffer[:l])
}

sqlite_ticket_bench_reads :: proc(store: ^db.Store, n: int, mode := "warm_read", markers := 0) {
	// Continuations use the actual first-page cursor, then check each returned
	// row against the fixture formula rather than trusting that cursor blindly.
	for label in ([?]string{"activity", "activity_next", "title", "title_next", "priority", "priority_next", "status", "status_next", "assignee", "assignee_next", "company_sort", "company_sort_next", "contact_sort", "contact_sort_next", "follow_up_due", "follow_up_due_next", "attention_fast", "attention_next", "entries_fixed", "entries_growing", "entries_next", "short_hit", "trigram_entry_hit", "trigram_entry_next", "trigram_miss", "trigram_broad", "trigram_broad_next", "search_results", "search_results_next", "attention_search_fast", "attention_search_next"}) {
		q := nrc.Ticket_Query {
			sort       = "activity",
			descending = true,
			limit      = 25,
		}
		first, stride, total, parent := n, -1, n, 0
		arena: virtual.Arena
		assert(virtual.arena_init_growing(&arena) == nil)
		defer virtual.arena_destroy(&arena)
		switch label {
		case "title", "title_next":
			q.sort, q.descending, first, stride = "title", false, 1, 1
		case "priority", "priority_next":
			q.sort, q.status, q.assignee = "priority", "open", "alice"
			stride, total = -4, n / 4
		case "status", "status_next", "assignee", "assignee_next":
			q.sort = "status" if strings.has_prefix(label, "status") else "assignee"
		case "company_sort", "company_sort_next", "contact_sort", "contact_sort_next":
			q.descending = strings.has_prefix(label, "contact")
			q.sort = "contact_id" if q.descending else "company_id"
			q.limit = 7 // At 1k the continuation crosses from rare to regular customers.
		case "follow_up_due", "follow_up_due_next":
			q.sort, q.follow_up, q.priority = "follow_up_at", "due", "urgent"
			stride, total = -4, n / 4
		case "attention_fast", "attention_next":
			q.mode, q.sort, q.omit_total_count = "attention", "id", true
			stride, total = -2, n / 2
		case "entries_fixed", "entries_growing", "entries_next":
			parent = n - 1 if label == "entries_fixed" else n
			q.mode, q.parent = "entries", fmt.aprintf("%d", parent, allocator = virtual.arena_allocator(&arena))
			q.limit = 4
			total = sqlite_ticket_bench_fanout(parent, n)
			first = total
		case "short_hit", "trigram_entry_hit", "trigram_entry_next", "trigram_miss":
			q.search = "qxy" if label == "short_hit" else "no-such-term" if label == "trigram_miss" else "late needle"
			q.limit = 4
			stride, total = -100, 0 if label == "trigram_miss" else n / 100
		case "trigram_broad", "trigram_broad_next":
			q.search, q.limit, q.omit_total_count = "request", 50, true
		case "search_results", "search_results_next":
			// Client-supplied results are filtered and re-sorted, not returned in
			// the incoming ID order. This takes a different path from text MATCH.
			context.allocator = virtual.arena_allocator(&arena)
			q.search_results, q.limit = true, 4
			q.ids = make([]string, 10)
			for &id, idx in q.ids do id = fmt.aprintf("%d", n - (len(q.ids) - 1 - idx) * 100)
			stride, total = -100, len(q.ids)
		case "attention_search_fast", "attention_search_next":
			q.mode, q.sort, q.search, q.omit_total_count, q.limit = "attention", "id", "late needle", true, 4
			stride, total = -100, n / 100
		}
		if mode == "activity" || mode == "activity_snapshot" {
			if label != "activity" && label != "activity_next" do continue
		} else if mode == "trigram_broad" || mode == "trigram_broad_snapshot" {
			if label != "trigram_broad" && label != "trigram_broad_next" do continue
		} else if mode == "attention" {
			if q.mode != "attention" || q.search != "" do continue
		} else if mode == "register_sorts" {
			if q.sort != "contact_id" && q.sort != "status" && q.sort != "assignee" do continue
		} else if mode != "warm_read" {
			if q.sort != "company_id" do continue
			q.limit = 50
		}
		snapshot := make([]db.Ticket_Read_Cursor, markers, virtual.arena_allocator(&arena))
		if markers > 0 {
			q.read_snapshot = 1
			// Spread the markers across the workspace and vary insertion order.
			for &read, j in snapshot {
				i := n - ((j * 37) % markers) * n / markers
				read = {u64(i), sqlite_ticket_bench_entry_id(n, i, 1)}
			}
		}
		if q.mode == "attention" || mode == "activity_snapshot" || mode == "trigram_broad_snapshot" {
			slice.sort_by(snapshot, proc(a, b: db.Ticket_Read_Cursor) -> bool {return a.id < b.id})
		}
		wire: [2048]byte
		req := sqlite_ticket_bench_query(q, wire[:])
		req.ticket_reads = snapshot
		remaining := total
		if strings.has_suffix(label, "_next") {
			output := sqlite_ticket_bench_call(store, &req); defer db.destroy_command_output(&output)
			{
				context.allocator = virtual.arena_allocator(&arena)
				q.cursor = sqlite_ticket_bench_validate_page(&output, q, n, parent, first, stride, total, remaining, label, markers)
			}
			first += stride * q.limit
			remaining -= q.limit
			req = sqlite_ticket_bench_query(q, wire[:])
			req.ticket_reads = snapshot
		}
		check: virtual.Arena
		assert(virtual.arena_init_growing(&check) == nil)
		defer virtual.arena_destroy(&check)
		sample: SQLite_Ticket_Bench_Sample
		for warmup := true; sample.elapsed < SQLITE_TICKET_BENCH_SAMPLE_NS; warmup = false {
			output := sqlite_ticket_bench_call(store, &req, nil if warmup else &sample)
			defer db.destroy_command_output(&output)
			{
				context.allocator = virtual.arena_allocator(&check)
				sqlite_ticket_bench_validate_page(&output, q, n, parent, first, stride, total, remaining, label, markers)
			}
			virtual.arena_free_all(&check)
		}
		sqlite_ticket_bench_print(label, n, mode, sample)
	}
}

sqlite_ticket_bench_validate_page :: proc(
	output: ^db.Command_Output,
	q: nrc.Ticket_Query,
	n, parent, first, stride, total, remaining: int,
	label: string,
	markers := 0,
) -> nrc.Ticket_Cursor {
	assert(output.count == 1, label)
	frame := output.frames[0].payload
	assert(len(frame) >= 13 && pr.get_opcode(frame) == .S_TicketPage, label)
	correlation, _ := endian.get_u32(frame[2:], .Big)
	meta_len, _ := endian.get_u32(frame[6:], .Big)
	pos := 10 + int(meta_len)
	assert(correlation == SQLITE_TICKET_BENCH_CORRELATION && pos + 3 <= len(frame), label)
	page: nrc.Ticket_Page_Metadata
	assert(json.unmarshal(frame[10:pos], &page) == nil, label)
	count, _ := endian.get_u16(frame[pos:], .Big)
	if int(count) != min(q.limit, remaining) ||
	   len(page.activity) != int(count) ||
	   page.has_more != (remaining > q.limit) ||
	   page.total_count_omitted != q.omit_total_count ||
	   page.total_count != (0 if q.omit_total_count else total) {
		assert(false, fmt.aprintf("%s: count=%d remaining=%d total=%d metadata=%s", label, count, remaining, total, frame[10:pos]))
	}
	assert(frame[pos + 2] == (1 if parent != 0 else 0), label)
	pos += 3
	last: nrc.Ticket_Cursor
	for idx in 0 ..< int(count) {
		i := first + stride * idx
		number: i64
		text := ""
		position := total - remaining + idx
		switch q.sort {
		case "status":
			// Descending open group: n, n-3, n-4, n-7, ...
			i = n - 4 * (position / 2) - 3 * (position % 2)
			text = "open"
		case "assignee":
			// Each team owns exactly 25 tickets; within a team IDs descend.
			teams := n / 100
			team := teams - 1 - position / 25
			i = 4 * ((24 - position % 25) * teams + team) + 3
			text = fmt.aprintf("team-%04d", team)
		case "company_id", "contact_id":
			rare_count := n / 100
			if position < rare_count {
				i = n - 100 * position
				text = "alpha services" if q.sort == "company_id" else "zora rare"
			} else {
				regular := position - rare_count
				i = n - 1 - regular - regular / 99
				text = "zulu services" if q.sort == "company_id" else "ada regular"
			}
		}
		id := u64(i)
		asset: pr.Asset
		err: pr.ProtocolParseError
		if parent != 0 {
			id = sqlite_ticket_bench_entry_id(n, parent, i)
			number = sqlite_ticket_bench_time(parent, i)
			asset, pos, err = pr.parseAssetFullFromPayload(frame, pos)
			assert(err == nil && asset.asset_type == .TicketEntry && asset.parent_type == .Asset && asset.parent_id == u64(parent), label)
			assert(asset.created_at == number && string(asset.payload) == sqlite_ticket_bench_entry_body(parent, i), label)
			assert(page.activity[idx] == (nrc.Ticket_Activity{}), label)
		} else {
			asset, pos, err = pr.parseAssetFromPayload(frame, pos)
			assert(err == nil && asset.asset_type == .Ticket, label)
			// Invert the spacing, rounding up to the first possible marker.
			marker := ((n - i) * markers + n - 1) / n
			marked := markers > 0 && marker < markers && marker * n / markers == n - i
			unread := 0 if marked || i % 4 >= 2 else 2
			timestamp := sqlite_ticket_bench_time(i, sqlite_ticket_bench_fanout(i, n))
			latest := sqlite_ticket_bench_entry_id(n, i, 1)
			activity := page.activity[idx]
			actual_time, time_ok := strconv.parse_i64(activity.timestamp)
			actual_latest, latest_ok := strconv.parse_u64(activity.latest)
			if !time_ok ||
			   actual_time != timestamp ||
			   !latest_ok ||
			   actual_latest != latest ||
			   activity.unread != unread ||
			   activity.waiting != (i % 4 != 1) ||
			   activity.follow_up_due != (i % 4 == 0) {
				assert(
					false,
					fmt.aprintf(
						"%s: asset=%d expected=%d cursor=%v activity=%v expected time=%d latest=%d unread=%d",
						label,
						asset.asset_id,
						id,
						page.cursor,
						activity,
						timestamp,
						latest,
						unread,
					),
				)
			}
			switch q.sort {
			case "id":
				number = i64(id)
			case "title":
				text = fmt.aprintf("request %06d", i)
			case "priority":
				number = 3
			case "follow_up_at":
				number = 1
			case "status", "assignee", "company_id", "contact_id":
				number = 0
			case:
				number = timestamp
			}
		}
		assert(asset.asset_id == id, label)
		if idx == int(count) - 1 do last = {fmt.aprintf("%d", id), fmt.aprintf("%d", number), text}
	}
	assert(pos == len(frame) && page.cursor == last, label)
	return page.cursor
}

sqlite_ticket_bench_facet :: proc(store: ^db.Store, n: int) {
	wire: [64]byte
	l := pr.serializeListTaskProjectsRequest(0, SQLITE_TICKET_BENCH_CORRELATION, wire[:], .C_ListTicketAssignees)
	assert(l > 2)
	req := sqlite_ticket_bench_request(wire[:l])
	total := n / 100 + 2
	sample: SQLite_Ticket_Bench_Sample
	for warmup := true; sample.elapsed < SQLITE_TICKET_BENCH_SAMPLE_NS; warmup = false {
		output := sqlite_ticket_bench_call(store, &req, nil if warmup else &sample); defer db.destroy_command_output(&output)
		assert(output.count == (total + 127) / 128)
		seen := 0
		for i in 0 ..< output.count {
			frame := output.frames[i].payload
			assert(len(frame) >= 17 && pr.get_opcode(frame) == .S_TicketAssignees)
			count, _ := endian.get_u16(frame[10:], .Big)
			assert(int(count) == min(128, total - seen))
			pos := 12
			for _ in 0 ..< int(count) {
				name_buf: [16]byte
				expected := "alice" if seen == 0 else "bob" if seen == 1 else fmt.bprintf(name_buf[:], "team-%04d", seen - 2)
				length, ok := endian.get_u16(frame[pos:], .Big)
				pos += 2
				assert(ok && pos + int(length) <= len(frame) && string(frame[pos:pos + int(length)]) == expected)
				pos += int(length)
				seen += 1
			}
			assert(pos + 5 == len(frame) && (frame[pos] != 0) == (seen < total))
			correlation, _ := endian.get_u32(frame[pos + 1:], .Big)
			assert(correlation == SQLITE_TICKET_BENCH_CORRELATION)
		}
		assert(seen == total)
	}
	sqlite_ticket_bench_print("assignee_facet", n, "warm_read", sample)
}

sqlite_ticket_bench_read_upload :: proc(store: ^db.Store, n: int) {
	arena: virtual.Arena
	assert(virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	reads: [64]db.Ticket_Read_Cursor
	wire: [4096]byte
	req: db.Request
	{
		context.allocator = virtual.arena_allocator(&arena)
		q := nrc.Ticket_Query {
			mode          = "read",
			read_snapshot = 1,
			read_start    = true,
			read_end      = true,
			read          = make(map[string]string),
		}
		for &r, i in reads {
			id := n - i
			// Last input points to an entry, not a ticket, and must be pruned.
			r = {u64(id) if i < len(reads) - 1 else sqlite_ticket_bench_entry_id(n, id, 1), sqlite_ticket_bench_entry_id(n, id, 1)}
			q.read[fmt.aprintf("%d", r.id)] = fmt.aprintf("%d", r.through)
		}
		req = sqlite_ticket_bench_query(q, wire[:])
	}
	req.ticket_reads = reads[:]
	req.read_generation = 1
	accepted: [dynamic]db.Ticket_Read_Cursor
	discarded: [dynamic]string
	{
		context.allocator = virtual.arena_allocator(&arena)
		for r, i in reads {
			if i < len(reads) - 1 && (n - i) % 4 < 2 {append(&accepted, r)} else {append(&discarded, fmt.aprint(r.id))}
		}
	}
	sample: SQLite_Ticket_Bench_Sample
	for warmup := true; sample.elapsed < SQLITE_TICKET_BENCH_SAMPLE_NS; warmup = false {
		output := sqlite_ticket_bench_call(store, &req, nil if warmup else &sample); defer db.destroy_command_output(&output)
		assert(output.count == 1 && len(output.ticket_reads) == len(accepted))
		for r, i in output.ticket_reads do assert(r == accepted[i])
		frame := output.frames[0].payload
		assert(len(frame) >= 13 && pr.get_opcode(frame) == .S_TicketPage)
		meta_len, _ := endian.get_u32(frame[6:], .Big)
		assert(len(frame) == int(meta_len) + 13)
		count, _ := endian.get_u16(frame[10 + int(meta_len):], .Big)
		assert(count == 0)
		page: nrc.Ticket_Page_Metadata
		assert(json.unmarshal(frame[10:][:meta_len], &page) == nil)
		defer {
			for id in page.discarded_reads do delete(id)
			delete(page.discarded_reads)
		}
		assert(len(page.discarded_reads) == len(discarded))
		for id, i in page.discarded_reads do assert(id == discarded[i])
	}
	// Applying these watermarks is connection-local, not a durable SQLite write.
	sqlite_ticket_bench_print("read_upload_64", n, "warm_read", sample)
}

SQLite_Ticket_Bench_Write :: enum {
	ticket_create,
	ticket_update,
	entry_create,
	entry_update,
	entry_delete,
	ticket_cascade_delete,
}

sqlite_ticket_bench_writes :: proc(store: ^db.Store, n: int) {
	samples: [SQLite_Ticket_Bench_Write]SQLite_Ticket_Bench_Sample
	// Keep index cardinality stable across samples. Each cycle commits a new
	// pair, edits both, removes the entry, then deletes the ticket with a reply.
	for warmup := true;; warmup = false {
		sqlite_ticket_bench_write_cycle(store, nil if warmup else &samples)
		complete := true
		for sample in samples do complete = complete && sample.elapsed >= SQLITE_TICKET_BENCH_SAMPLE_NS
		if complete do break
	}
	for sample, op in samples {
		label := fmt.aprintf("%v", op); defer delete(label)
		sqlite_ticket_bench_print(label, n, "WAL_FULL", sample)
	}
}

sqlite_ticket_bench_write_cycle :: proc(store: ^db.Store, samples: ^[SQLite_Ticket_Bench_Write]SQLite_Ticket_Bench_Sample) {
	correlation :: SQLITE_TICKET_BENCH_CORRELATION
	open_preview :: `{"version":1,"title":"Network outage","status":"open","assignee":"alice","company_id":"","contact_id":"","requester":"","requester_name":""}`
	closed_preview :: `{"version":1,"title":"Network restored","status":"closed","assignee":"bob","company_id":"","contact_id":"","requester":"","requester_name":""}`
	reply_preview :: `{"version":1,"kind":"public_reply","author":"Alice"}`
	note_preview :: `{"version":1,"kind":"internal_note","author":"Alice"}`
	ticket, entry: u64
	for op in SQLite_Ticket_Bench_Write {
		wire: [512]byte
		l: int
		preview, body: string
		id, parent: u64
		kind: pr.AssetType = .Ticket
		switch op {
		case .ticket_create, .ticket_update:
			id = ticket
			preview = open_preview if op == .ticket_create else closed_preview
			body = "Cannot connect" if op == .ticket_create else "Connection restored"
		case .entry_create, .entry_update:
			id, parent, kind = entry, ticket, .TicketEntry
			preview = reply_preview if op == .entry_create else note_preview
			body = "Investigating network outage" if op == .entry_create else "Replaced the switch"
		case .entry_delete:
			id, kind = entry, .TicketEntry
		case .ticket_cascade_delete:
			// Re-add a child outside timing so the cascade is distinct from
			// the preceding leaf delete.
			l = pr.serializeCreateAssetRequest(
				{
					asset_type = .TicketEntry,
					parent_type = .Asset,
					parent_id = ticket,
					preview = transmute([]byte)string(reply_preview),
					payload = transmute([]byte)string("Done"),
					payload_raw_len = 4,
					correlation_id = correlation,
				},
				wire[:],
			)
			assert(l > 2)
			req := sqlite_ticket_bench_request(wire[:l])
			output := sqlite_ticket_bench_call(store, &req); defer db.destroy_command_output(&output)
			assert(output.count == 2)
			child, err := pr.parseAssetCreatedMessage(output.frames[0].payload)
			assert(err == nil && child.correlation_id == correlation && child.asset.parent_id == ticket && child.asset.asset_id > entry)
			entry, id = child.asset.asset_id, ticket
		}
		switch op {
		case .ticket_create, .entry_create:
			l = pr.serializeCreateAssetRequest(
				{
					asset_type = kind,
					parent_type = .None if parent == 0 else .Asset,
					parent_id = parent,
					preview = transmute([]byte)preview,
					payload = transmute([]byte)body,
					payload_raw_len = u32(len(body)),
					correlation_id = correlation,
				},
				wire[:],
			)
		case .ticket_update, .entry_update:
			l = pr.serializeUpdateAssetRequest(
				{
					asset_id = id,
					preview = transmute([]byte)preview,
					payload = transmute([]byte)body,
					payload_raw_len = u32(len(body)),
					correlation_id = correlation,
				},
				wire[:],
			)
		case .entry_delete, .ticket_cascade_delete:
			l = pr.serializeDeleteAssetRequest(0, id, wire[:], correlation)
		}
		assert(l > 2)
		req := sqlite_ticket_bench_request(wire[:l])
		if op == .ticket_update || op == .entry_update do req.timestamp += 1
		sample: ^SQLite_Ticket_Bench_Sample
		if samples != nil && samples[op].elapsed < SQLITE_TICKET_BENCH_SAMPLE_NS do sample = &samples[op]
		output := sqlite_ticket_bench_call(store, &req, sample); defer db.destroy_command_output(&output)
		assert(output.count == (3 if op == .ticket_cascade_delete else 2))
		switch op {
		case .ticket_create, .entry_create:
			msg, err := pr.parseAssetCreatedMessage(output.frames[0].payload)
			assert(err == nil && msg.correlation_id == correlation && msg.asset.asset_type == kind && msg.asset.asset_id > ticket)
			id = msg.asset.asset_id
			if op == .ticket_create {ticket = id} else {entry = id}
		case .ticket_update, .entry_update:
			msg, err := pr.parseAssetUpdatedMessage(output.frames[0].payload)
			assert(err == nil && msg.correlation_id == correlation && msg.asset.asset_id == id && msg.asset.updated_at == req.timestamp)
		case .entry_delete, .ticket_cascade_delete:
			msg, err := pr.parseAssetDeletedMessage(output.frames[output.count - 1].payload)
			assert(err == nil && msg.correlation_id == correlation && msg.asset_id == id)
			if op == .ticket_cascade_delete do sqlite_ticket_bench_check_asset(store, entry, ticket, .TicketEntry, "", "")
		}
		sqlite_ticket_bench_check_asset(store, id, parent, kind, preview, body)
	}
	sqlite_ticket_bench_clear_history(store)
}

sqlite_ticket_bench_large_cascade :: proc(store: ^db.Store, n: int) {
	workspace :: SQLITE_TICKET_BENCH_WORKSPACE
	correlation :: SQLITE_TICKET_BENCH_CORRELATION
	children := sqlite_ticket_bench_fanout(n, n)
	assert(children + 1 <= nrc.MAX_DELETE_RECORDS)
	ticket := u64(n)
	first, last := sqlite_ticket_bench_entry_id(n, n, 1), sqlite_ticket_bench_entry_id(n, n, children)
	wire: [64]byte
	l := pr.serializeDeleteAssetRequest(0, ticket, wire[:], correlation)
	assert(l > 2)
	req := sqlite_ticket_bench_request(wire[:l])
	arena: virtual.Arena
	assert(virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	sample: SQLite_Ticket_Bench_Sample
	for warmup := true; sample.elapsed < SQLITE_TICKET_BENCH_SAMPLE_NS; warmup = false {
		output := sqlite_ticket_bench_call(store, &req, nil if warmup else &sample)
		defer db.destroy_command_output(&output)
		assert(output.count == children + 2)
		for frame, idx in output.frames[:output.count] {
			msg, err := pr.parseAssetDeletedMessage(frame.payload)
			expected := first + u64(idx) if idx < children else ticket
			assert(err == nil && msg.asset_id == expected)
			assert(msg.correlation_id == (correlation if idx == children + 1 else 0))
			assert(frame.audience == (.Subscribers if idx < children else .Other_Subscribers if idx == children else .Requester))
		}
		sqlite_ticket_bench_check_asset(store, ticket, 0, .Ticket, "", "")
		for query in ([3]cstring{"SELECT count(*) FROM assets WHERE workspace=?1 AND id BETWEEN ?2 AND ?3", "SELECT count(*) FROM ticket_entry_metadata WHERE workspace=?1 AND asset_id BETWEEN ?2 AND ?3", "SELECT count(*) FROM ticket_search_docs WHERE workspace=?1 AND asset_id BETWEEN ?2 AND ?3"}) {
			s, rc := nrc.sqlite_chronicle_statement(store, query, workspace, {first, last})
			assert(rc == sql.OK); defer sql.finalize(s)
			assert(sql.step(s) == sql.ROW && sql.column_int64(s, 0) == 0)
		}
		{
			s, rc := nrc.sqlite_chronicle_statement(store, "SELECT count(*) FROM history WHERE workspace=?1", workspace, {})
			assert(rc == sql.OK); defer sql.finalize(s)
			assert(sql.step(s) == sql.ROW && sql.column_int64(s, 0) == i64(children + 1))
		}
		// Refill the same thread and discard accumulated history outside timing.
		assert(db.begin(store) == sql.OK)
		sqlite_ticket_bench_seed_thread(store, &arena, n, n)
		assert(nrc.sqlite_chronicle_execute(store, "DELETE FROM history WHERE workspace=?1", workspace, {}) == sql.OK)
		assert(db.commit(store) == sql.OK)
	}
	sqlite_ticket_bench_print("ticket_cascade_delete_growing", n, "WAL_FULL", sample)
}

sqlite_ticket_bench_portal_writes :: proc(store: ^db.Store, n: int) {
	workspace :: SQLITE_TICKET_BENCH_WORKSPACE
	correlation :: SQLITE_TICKET_BENCH_CORRELATION
	requester :: SQLITE_TICKET_BENCH_PORTAL_REQUESTER
	account_id :: SQLITE_TICKET_BENCH_PORTAL_ID
	revision :: SQLITE_TICKET_BENCH_PORTAL_REVISION
	actor :: "nrc-tickets"
	previous_key := nrc.portal_account_service_key
	nrc.portal_account_service_key = nrc.PORTAL_TEST_KEY
	defer nrc.portal_account_service_key = previous_key
	assert(db.begin(store) == sql.OK)
	assert(
		nrc.sqlite_chronicle_execute(
			store,
			`INSERT INTO portal_accounts
 (workspace,id,revision,login,requester,name,company_id,contact_id,password_hash,disabled)
 VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,0)`,
			workspace,
			{u64(account_id), i64(revision), "bench-customer", requester, "Bench Customer", u64(n + 2), u64(n + 3), nrc.PORTAL_TEST_HASH},
		) ==
		sql.OK,
	)
	assert(db.commit(store) == sql.OK)
	preview := fmt.aprintf(
		`%s"version":1,"title":"Portal incident","status":"open","assignee":"","company_id":"%d","contact_id":"%d","requester":"%s","requester_name":"Bench Customer","category":"support"}`,
		"{",
		n + 2,
		n + 3,
		requester,
	)
	defer delete(preview)
	samples: [2]SQLite_Ticket_Bench_Sample
	for warmup := true; samples[0].elapsed < SQLITE_TICKET_BENCH_SAMPLE_NS || samples[1].elapsed < SQLITE_TICKET_BENCH_SAMPLE_NS; warmup = false {
		ticket, entry: u64
		for step in 0 ..< len(samples) {
			kind: pr.AssetType = .Ticket if step == 0 else .TicketEntry
			parent := ticket
			metadata := preview if step == 0 else `{"version":1,"kind":"customer_reply","author":"Bench Customer"}`
			body := "Portal request body" if step == 0 else "Portal customer follow-up"
			wire: [512]byte
			l := pr.serializeCreateAssetRequest(
				{
					asset_type = kind,
					parent_type = .None if parent == 0 else .Asset,
					parent_id = parent,
					preview = transmute([]byte)metadata,
					payload = transmute([]byte)body,
					payload_raw_len = u32(len(body)),
					correlation_id = correlation,
				},
				wire[:],
			)
			assert(l > 2 && l + pr.PORTAL_WRITE_PROOF_SIZE + len(requester) <= len(wire))
			// Match protocol-go EncodePortalTicketCreate's request-only trailer.
			endian.put_u64(wire[l:], .Big, account_id)
			copy(wire[l + 16:l + pr.PORTAL_WRITE_PROOF_SIZE], nrc.PORTAL_TEST_KEY)
			copy(wire[l + pr.PORTAL_WRITE_PROOF_SIZE:], requester)
			req := sqlite_ticket_bench_request(wire[:l + pr.PORTAL_WRITE_PROOF_SIZE + len(requester)])
			req.actor, req.subject, req.portal_account_bot = actor, "service:nrc-tickets", true
			if warmup {
				endian.put_u64(wire[l + 8:], .Big, revision - 1)
				denied := sqlite_ticket_bench_call(store, &req); defer db.destroy_command_output(&denied)
				assert(denied.count == 1)
				msg, err := pr.parseErrorResponseMessage(denied.frames[0].payload)
				assert(
					err == nil &&
					msg.correlation_id == correlation &&
					msg.origin_opcode == .C_CreateAsset &&
					string(msg.error_msg) == "Portal account write denied",
				)
			}
			endian.put_u64(wire[l + 8:], .Big, revision)
			sample: ^SQLite_Ticket_Bench_Sample = nil if warmup || samples[step].elapsed >= SQLITE_TICKET_BENCH_SAMPLE_NS else &samples[step]
			output := sqlite_ticket_bench_call(store, &req, sample); defer db.destroy_command_output(&output)
			assert(output.count == 2)
			id: u64
			for frame, idx in output.frames[:output.count] {
				msg, err := pr.parseAssetCreatedMessage(frame.payload)
				assert(err == nil && msg.asset.asset_type == kind && msg.asset.parent_id == parent && string(msg.asset.owner) == actor)
				if idx == 0 {id = msg.asset.asset_id}
				assert(id > parent && msg.asset.asset_id == id && msg.correlation_id == (correlation if idx == 0 else 0))
				assert(frame.audience == (.Requester if idx == 0 else .Other_Subscribers))
			}
			sqlite_ticket_bench_check_asset(store, id, parent, kind, metadata, body, actor)
			if step == 0 {ticket = id} else {entry = id}
		}
		// Clean up through the staff delete command, outside both portal samples.
		wire: [64]byte
		l := pr.serializeDeleteAssetRequest(0, ticket, wire[:], correlation)
		assert(l > 2)
		req := sqlite_ticket_bench_request(wire[:l])
		output := sqlite_ticket_bench_call(store, &req); defer db.destroy_command_output(&output)
		assert(output.count == 3)
		msg, err := pr.parseAssetDeletedMessage(output.frames[2].payload)
		assert(err == nil && msg.asset_id == ticket && msg.correlation_id == correlation)
		sqlite_ticket_bench_check_asset(store, entry, ticket, .TicketEntry, "", "")
		sqlite_ticket_bench_check_asset(store, ticket, 0, .Ticket, "", "")
		sqlite_ticket_bench_clear_history(store)
	}
	sqlite_ticket_bench_print("portal_ticket_create", n, "WAL_FULL", samples[0])
	sqlite_ticket_bench_print("portal_reply_create", n, "WAL_FULL", samples[1])
}

sqlite_ticket_bench_clear_history :: proc(store: ^db.Store) {
	assert(db.begin(store) == sql.OK)
	assert(nrc.sqlite_chronicle_execute(store, "DELETE FROM history WHERE workspace=?1", SQLITE_TICKET_BENCH_WORKSPACE, {}) == sql.OK)
	assert(db.commit(store) == sql.OK)
}

sqlite_ticket_bench_check_asset :: proc(store: ^db.Store, id, parent: u64, kind: pr.AssetType, preview, body: string, owner := "alice") {
	workspace :: SQLITE_TICKET_BENCH_WORKSPACE
	arena: virtual.Arena
	assert(virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	asset, found, rc := nrc.sqlite_read_asset(store, workspace, "alice", id, true)
	assert(rc == sql.OK && found == (preview != ""))
	if found {
		assert(
			asset.asset_type == kind &&
			asset.parent_id == parent &&
			string(asset.owner) == owner &&
			string(asset.preview) == preview &&
			string(asset.payload) == body,
		)
	}
	query: cstring = "SELECT count(*) FROM ticket_metadata WHERE workspace=?1 AND asset_id=?2"
	if kind == .TicketEntry do query = "SELECT count(*) FROM ticket_entry_metadata WHERE workspace=?1 AND asset_id=?2"
	for statement in ([2]cstring{query, `SELECT count(*) FROM ticket_search_docs d JOIN ticket_trigrams f ON f.rowid=d.docid
 WHERE d.workspace=?1 AND d.asset_id=?2`}) {
		s, prepare_rc := nrc.sqlite_chronicle_statement(store, statement, workspace, {id})
		assert(prepare_rc == sql.OK); defer sql.finalize(s)
		assert(sql.step(s) == sql.ROW && sql.column_int64(s, 0) == (1 if found else 0))
	}
}
