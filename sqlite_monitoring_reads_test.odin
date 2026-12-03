package main

import "core:c"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import hgl "hegel"
import pr "protocol"
import sql "sqlite"
import db "workspace_db"

@(test)
test_hegel_sqlite_incident_pages :: proc(t: ^testing.T) {
	if !hgl.can_run() do return
	result, err := hgl.run(prop_sqlite_incident_pages, nil, {test_cases = 20})
	testing.expectf(t, err == nil, "incident page model: err=%v interesting=%v", err, result.interesting_test_cases)
}

prop_sqlite_incident_pages :: proc(tc: ^hgl.Test_Case, _: rawptr) -> hgl.Body_Result {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil do return hgl.interesting("incident arena")
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir, err := os.make_directory_temp("", "nrc-incident-model-*", context.allocator)
	if err != nil do return hgl.interesting("incident directory")
	defer os.remove_all(dir)
	store, rc := db.open(strings.clone_to_cstring(fmt.aprintf("%s/model.db", dir)), true)
	if rc != sql.OK do return hgl.interesting("incident database")
	defer db.close(&store)
	model: [24]struct {
		id:     u64,
		opened: i64,
		firing: bool,
		seen:   bool,
	}
	if db.begin(&store) != sql.OK do return hgl.interesting("begin incident fixture")
	for &row, i in model {
		id, e1 := hgl.draw_u64(tc, 0, max(u64))
		opened, e2 := hgl.draw_i64(tc, 1, 4)
		if e1 == .Stop_Test || e2 == .Stop_Test do return hgl.abort()
		if e1 != nil || e2 != nil do return hgl.interesting("draw incident model")
		row.id = (id & ~u64(255)) | u64(i + 1); row.opened = opened
		row.firing = i % 3 == 0
		preview, encode_err := json.marshal(
			Incident_Record {
				version = 1,
				title = "Disk",
				monitor_id = "1",
				instance_id = "1",
				status = row.firing ? "firing" : "recovered",
				opened_at = fmt.aprintf("%d", opened),
				closed_at = row.firing ? "" : "5",
			},
		)
		if encode_err != nil do return hgl.interesting("encode incident fixture")
		asset := pr.Asset {
			asset_id        = row.id,
			asset_type      = .Incident,
			created_at      = opened,
			updated_at      = i64(100 - i),
			preview         = preview,
			payload         = transmute([]byte)string("{}"),
			payload_raw_len = 2,
		}
		for workspace in ([2]string{"model", "foreign"}) {
			payload := workspace == "model" ? "{}" : `{"foreign":true}`
			asset.payload = transmute([]byte)payload; asset.payload_raw_len = u32(len(payload))
			if sqlite_put_asset(&store, workspace, &asset, true) != sql.OK do return hgl.interesting("insert incident model")
		}
	}
	if db.commit(&store) != sql.OK do return hgl.interesting("commit incident model")
	output := db.Command_Output {
		limit = 1024 * 1024,
	}
	defer db.destroy_command_output(&output)
	cursor := pr.ListIncidentsRequest{}
	consumed := 0
	for _ in 0 ..< len(model) + 1 {
		limit, e := hgl.draw_i64(tc, 1, 16)
		if e == .Stop_Test do return hgl.abort()
		if e != nil do return hgl.interesting("draw incident page size")
		cursor.limit = u8(limit)
		wire: [24]byte
		if pr.serializeListIncidentsRequest(cursor, wire[:]) != 24 do return hgl.interesting("encode model cursor")
		db.destroy_command_output(&output); output.limit = 1024 * 1024
		request := db.Request {
			operation = .Command,
			opcode    = .C_ListIncidents,
			workspace = "model",
			actor     = "viewer",
			body      = wire[2:],
		}
		if sqlite_execute_task_command(&store, &request, &output) != sql.OK || len(output.frames) != 1 do return hgl.interesting("execute incident model page")
		page: Incident_Page
		if json.unmarshal(output.frames[0].payload[6:], &page) != nil do return hgl.interesting("decode incident model page")
		expected_count := min(int(limit), len(model) - consumed)
		if len(page.rows) != expected_count || page.has_more != (consumed + expected_count < len(model)) do return hgl.interesting("incident page bounds or exhaustion")
		for row in page.rows {
			if row.payload != "{}" do return hgl.interesting("incident contents from wrong workspace")
			best := -1
			for candidate, i in model {
				if candidate.seen do continue
				if best < 0 ||
				   candidate.firing && !model[best].firing ||
				   candidate.firing == model[best].firing &&
					   (candidate.opened > model[best].opened || candidate.opened == model[best].opened && candidate.id > model[best].id) {
					best = i
				}
			}
			if best < 0 || row.id != fmt.aprintf("%d", model[best].id) do return hgl.interesting("incident order, duplicates or workspace leakage")
			model[best].seen = true; consumed += 1
			cursor.cursor_opened_at = model[best].opened; cursor.cursor_id = model[best].id
			cursor.cursor_priority = model[best].firing ? 1 : 0
		}
		if page.cursor_priority != cursor.cursor_priority || page.cursor_id != fmt.aprintf("%d", cursor.cursor_id) || page.cursor_opened_at != fmt.aprintf("%d", cursor.cursor_opened_at) do return hgl.interesting("incident cursor progress")
		if len(page.rows) == 0 do return consumed == len(model) ? hgl.valid() : hgl.interesting("incident rows lost")
	}
	return hgl.interesting("incident pagination did not terminate")
}

