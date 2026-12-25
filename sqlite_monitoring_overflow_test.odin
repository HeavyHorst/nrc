package main

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import pr "protocol"
import sql "sqlite"
import db "workspace_db"

@(test)
test_sqlite_monitor_overflow_and_resync :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "nrc-overflow-*", context.allocator)
	if !testing.expect(t, err == nil) do return
	defer {os.remove_all(dir); delete(dir)}
	name := fmt.aprintf("%s/db", dir); defer delete(name)
	path := strings.clone_to_cstring(name); defer delete(path)
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
	defer virtual.arena_destroy(&arena)
	store, rc := db.open(path, true)
	if !testing.expect_value(t, rc, sql.OK) do return
	defer db.close(&store)
	context.allocator = virtual.arena_allocator(&arena)
	output := db.Command_Output {
		limit = 1024 * 1024,
	}; defer db.destroy_command_output(&output)
	execute :: proc(store: ^db.Store, output: ^db.Command_Output, frame: []byte, at: i64) -> c.int {
		r := db.Request {
			opcode    = pr.get_opcode(frame),
			workspace = "w",
			actor     = "checker",
			subject   = "worker",
			timestamp = at,
			body      = frame[2:],
		}
		db.destroy_command_output(output); output.limit = 1024 * 1024
		if e := db.begin(store); e != sql.OK do return e
		e := sqlite_execute_command(store, &r, output)
		if e != sql.OK {db.rollback(store); return e}
		return db.commit(store)
	}
	preview := `{"version":1,"name":"Disk","evaluator":"checker","enabled":true,"interval_ns":60,"timeout_ns":10,"failures":1,"recoveries":1,"missing":3,"webhooks":["ops-v1"]}`
	payload := `{"kind":"tcp"}`
	wire: [4096]byte
	n := pr.serializeCreateAssetRequest(
		{asset_type = .Monitor, preview = transmute([]byte)preview, payload = transmute([]byte)payload, payload_raw_len = u32(len(payload))},
		wire[:],
	)
	testing.expect_value(t, execute(&store, &output, wire[:n], 100), sql.OK)
	rows := [1]pr.Monitor_Observation{{"disk", 1, 7}}
	run := pr.ApplyMonitorRunRequest {
		monitor_id   = 1,
		revision     = 100,
		sequence     = 1,
		observations = rows[:],
	}
	n = pr.serializeApplyMonitorRunRequest(run, wire[:])
	testing.expect_value(t, execute(&store, &output, wire[:n], 101), sql.OK)
	original, present, head_rc := db.monitor_delivery_head(&store, "w", 1, 1, "ops-v1")
	if !testing.expect(t, head_rc == sql.OK && present && len(original.body) > 0) do return
	// Saturate the webhook budget without evicting the original firing.
	fill_queue :: proc(store: ^db.Store) -> c.int {
		return sql.exec(
			store.db,
			`WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<10000)
 INSERT INTO monitor_deliveries(workspace,monitor_id,stream,route,id,body,created_at,available_at)
 SELECT x'77',x'0000000000000001',1,x'62757379',CAST(printf('%08d',i) AS BLOB),x'31',1,1 FROM n
 LIMIT 10000 - (SELECT count(*) FROM monitor_deliveries WHERE stream=1);`,
			nil,
			nil,
			nil,
		)
	}
	testing.expect_value(t, fill_queue(&store), sql.OK)
	for sequence in u64(2) ..= 3 {
		rows[0].condition = sequence == 2 ? 0 : 1
		run.sequence = sequence; n = pr.serializeApplyMonitorRunRequest(run, wire[:])
		testing.expect_value(t, execute(&store, &output, wire[:n], 100 + i64(sequence)), sql.OK)
		testing.expect_value(t, execute(&store, &output, wire[:n], 900), sql.OK) // Retry must not count a loss twice.
	}
	instance, found, instance_rc := db.get_monitor_instance(&store, "w", 1, "disk")
	testing.expect(t, instance_rc == sql.OK && found && instance.state.incident_open && instance.state.episode == 2)
	webhook_loss, webhook_rc := db.monitor_delivery_loss(&store, "w", 1, 1, "ops-v1")
	testing.expect(t, webhook_rc == sql.OK && webhook_loss.lost == 2 && webhook_loss.first_at == 102 && webhook_loss.last_at == 103)
	Trace :: [dynamic][6]i64
	trace: Trace
	// Event 0 observes actual queue occupancy and loss after the overflowing runs.
	observe_full :: proc(t: ^testing.T, store: ^db.Store, trace: ^Trace) {
		testing.expect_value(t, db.begin(store), sql.OK)
		fits, capacity_rc := db.monitor_delivery_capacity(store, "w", 1, 1, 1)
		testing.expect(t, capacity_rc == sql.OK && !fits)
		s: ^sql.Statement
		if !testing.expect_value(t, sql.prepare_v2(store.db, "SELECT count(*) FROM monitor_deliveries WHERE stream=1", -1, &s, nil), sql.OK) do return
		defer sql.finalize(s)
		if !testing.expect_value(t, sql.step(s), sql.ROW) do return
		entries := sql.column_int64(s, 0)
		testing.expect_value(t, entries, 10000)
		loss, rc := db.monitor_delivery_loss(store, "w", 1, 1, "ops-v1")
		testing.expect_value(t, rc, sql.OK)
		append(trace, [6]i64{0, entries, 0, loss.lost, 0, 0})
		testing.expect_value(t, db.commit(store), sql.OK)
	}
	observe_full(t, &store, &trace)
	// Manual lifecycle actions also succeed despite the backlog.
	control := pr.ControlMonitorInstanceRequest {
		monitor_id  = 1,
		revision    = 100,
		instance_id = instance.id,
		action      = 0,
	}
	n = pr.serializeControlMonitorInstanceRequest(control, wire[:]); testing.expect_value(t, execute(&store, &output, wire[:n], 104), sql.OK)
	control.revision = 104; control.action = 1
	n = pr.serializeControlMonitorInstanceRequest(control, wire[:]); testing.expect_value(t, execute(&store, &output, wire[:n], 105), sql.OK)
	run.revision = 105
	// Restart with durable loss metadata, then remove only synthetic backlog rows.
	testing.expect_value(t, db.close(&store), sql.OK); store, rc = db.open(path)
	if !testing.expect_value(t, rc, sql.OK) do return
	testing.expect_value(t, sql.exec(store.db, "DELETE FROM monitor_deliveries WHERE route=x'62757379'", nil, nil, nil), sql.OK)
	Reply :: struct {
		state:                                                u8,
		id, generation, sync_version, payload, next_id, lost: string,
		incident_ids, routes:                                 []string,
	}
	deliver := proc(
		store: ^db.Store,
		output: ^db.Command_Output,
		request: pr.MonitorDeliveryRequest,
		at: i64,
		trace: ^Trace,
	) -> (
		reply: Reply,
		status: c.int,
	) {
		buf: [256]byte
		size := pr.serializeMonitorDeliveryRequest(request, buf[:])
		if size < 2 do return {}, sql.MISUSE
		if status = execute(store, output, buf[:size], at); status != sql.OK {
			append(trace, [6]i64{i64(request.action), i64(status), 0, 0, i64(output.count), 0})
			return
		}
		if json.unmarshal(output.frames[0].payload[6:], &reply) != nil do return {}, sql.CORRUPT
		lost, lost_ok := json_metadata_integer(reply.lost)
		cursor, cursor_ok := json_metadata_integer(reply.next_id)
		version, version_ok := json_metadata_integer(reply.sync_version)
		if !lost_ok || !cursor_ok || !version_ok do return {}, sql.CORRUPT
		if request.action == 7 && version != request.generation do return {}, sql.CORRUPT
		append(trace, [6]i64{i64(request.action), i64(reply.state), version > 0 ? 1 : 0, lost, i64(len(reply.incident_ids) + len(reply.routes)), cursor})
		return
	}
	request := pr.MonitorDeliveryRequest {
		monitor_id = 1,
		stream     = 1,
		route      = "ops-v1",
		action     = 1,
	}
	old, old_rc := deliver(&store, &output, request, 106, &trace)
	testing.expect(t, old_rc == sql.OK && old.state == 2 && old.sync_version == "0") // Original firing retained, not evicted.
	id, _ := json_metadata_integer(old.id); lease, _ := json_metadata_integer(old.generation)
	testing.expect(t, u64(id) == original.id && old.payload == original.body)
	request.action = 2; request.id = u64(id); request.generation = lease
	_, old_rc = deliver(&store, &output, request, 107, &trace); testing.expect_value(t, old_rc, sql.OK)
	request.action = 1; request.id = 0; request.generation = 0
	token, token_rc := deliver(&store, &output, request, 108, &trace)
	testing.expect(t, token_rc == sql.OK && token.state == 2 && token.sync_version != "0")
	snapshot_version, _ := json_metadata_integer(token.sync_version)
	id, _ = json_metadata_integer(token.id); lease, _ = json_metadata_integer(token.generation)
	request.action = 7; request.generation = snapshot_version
	page, page_rc := deliver(&store, &output, request, 109, &trace)
	testing.expect(t, page_rc == sql.OK && page.state == 6 && len(page.incident_ids) == 1 && page.incident_ids[0] == "3" && page.next_id == "0")
	// A recovery during the snapshot invalidates it and must survive the old token's ACK.
	rows[0].condition = 0; run.sequence = 4; n = pr.serializeApplyMonitorRunRequest(run, wire[:])
	testing.expect_value(t, execute(&store, &output, wire[:n], 110), sql.OK)
	page, page_rc = deliver(&store, &output, request, 111, &trace)
	testing.expect(t, page_rc == sql.OK && page.state == 7)
	request.action = 2; request.id = u64(id); request.generation = lease
	ack, ack_rc := deliver(&store, &output, request, 112, &trace)
	testing.expect(t, ack_rc == sql.OK && ack.sync_version == token.sync_version)
	webhook_loss, webhook_rc = db.monitor_delivery_loss(&store, "w", 1, 1, "ops-v1")
	testing.expect(t, webhook_rc == sql.OK && webhook_loss.lost == 3 && webhook_loss.version != snapshot_version)
	request.action = 1; request.id = 0; request.generation = 0
	token, token_rc = deliver(&store, &output, request, 113, &trace)
	testing.expect(t, token_rc == sql.OK && token.state == 2)
	// A delayed page for T1 must not return T2's settlement credentials as stale.
	request.action = 7; request.generation = snapshot_version
	_, delayed_rc := deliver(&store, &output, request, 113, &trace)
	testing.expect_value(t, delayed_rc, sql.CONSTRAINT)
	testing.expect_value(t, output.count, 0)
	snapshot_version, _ = json_metadata_integer(token.sync_version)
	id, _ = json_metadata_integer(token.id); lease, _ = json_metadata_integer(token.generation)
	request.action = 7; request.generation = snapshot_version
	page, page_rc = deliver(&store, &output, request, 114, &trace)
	testing.expect(t, page_rc == sql.OK && page.state == 6 && len(page.incident_ids) == 0 && page.next_id == "0")
	request.action = 2; request.id = u64(id); request.generation = lease
	ack, ack_rc = deliver(&store, &output, request, 115, &trace)
	testing.expect(t, ack_rc == sql.OK && ack.sync_version == token.sync_version)
	webhook_loss, webhook_rc = db.monitor_delivery_loss(&store, "w", 1, 1, "ops-v1")
	testing.expect(t, webhook_rc == sql.OK && webhook_loss.lost == 0)
	// Fill the queue again after a clean ACK. Only real firings dirty the lane.
	testing.expect_value(t, fill_queue(&store), sql.OK)
	many: [33]pr.Monitor_Observation
	for &row, i in many {row = {fmt.aprintf("host-%02d", i), 1, f64(i)}}
	run.observations = many[:]; run.sequence = 5
	n = pr.serializeApplyMonitorRunRequest(run, wire[:])
	testing.expect_value(t, execute(&store, &output, wire[:n], 117), sql.OK)
	observe_full(t, &store, &trace)
	webhook_loss, webhook_rc = db.monitor_delivery_loss(&store, "w", 1, 1, "ops-v1")
	testing.expect(t, webhook_rc == sql.OK && webhook_loss.lost == 33 && webhook_loss.version > snapshot_version)
	// A dirty lane with no queued rows remains discoverable and snapshots page
	// across the 32-row boundary without skipping or repeating an Incident.
	testing.expect_value(t, sql.exec(store.db, "DELETE FROM monitor_deliveries WHERE route=x'62757379'", nil, nil, nil), sql.OK)
	request = {
		monitor_id = 1,
		stream     = 1,
		action     = 6,
	}
	page, page_rc = deliver(&store, &output, request, 118, &trace)
	testing.expect(t, page_rc == sql.OK && page.state == 5 && len(page.routes) == 1 && page.routes[0] == "ops-v1")
	request.route = "ops-v1"; request.action = 1
	token, token_rc = deliver(&store, &output, request, 119, &trace)
	testing.expect(t, token_rc == sql.OK && token.state == 2)
	snapshot_version, _ = json_metadata_integer(token.sync_version)
	testing.expect_value(t, snapshot_version, webhook_loss.version)
	id, _ = json_metadata_integer(token.id); lease, _ = json_metadata_integer(token.generation)
	request.action = 7; request.generation = snapshot_version
	page, page_rc = deliver(&store, &output, request, 120, &trace)
	if !testing.expect(t, page_rc == sql.OK && page.state == 6 && len(page.incident_ids) == 32 && page.next_id == "35") do return
	for value, i in page.incident_ids {testing.expect_value(t, value, fmt.aprintf("%d", i + 4))}
	request.id = 35
	page, page_rc = deliver(&store, &output, request, 121, &trace)
	testing.expect(t, page_rc == sql.OK && page.state == 6 && len(page.incident_ids) == 1 && page.incident_ids[0] == "36" && page.next_id == "0")
	// Recover the first host before settlement. Retrying the tail must fail stale;
	// the replacement must start at zero and omit the recovered host.
	many[0].condition = 0; run.sequence = 6
	n = pr.serializeApplyMonitorRunRequest(run, wire[:])
	testing.expect_value(t, execute(&store, &output, wire[:n], 122), sql.OK)
	page, page_rc = deliver(&store, &output, request, 123, &trace)
	testing.expect(t, page_rc == sql.OK && page.state == 7 && len(page.incident_ids) == 0)
	request.action = 2; request.id = u64(id); request.generation = lease
	ack, ack_rc = deliver(&store, &output, request, 124, &trace)
	testing.expect(t, ack_rc == sql.OK && ack.state == 4 && ack.lost == "34" && ack.sync_version == token.sync_version)
	request.action = 1; request.id = 0; request.generation = 0
	token, token_rc = deliver(&store, &output, request, 125, &trace)
	replacement, _ := json_metadata_integer(token.sync_version)
	testing.expect(t, token_rc == sql.OK && token.state == 2 && replacement > snapshot_version)
	id, _ = json_metadata_integer(token.id); lease, _ = json_metadata_integer(token.generation)
	request.action = 7; request.generation = replacement
	page, page_rc = deliver(&store, &output, request, 126, &trace)
	testing.expect(t, page_rc == sql.OK && page.state == 6 && len(page.incident_ids) == 32 && page.next_id == "0")
	for value, i in page.incident_ids {testing.expect_value(t, value, fmt.aprintf("%d", i + 5))}
	request.action = 2; request.id = u64(id); request.generation = lease
	ack, ack_rc = deliver(&store, &output, request, 127, &trace)
	testing.expect(t, ack_rc == sql.OK && ack.state == 4 && ack.lost == "0" && ack.sync_version == token.sync_version)
	webhook_loss, webhook_rc = db.monitor_delivery_loss(&store, "w", 1, 1, "ops-v1")
	testing.expect(t, webhook_rc == sql.OK && webhook_loss.lost == 0)
	if trace_dir := os.get_env_alloc("NRC_MONITOR_TRACE", context.allocator); trace_dir != "" {
		body, json_err := json.marshal(trace[:])
		if !testing.expect(t, json_err == nil) do return
		testing.expect_value(t, os.write_entire_file(fmt.aprintf("%s/overflow1.json", trace_dir), body), nil)
	}
	// Repeated route rotation must reclaim receipts too, while retaining the
	// dirty ops-v1 lane and its latest settlement receipt.
	testing.expect_value(t, db.begin(&store), sql.OK)
	testing.expect_value(t, db.mark_monitor_delivery_loss(&store, "w", 1, 1, "ops-v1", 128), sql.OK)
	testing.expect_value(t, db.commit(&store), sql.OK)
	previous: db.Monitor_Delivery
	for i in 0 ..< 260 {
		route := fmt.aprintf("rotation-%d", i)
		changed := fmt.aprintf(
			"%s%s%s",
			`{"version":1,"name":"Disk","evaluator":"checker","enabled":true,"interval_ns":60,"timeout_ns":10,"failures":1,"recoveries":1,"missing":3,"webhooks":["`,
			route,
			`"]}`,
		)
		n = pr.serializeTransactionAssetPatch(
			{asset = {.Existing, .Asset, 1}, present = pr.TRANSACTION_ASSET_PATCH_PREVIEW, preview = transmute([]byte)changed},
			wire[:],
		)
		if i == 1 {
			// A failure after pruning must restore both the old lane and receipt.
			testing.expect_value(
				t,
				sql.exec(
					store.db,
					"CREATE TEMP TRIGGER reject_lane BEFORE INSERT ON monitor_delivery_lanes BEGIN SELECT RAISE(ABORT,'injected'); END",
					nil,
					nil,
					nil,
				),
				sql.OK,
			)
			testing.expect_value(t, sqlite_command_model_apply(&store, "w", 200 + i64(i), {{.AssetPatch, wire[:n]}}, nil, 0), "")
			testing.expect_value(t, sql.exec(store.db, "DROP TRIGGER reject_lane", nil, nil, nil), sql.OK)
		}
		if !testing.expect_value(t, sqlite_command_model_apply(&store, "w", 200 + i64(i), {{.AssetPatch, wire[:n]}}, {1}), "") do return
		testing.expect_value(t, db.begin(&store), sql.OK)
		if i > 0 {
			_, _, replay_rc := db.act_on_monitor_delivery(
				&store,
				"w",
				1,
				1,
				fmt.aprintf("rotation-%d", i - 1),
				"checker",
				"worker",
				2,
				previous.id,
				previous.generation,
				500,
			)
			testing.expect_value(t, replay_rc, sql.CONSTRAINT)
		}
		testing.expect_value(t, db.enqueue_monitor_delivery(&store, "w", 1, 1, route, 500, transmute([]byte)string("{}")), sql.OK)
		claimed, state, claim_rc := db.act_on_monitor_delivery(&store, "w", 1, 1, route, "checker", "worker", 1, 0, 0, 501)
		testing.expect(t, claim_rc == sql.OK && state == 2)
		_, _, rotation_rc := db.act_on_monitor_delivery(&store, "w", 1, 1, route, "checker", "worker", 2, claimed.id, claimed.generation, 502)
		testing.expect_value(t, rotation_rc, sql.OK)
		previous = claimed
		testing.expect_value(t, db.commit(&store), sql.OK)
	}
	s: ^sql.Statement
	testing.expect_value(
		t,
		sql.prepare_v2(store.db, "SELECT (SELECT count(*) FROM monitor_delivery_receipts),(SELECT count(*) FROM monitor_delivery_lanes)", -1, &s, nil),
		sql.OK,
	)
	defer sql.finalize(s)
	testing.expect_value(t, sql.step(s), sql.ROW)
	testing.expect_value(t, sql.column_int64(s, 0), 2)
	testing.expect_value(t, sql.column_int64(s, 1), 2)
}