@(test)
test_sqlite_incident_history_pages :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir, err := os.make_directory_temp("", "nrc-incidents-*", context.allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(dir)
	store, rc := db.open(strings.clone_to_cstring(fmt.aprintf("%s/model.db", dir)), true)
	if !testing.expect_value(t, rc, sql.OK) do return
	defer db.close(&store)
	output := db.Command_Output {
		limit = 1024 * 1024,
	}
	defer db.destroy_command_output(&output)
	put :: proc(store: ^db.Store, id: u64, opened, updated: i64, workspace := "w", payload := `{"instance":"disk"}`, firing := false) -> c.int {
		record := Incident_Record {
			version     = 1,
			title       = "Disk",
			monitor_id  = "1",
			instance_id = "1",
			status      = firing ? "firing" : "recovered",
			opened_at   = fmt.aprintf("%d", opened),
			closed_at   = firing ? "" : fmt.aprintf("%d", opened + 1),
		}
		preview, err := json.marshal(record); if err != nil do return sql.ERROR
		asset := pr.Asset {
			asset_id        = id,
			asset_type      = .Incident,
			created_at      = opened,
			updated_at      = updated,
			preview         = preview,
			payload         = transmute([]byte)payload,
			payload_raw_len = u32(len(payload)),
		}
		return sqlite_put_asset(store, workspace, &asset, true)
	}
	testing.expect_value(t, db.begin(&store), sql.OK)
	for fixture in ([?]struct {
			id:              u64,
			opened, updated: i64,
		}{{2, 300, 1}, {7, 100, 999}, {0x8000000000000001, 300, 2}, {max(u64), 300, 4}, {9, 200, 8}, {10, 50, 1000}}) {
		testing.expect_value(t, put(&store, fixture.id, fixture.opened, fixture.updated), sql.OK)
	}
	testing.expect_value(t, put(&store, 1, 900, 900, "foreign"), sql.OK)
	testing.expect_value(t, db.commit(&store), sql.OK)
	query :: proc(
		store: ^db.Store,
		output: ^db.Command_Output,
		opened: i64 = 0,
		id: u64 = 0,
		workspace := "w",
		limit: u8 = 2,
		priority: u8 = 0,
	) -> (
		Incident_Page,
		c.int,
	) {
		db.destroy_command_output(output); output.limit = 1024 * 1024
		wire: [22]byte
		endian.put_u32(wire[:], .Big, 123)
		endian.put_i64(wire[4:], .Big, opened)
		endian.put_u64(wire[12:], .Big, id); wire[20] = limit
		wire[21] = priority
		request := db.Request {
			operation = .Command,
			opcode    = .C_ListIncidents,
			workspace = workspace,
			actor     = "viewer",
			body      = wire[:],
		}
		if !db.read_eligible(request) do return {}, sql.MISUSE
		rc := sqlite_execute_task_command(store, &request, output)
		if rc != sql.OK do return {}, rc
		if len(output.frames) != 1 do return {}, sql.CORRUPT
		frame := output.frames[0].payload
		correlation, _ := endian.get_u32(frame[2:], .Big)
		if pr.get_opcode(frame) != .S_IncidentPage || correlation != 123 do return {}, sql.CORRUPT
		page: Incident_Page
		if json.unmarshal(frame[6:], &page) != nil do return {}, sql.CORRUPT
		return page, sql.OK
	}
	first, first_rc := query(&store, &output)
	if !testing.expect(t, first_rc == sql.OK && len(first.rows) == 2 && first.has_more) do return
	testing.expect(t, first.rows[0].id == "18446744073709551615" && first.rows[1].id == "9223372036854775809")
	testing.expect(t, first.cursor_opened_at == "300" && first.cursor_id == "9223372036854775809")
	testing.expect_value(t, first.rows[0].payload, `{"instance":"disk"}`)
	// A deleted cursor is still a valid boundary. Newer arrivals and human
	// actions on older incidents must not shift the continuation order.
	testing.expect_value(t, db.begin(&store), sql.OK)
	testing.expect_value(t, sql.exec(store.db, "DELETE FROM assets WHERE workspace=x'77' AND id=x'8000000000000001'", nil, nil, nil), sql.OK)
	testing.expect_value(t, put(&store, 11, 400, 400), sql.OK)
	wire: [64]byte
	n := pr.serializeActOnIncidentRequest({incident_id = 2, revision = 1, action = 0}, wire[:])
	request := db.Request {
		opcode    = .C_ActOnIncident,
		workspace = "w",
		actor     = "alice",
		subject   = "alice",
		timestamp = 2000,
		body      = wire[2:n],
	}
	testing.expect_value(t, sqlite_execute_task_command(&store, &request, &output), sql.OK)
	testing.expect_value(t, db.commit(&store), sql.OK)
	second, second_rc := query(&store, &output, 300, 0x8000000000000001)
	if !testing.expect(t, second_rc == sql.OK && len(second.rows) == 2 && second.has_more) do return
	testing.expect(t, second.rows[0].id == "2" && second.rows[1].id == "9")
	record: Incident_Record
	testing.expect(t, json.unmarshal(transmute([]byte)second.rows[0].preview, &record) == nil && record.acknowledged_by == "alice")
	third, third_rc := query(&store, &output, 200, 9)
	if !testing.expect(t, third_rc == sql.OK && len(third.rows) == 2 && !third.has_more) do return
	testing.expect(t, third.rows[0].id == "7" && third.rows[1].id == "10")
	empty, empty_rc := query(&store, &output, 50, 10)
	testing.expect(t, empty_rc == sql.OK && len(empty.rows) == 0 && !empty.has_more)
	missing, missing_rc := query(&store, &output, workspace = "missing")
	testing.expect(t, missing_rc == sql.OK && len(missing.rows) == 0 && !missing.has_more)
	fresh, fresh_rc := query(&store, &output)
	testing.expect(t, fresh_rc == sql.OK && len(fresh.rows) == 2 && fresh.rows[0].id == "11")
	// Canonical 4 KiB identities can expand again when JSON-encoded into a page.
	// The byte budget must retry the first non-fitting row, not skip it.
	identity := fmt.aprintf("%s%s%s", `{"instance":"`, strings.repeat(`\\`, 2000), `"}`)
	testing.expect_value(t, db.begin(&store), sql.OK)
	for id in 1 ..< 19 do testing.expect_value(t, put(&store, u64(id), i64(id), i64(id), "large", identity), sql.OK)
	testing.expect_value(t, db.commit(&store), sql.OK)
	large, large_rc := query(&store, &output, workspace = "large", limit = 16)
	if !testing.expect(t, large_rc == sql.OK && len(large.rows) > 0 && len(large.rows) < 16 && large.has_more) do return
	testing.expect(t, len(output.frames[0].payload) <= 120000)
	first_count := len(large.rows)
	for row, i in large.rows {
		testing.expect_value(t, row.id, fmt.aprintf("%d", 18 - i))
		testing.expect_value(t, row.payload, identity)
	}
	opened, _ := strconv.parse_i64(large.cursor_opened_at, 10)
	id, _ := strconv.parse_u64(large.cursor_id, 10)
	last, last_rc := query(&store, &output, opened, id, "large", 16)
	if !testing.expect(t, last_rc == sql.OK && !last.has_more && len(last.rows) == 18 - first_count) do return
	testing.expect(t, len(output.frames[0].payload) <= 120000)
	for row, i in last.rows {
		testing.expect_value(t, row.id, fmt.aprintf("%d", 18 - first_count - i))
		testing.expect_value(t, row.payload, identity)
	}
	// Saved priority is a boundary even if the firing cursor vanishes or recovers.
	testing.expect_value(t, db.begin(&store), sql.OK)
	testing.expect_value(t, put(&store, 2, 10, 1, "moving", firing = true), sql.OK)
	testing.expect_value(t, put(&store, 3, 5, 1, "moving", firing = true), sql.OK)
	testing.expect_value(t, put(&store, 9, 30, 1, "moving"), sql.OK)
	testing.expect_value(t, db.commit(&store), sql.OK)
	moving, moving_rc := query(&store, &output, workspace = "moving", limit = 1)
	if !testing.expect(t, moving_rc == sql.OK && len(moving.rows) == 1 && moving.rows[0].id == "2" && moving.cursor_priority == 1) do return
	testing.expect_value(t, sql.exec(store.db, "DELETE FROM assets WHERE workspace=CAST('moving' AS BLOB) AND id=x'0000000000000002'", nil, nil, nil), sql.OK)
	moving, moving_rc = query(&store, &output, 10, 2, "moving", 1, 1)
	if !testing.expect(t, moving_rc == sql.OK && len(moving.rows) == 1 && moving.rows[0].id == "3" && moving.cursor_priority == 1) do return
	testing.expect_value(t, db.begin(&store), sql.OK)
	testing.expect_value(
		t,
		sql.exec(
			store.db,
			"UPDATE assets SET preview=CAST(json_set(CAST(preview AS TEXT),'$.status','recovered','$.closed_at','6') AS BLOB) WHERE workspace=CAST('moving' AS BLOB) AND id=x'0000000000000003'",
			nil,
			nil,
			nil,
		),
		sql.OK,
	)
	testing.expect_value(t, db.commit(&store), sql.OK)
	moving, moving_rc = query(&store, &output, 5, 3, "moving", 2, 1)
	testing.expect(t, moving_rc == sql.OK && len(moving.rows) == 2 && !moving.has_more && moving.cursor_priority == 0)
	if len(moving.rows) == 2 do testing.expect(t, moving.rows[0].id == "9" && moving.rows[1].id == "3")
}

@(test)
test_sqlite_monitor_status_reads :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir, err := os.make_directory_temp("", "nrc-status-*", context.allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(dir)
	path := strings.clone_to_cstring(fmt.aprintf("%s/model.db", dir))
	store, rc := db.open(path, true)
	if !testing.expect_value(t, rc, sql.OK) do return
	defer db.close(&store)
	reader, reader_rc := db.open(path, read_only = true)
	if !testing.expect_value(t, reader_rc, sql.OK) do return
	defer testing.expect_value(t, db.close(&reader), sql.OK)
	output := db.Command_Output {
		limit = 1024 * 1024,
	}; defer db.destroy_command_output(&output)
	execute :: proc(store: ^db.Store, output: ^db.Command_Output, wire: []byte, at: i64, actor := "alice", workspace := "w", output_limit := 1024 * 1024) -> c.int {
		db.destroy_command_output(output); output.limit = output_limit
		r := db.Request {
			opcode    = pr.get_opcode(wire),
			workspace = workspace,
			actor     = actor,
			subject   = actor,
			timestamp = at,
			body      = wire[2:],
		}
		if rc := db.begin(store); rc != sql.OK do return rc
		rc := sqlite_execute_task_command(store, &r, output)
		if rc != sql.OK {db.rollback(store); return rc}
		return db.commit(store)
	}
	base := nrc_time_unix_nanos() - 15_000_000_000
	wire: [pr.MAX_PROTOCOL_PAYLOAD_SIZE]byte
	for id in 1 ..< 10 {
		preview, preview_err := json.marshal(
			Monitor_Config {
				version = 1,
				name = fmt.aprintf("Monitor %d", id),
				evaluator = "checker",
				enabled = id != 6,
				interval_ns = 1_000_000_000,
				failures = 2,
				recoveries = 2,
				missing = 3,
			},
		)
		if !testing.expect(t, preview_err == nil) do return
		payload := transmute([]byte)string(`{"kind":"tcp"}`)
		n := pr.serializeCreateAssetRequest({asset_type = .Monitor, preview = preview, payload = payload, payload_raw_len = u32(len(payload))}, wire[:])
		if !testing.expect_value(t, execute(&store, &output, wire[:n], base), sql.OK) do return
		if !testing.expect_value(t, pr.get_opcode(output.frames[0].payload), .S_AssetCreated) do return
	}
	large := strings.repeat("\x01", 4090)
	rows: [20]pr.Monitor_Observation
	for &row, i in rows do row = {fmt.aprintf("%s%02d", large, i), 0, 42.25}
	for id in ([6]u64{1, 2, 3, 4, 7, 8}) {
		observations := rows[:1]
		if id != 1 do rows[0].identity = "disk"
		rows[0].condition = 0
		if id == 1 do observations = rows[:]
		if id == 2 || id == 3 do rows[0].condition = 1
		if id == 7 do rows[0].condition = 2
		if id == 4 do observations = nil
		run := pr.ApplyMonitorRunRequest {
			monitor_id   = id,
			revision     = base,
			sequence     = 1,
			failed       = id == 4,
			observations = observations,
		}
		n := pr.serializeApplyMonitorRunRequest(run, wire[:])
		if !testing.expect_value(t, execute(&store, &output, wire[:n], id == 8 ? base : base + 3_000_000_000, "checker"), sql.OK) do return
		if id == 2 {
			run.sequence = 2
			n = pr.serializeApplyMonitorRunRequest(run, wire[:])
			if !testing.expect_value(t, execute(&store, &output, wire[:n], base + 3_000_000_001, "checker"), sql.OK) do return
		}
	}
	// Manual controls preserve the run/config fence while changing visibility.
	n := pr.serializeControlMonitorInstanceRequest({monitor_id = 1, instance_id = 1, revision = base, action = 0}, wire[:])
	if !testing.expect_value(t, execute(&store, &output, wire[:n], base + 3_000_000_002), sql.OK) do return
	n = pr.serializeControlMonitorInstanceRequest({monitor_id = 1, instance_id = 2, revision = base + 3_000_000_002, action = 2}, wire[:])
	if !testing.expect_value(t, execute(&store, &output, wire[:n], base + 3_000_000_003), sql.OK) do return
	n = pr.serializeActOnIncidentRequest({incident_id = 10, revision = base + 3_000_000_001, action = 0}, wire[:])
	if !testing.expect_value(t, execute(&store, &output, wire[:n], base + 3_000_000_004), sql.OK) do return
	n = pr.serializeActOnIncidentRequest({incident_id = 10, revision = base + 3_000_000_004, action = 1, assignee = "bob"}, wire[:])
	if !testing.expect_value(t, execute(&store, &output, wire[:n], base + 3_000_000_005), sql.OK) do return
	query :: proc(
		store: ^db.Store,
		output: ^db.Command_Output,
		monitor: u64,
		at: i64,
		limit: u8,
		cursor: u64 = 0,
		rank: u8 = 0,
		retired := false,
		workspace := "w",
		search := "",
		state_filter: u8 = 0,
		output_limit := 1024 * 1024,
	) -> (
		Monitor_Status_Page,
		c.int,
	) {
		body: [290]byte
		endian.put_u16(body[:], .Big, u16(pr.Opcode.C_QueryMonitorStatus))
		endian.put_u32(body[2:], .Big, 123)
		endian.put_u64(body[6:], .Big, monitor)
		endian.put_u64(body[14:], .Big, cursor)
		body[22] = rank; endian.put_i64(body[23:], .Big, at); body[31] = limit; body[32] = retired ? 1 : 0
		n := 33
		if search != "" || state_filter != 0 {
			body[33] = state_filter
			copy(body[34:], transmute([]byte)search)
			n = 34 + len(search)
		}
		rc := execute(store, output, body[:n], at, "viewer", workspace, output_limit)
		if rc != sql.OK do return {}, rc
		page: Monitor_Status_Page
		if len(output.frames) != 1 do return {}, sql.CORRUPT
		frame := output.frames[0].payload
		correlation, _ := endian.get_u32(frame[2:], .Big)
		if pr.get_opcode(frame) != .S_MonitorStatusPage || correlation != 123 || len(frame) > pr.MAX_PROTOCOL_PAYLOAD_SIZE do return {}, sql.CORRUPT
		if json.unmarshal(frame[6:], &page) != nil do return {}, sql.CORRUPT
		return page, sql.OK
	}
	at := base + 4_000_000_000
	page, status := query(&reader, &output, 0, at, 16)
	if !testing.expect_value(t, status, sql.OK) do return
	if !testing.expect_value(t, len(page.rows), 9) do return
	expected := [9]string{"2", "3", "4", "8", "5", "9", "7", "1", "6"}
	for row, i in page.rows do testing.expect_value(t, row.id, expected[i])
	testing.expect_value(t, page.rows[0].status, "firing")
	testing.expect_value(t, page.rows[2].status, "error") // Failed run with zero instances.
	testing.expect_value(t, page.rows[3].status, "no_data") // No maintenance needed for stale display.
	testing.expect_value(t, page.rows[7].counts, ([9]u64{6 = 18, 7 = 1, 8 = 1}))
	// Simulate the migration queue for a disabled monitor that will not run.
	if !testing.expect_value(t, db.begin(&store), sql.OK) do return
	queue_disabled :: `DELETE FROM monitor_rank_intervals WHERE id=x'0000000000000006';
 INSERT INTO monitor_rank_backfill SELECT workspace,id FROM assets WHERE id=x'0000000000000006'`
	if !testing.expect_value(t, sql.exec(store.db, queue_disabled, nil, nil, nil), sql.OK) do return
	if !testing.expect_value(t, db.commit(&store), sql.OK) do return
	fallback, fallback_rc := query(&reader, &output, 0, at, 16)
	if !testing.expect_value(t, fallback_rc, sql.OK) do return
	if !testing.expect_value(t, len(fallback.rows), len(page.rows)) do return
	for row, i in fallback.rows do testing.expect_value(t, row, page.rows[i])
	maintenance_output := db.Command_Output{limit = 1024 * 1024}
	defer db.destroy_command_output(&maintenance_output)
	maintenance_request := db.Request{operation = .Monitor_Maintenance, timestamp = at}
	if !testing.expect_value(t, db.begin(&store), sql.OK) do return
	if !testing.expect_value(t, sqlite_execute_task_command(&store, &maintenance_request, &maintenance_output), sql.OK) do return
	if !testing.expect_value(t, db.commit(&store), sql.OK) do return
	pending: ^sql.Statement
	if !testing.expect_value(t, sql.prepare_v2(store.db, "SELECT 1 FROM monitor_rank_backfill", -1, &pending, nil), sql.OK) do return
	testing.expect_value(t, sql.step(pending), sql.DONE)
	sql.finalize(pending)
	rebuilt, rebuilt_rc := query(&store, &output, 0, at, 16)
	if !testing.expect_value(t, rebuilt_rc, sql.OK) do return
	if !testing.expect_value(t, len(rebuilt.rows), len(page.rows)) do return
	for row, i in rebuilt.rows do testing.expect_value(t, row, page.rows[i])
	before, before_rc := query(&store, &output, 8, base + 2_999_999_999, 16)
	after, after_rc := query(&store, &output, 8, base + 3_000_000_000, 16)
	testing.expect(t, before_rc == sql.OK && after_rc == sql.OK && before.rows[0].status == "healthy" && after.rows[0].status == "no_data")
	first, first_rc := query(&reader, &output, 0, at, 1)
	if !testing.expect_value(t, first_rc, sql.OK) do return
	last_id, _ := strconv.parse_u64(first.cursor_id)
	stmt := reader.monitor_rank_pages[0]
	if !testing.expect(t, stmt != nil && first.has_more) do return
	// A one-row page stops at the lookahead row before frame allocation fails.
	_, failed_rc := query(&reader, &output, 0, at, 1, output_limit = 1)
	if !testing.expect_value(t, failed_rc, sql.TOOBIG) do return
	testing.expect_value(t, output.count, 0)
	second, second_rc := query(&reader, &output, 0, at, 1, last_id, first.cursor_rank)
	if !testing.expect_value(t, second_rc, sql.OK) do return
	testing.expect(t, len(second.rows) == 1 && second.rows[0].id == "3")
	testing.expect_value(t, reader.monitor_rank_pages[0], stmt)
	// Poison the later rank's search expression to detect any scan after the
	// two firing monitors have filled the page and its lookahead.
	poison :: `UPDATE assets SET preview=CAST('!' || CAST(preview AS TEXT) AS BLOB)
 WHERE workspace=x'77' AND id=x'0000000000000004'`
	restore :: `UPDATE assets SET preview=CAST(substr(CAST(preview AS TEXT),2) AS BLOB)
 WHERE workspace=x'77' AND id=x'0000000000000004'`
	if !testing.expect_value(t, sql.exec(store.db, poison, nil, nil, nil), sql.OK) do return
	filled, filled_rc := query(&reader, &output, 0, at, 1, search = "Monitor")
	if !testing.expect(t, filled_rc == sql.OK && len(filled.rows) == 1 && filled.rows[0] == page.rows[0] && filled.has_more) do return
	// Two visible rows are not enough: lookahead must still visit the later rank.
	_, scan_rc := query(&reader, &output, 0, at, 2, search = "Monitor")
	if !testing.expect_value(t, scan_rc, sql.ERROR) do return
	if !testing.expect_value(t, sql.exec(store.db, restore, nil, nil, nil), sql.OK) do return
	mixed, mixed_rc := query(&reader, &output, 0, at, 3, search = "Monitor")
	if !testing.expect(t, mixed_rc == sql.OK && len(mixed.rows) == 3 && mixed.has_more) do return
	for row, i in mixed.rows do testing.expect_value(t, row, page.rows[i])
	testing.expect(t, mixed.cursor_id == "4" && mixed.cursor_rank == 2)
	testing.expect_value(t, reader.monitor_rank_pages[0], stmt)
	// Match outside the unfiltered first page, then paginate only filtered rows.
	matched, matched_rc := query(&store, &output, 0, at, 1, search = "mONItor 1")
	testing.expect(t, matched_rc == sql.OK && len(matched.rows) == 1 && matched.rows[0].id == "1" && !matched.has_more)
	matched, matched_rc = query(&store, &output, 0, at, 1, search = "#6", state_filter = 3)
	testing.expect(t, matched_rc == sql.OK && len(matched.rows) == 1 && matched.rows[0].id == "6")
	matched, matched_rc = query(&reader, &output, 0, at, 1, search = "#6", state_filter = 2)
	testing.expect(t, matched_rc == sql.OK && len(matched.rows) == 0)
	matched, matched_rc = query(&reader, &output, 0, at, 1, state_filter = 2)
	testing.expect(t, matched_rc == sql.OK && len(matched.rows) == 1 && matched.rows[0].id == "1" && !matched.has_more)
	matched, matched_rc = query(&store, &output, 0, at, 1, search = "Monitor", state_filter = 1)
	testing.expect(t, matched_rc == sql.OK && matched.rows[0].id == "2" && matched.has_more)
	matched, matched_rc = query(&store, &output, 0, at, 1, 2, 0, search = "Monitor", state_filter = 1)
	testing.expect(t, matched_rc == sql.OK && matched.rows[0].id == "3")
	for search in ([]string{"%", "_", "' OR 1=1 --"}) {
		matched, matched_rc = query(&store, &output, 0, at, 16, search = search)
		testing.expect(t, matched_rc == sql.OK && len(matched.rows) == 0)
	}
	// Escaped 4KiB identities hit the byte cap before the requested row cap.
	seen := make(map[string]bool)
	cursor: u64; rank: u8
	for _ in 0 ..< 25 {
		part, part_rc := query(&store, &output, 1, at, 16, cursor, rank)
		if !testing.expect_value(t, part_rc, sql.OK) do return
		testing.expect_value(t, part.config_revision, fmt.aprintf("%d", base + 3_000_000_003))
		if !testing.expect(t, len(part.rows) > 0 && len(part.rows) < 16) do return
		for row in part.rows {
			testing.expect(t, !seen[row.id] && row.id != "2")
			seen[row.id] = true
			value, present := row.value.(f64)
			testing.expect(t, present && value == 42.25)
		}
		if !part.has_more do break
		cursor, _ = strconv.parse_u64(part.cursor_id); rank = part.cursor_rank
	}
	testing.expect_value(t, len(seen), 19)
	retired, retired_rc := query(&store, &output, 1, at, 16, 1, 7, true)
	testing.expect_value(t, retired_rc, sql.OK)
	testing.expect(t, len(retired.rows) == 1 && retired.rows[0].id == "2" && retired.rows[0].status == "retired")
	incident, incident_rc := query(&store, &output, 2, at, 16)
	testing.expect_value(t, incident_rc, sql.OK)
	testing.expect(t, len(incident.rows) == 1 && incident.rows[0].incident_open && incident.rows[0].incident_id == "10")
	testing.expect(
		t,
		incident.rows[0].acknowledged_by == "alice" &&
		incident.rows[0].assigned_to == "bob" &&
		incident.rows[0].acknowledged_at == fmt.aprintf("%d", base + 3_000_000_004),
	)
	other, other_rc := query(&store, &output, 0, at, 16, workspace = "other")
	testing.expect(t, other_rc == sql.OK && len(other.rows) == 0)
	_, denied := query(&store, &output, 1, at, 16, workspace = "other")
	testing.expect_value(t, denied, sql.CONSTRAINT)
	_, future := query(&store, &output, 0, nrc_time_unix_nanos() + 60_000_000_000, 16)
	testing.expect_value(t, future, sql.CONSTRAINT)
	// Resume does not make the retained measurement current.
	n = pr.serializeControlMonitorInstanceRequest({monitor_id = 1, instance_id = 1, revision = base + 3_000_000_003, action = 1}, wire[:])
	if !testing.expect_value(t, execute(&store, &output, wire[:n], base + 3_000_000_006), sql.OK) do return
	resumed, resumed_rc := query(&store, &output, 1, at, 1)
	testing.expect(t, resumed_rc == sql.OK && resumed.rows[0].id == "1" && resumed.rows[0].status == "unknown")
	db.destroy_command_output(&output); output.limit = 1024 * 1024
	pre_maintenance := db.Request {
		operation = .Monitor_Maintenance,
		timestamp = base + 7_000_000_000,
	}
	if !testing.expect_value(t, db.begin(&store), sql.OK) do return
	if !testing.expect_value(t, sqlite_execute_task_command(&store, &pre_maintenance, &output), sql.OK) do return
	if !testing.expect_value(t, db.commit(&store), sql.OK) do return
	resumed, resumed_rc = query(&store, &output, 1, at, 1)
	testing.expect(t, resumed_rc == sql.OK && resumed.rows[0].id == "1" && resumed.rows[0].status == "unknown")
	rows[0] = {fmt.aprintf("%s00", large), 0, 43}
	n = pr.serializeApplyMonitorRunRequest({monitor_id = 1, revision = base + 3_000_000_006, sequence = 2, observations = rows[:]}, wire[:])
	if !testing.expect_value(t, execute(&store, &output, wire[:n], base + 8_000_000_000, "checker"), sql.OK) do return
	at = base + 8_000_000_000
	current, current_rc := query(&store, &output, 1, at, 1)
	testing.expect(t, current_rc == sql.OK && current.rows[0].id == "1" && current.rows[0].status == "healthy")
	// Maintenance after the fixed page time must not move remaining healthy
	// rows behind a healthy cursor solely through materialized staleness.
	db.destroy_command_output(&output); output.limit = 1024 * 1024
	maintenance := db.Request {
		operation = .Monitor_Maintenance,
		timestamp = base + 12_000_000_000,
	}
	if !testing.expect_value(t, db.begin(&store), sql.OK) do return
	if !testing.expect_value(t, sqlite_execute_task_command(&store, &maintenance, &output), sql.OK) do return
	if !testing.expect_value(t, db.commit(&store), sql.OK) do return
	continued, continued_rc := query(&store, &output, 1, at, 1, 1, 6)
	testing.expect(t, continued_rc == sql.OK && len(continued.rows) == 1 && continued.rows[0].id == "2" && continued.rows[0].status == "healthy")

	// The Attention read seeks only open episodes, keeps acknowledged incidents
	// visible across actors, and pages by stable instance ID rather than updates.
	query_open :: proc(store: ^db.Store, output: ^db.Command_Output, cursor: u64 = 0, workspace := "w") -> (Open_Incident_Page, c.int) {
		wire: [15]byte
		endian.put_u16(wire[:], .Big, u16(pr.Opcode.C_ListOpenIncidents))
		endian.put_u32(wire[2:], .Big, 456)
		endian.put_u64(wire[6:], .Big, cursor); wire[14] = 1
		rc := execute(store, output, wire[:], 1, "reader", workspace)
		if rc != sql.OK do return {}, rc
		if len(output.frames) != 1 do return {}, sql.CORRUPT
		frame := output.frames[0].payload
		correlation, _ := endian.get_u32(frame[2:], .Big)
		if pr.get_opcode(frame) != .S_OpenIncidentPage || correlation != 456 do return {}, sql.CORRUPT
		page: Open_Incident_Page
		if json.unmarshal(frame[6:], &page) != nil do return {}, sql.CORRUPT
		return page, sql.OK
	}
	new_rows := [3]pr.Monitor_Observation{{"disk", 1, 99}, {"diskB", 1, 98}, {"diskC", 1, 97}}
	for sequence in 3 ..< 5 {
		n = pr.serializeApplyMonitorRunRequest({monitor_id = 2, revision = base, sequence = u64(sequence), observations = new_rows[:]}, wire[:])
		if !testing.expect_value(t, execute(&store, &output, wire[:n], base + 12_000_000_000 + i64(sequence), "checker"), sql.OK) do return
	}
	open_seen := make(map[string]bool)
	open_cursor: u64
	for i in 0 ..< 3 {
		page, open_rc := query_open(&store, &output, open_cursor)
		if !testing.expect(t, open_rc == sql.OK && page.version == 1 && len(page.rows) == 1 && page.has_more == (i < 2)) do return
		testing.expect(t, !open_seen[page.rows[0].id]); open_seen[page.rows[0].id] = true
		record: Incident_Record
		if !testing.expect(t, json.unmarshal(transmute([]byte)page.rows[0].preview, &record) == nil && record.status == "firing") do return
		if i == 0 do testing.expect(t, page.rows[0].id == "10" && record.acknowledged_by == "alice" && record.assigned_to == "bob")
		next, valid := strconv.parse_u64(page.cursor_id)
		if !testing.expect(t, valid && next > open_cursor) do return
		open_cursor = next
	}
	empty, empty_rc := query_open(&store, &output, workspace = "other")
	testing.expect(t, empty_rc == sql.OK && len(empty.rows) == 0 && !empty.has_more)
	for &row in new_rows do row.condition = 0
	for sequence in 5 ..< 7 {
		n = pr.serializeApplyMonitorRunRequest({monitor_id = 2, revision = base, sequence = u64(sequence), observations = new_rows[:]}, wire[:])
		if !testing.expect_value(t, execute(&store, &output, wire[:n], base + 12_000_000_000 + i64(sequence), "checker"), sql.OK) do return
	}
	empty, empty_rc = query_open(&store, &output)
	testing.expect(t, empty_rc == sql.OK && len(empty.rows) == 0 && !empty.has_more, "closed incident assets remain history, not Attention rows")
}
