package sqlite_bench

import nrc "../.."

import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import pr "../../protocol"
import sql "../../sqlite"
import db "../../workspace_db"

MONITOR_DELIVERY_BENCH_OPS :: "ops-v1"
MONITOR_DELIVERY_BENCH_LEASE_NS :: 60_000_000_000
MONITOR_DELIVERY_BENCH_FIRST_RETRY_NS :: 2_000_000_000

// Separate gate: the existing monitoring transition run does not run these
// cases. Use the regular WAL/FULL writer and an independent read-only handle.
@(test)
benchmark_sqlite_monitoring_delivery :: proc(t: ^testing.T) {
	enabled := os.get_env("BENCH_SQLITE_MONITORING_DELIVERY", context.allocator)
	defer delete(enabled)
	if enabled != "1" do return
	base := os.get_env("BENCH_SQLITE_DIR", context.allocator)
	defer delete(base)
	fmt.eprintln("SQLite monitoring delivery: warm cache, WAL/FULL, one transaction per operation")
	fmt.println("suite,case,fixture_rows,rounds,elapsed_ns")
	for n in ([3]int{1_000, 10_000, 100_000}) {
		dir, err := os.make_directory_temp(base, "nrc-monitor-delivery-*", context.allocator)
		if !testing.expect(t, err == nil) do return
		defer {os.remove_all(dir); delete(dir)}
		name := fmt.aprintf("%s/shard.sqlite3", dir)
		defer delete(name)
		path := strings.clone_to_cstring(name)
		defer delete(path)
		writer, rc := db.open(path, create = true)
		if !testing.expect_value(t, rc, sql.OK) do return
		defer db.close(&writer)
		if !sqlite_monitor_transition_scalar(t, &writer, "SELECT journal_mode='wal' FROM pragma_journal_mode", 1) ||
		   !sqlite_monitor_transition_scalar(t, &writer, "PRAGMA synchronous", 2) ||
		   !sqlite_monitor_bench_seed(t, &writer, n) {
			return
		}
		reader, read_rc := db.open(path, read_only = true)
		if !testing.expect_value(t, read_rc, sql.OK) do return
		defer db.close(&reader)
		if !sqlite_monitor_delivery_bench_incident_cases(t, &writer, &reader, n) do return
		fixture, seeded := sqlite_monitor_delivery_bench_seed(t, &writer, n)
		if !seeded ||
		   !sqlite_monitor_transition_scalar(t, &reader, "SELECT sum(entries) FROM monitor_queue_usage", i64(n - 1)) ||
		   !sqlite_monitor_delivery_bench_cycle(t, &writer, &reader, fixture, n) {
			return
		}
	}
}

Monitor_Delivery_Bench_Fixture :: struct {
	monitor:   u64,
	incidents: [MONITOR_BENCH_INSTANCES]u64,
}

sqlite_monitor_delivery_bench_seed :: proc(t: ^testing.T, writer: ^db.Store, n: int) -> (fixture: Monitor_Delivery_Bench_Fixture, ok: bool) {
	background, seeded := sqlite_monitor_transition_delivery_seed(t, writer, n)
	if !seeded do return
	// Leave room to open 40 incidents through the dispatcher at every size,
	// including at the 10k per-workspace capacity limit.
	if !testing.expect_value(
		t,
		sql.exec(
			writer.db,
			`DELETE FROM monitor_deliveries
 WHERE workspace=CAST('monitor-delivery-00' AS BLOB) AND id IN (
 SELECT id FROM monitor_deliveries WHERE workspace=CAST('monitor-delivery-00' AS BLOB) ORDER BY id LIMIT 40)`,
			nil,
			nil,
			nil,
		),
		sql.OK,
	) {
		return
	}
	preview :: `{"version":1,"name":"Resync fixture","evaluator":"checker","enabled":true,"interval_ns":60,"timeout_ns":10,"failures":1,"recoveries":1,"missing":3,"webhooks":["ops-v1"]}`
	payload :: `{"kind":"tcp"}`
	wire: [4096]byte
	size := pr.serializeCreateAssetRequest(
		{asset_type = .Monitor, preview = transmute([]byte)string(preview), payload = transmute([]byte)string(payload), payload_raw_len = u32(len(payload))},
		wire[:],
	)
	if !testing.expect(t, size > 2) do return
	request := sqlite_monitor_bench_request(.C_CreateAsset, wire[2:size], MONITOR_BENCH_REVISION)
	request.workspace = MONITOR_DELIVERY_BENCH_WORKSPACE
	output := db.Command_Output {
		limit = MONITOR_BENCH_OUTPUT_LIMIT,
	}
	defer db.destroy_command_output(&output)
	if !testing.expect_value(t, sqlite_monitor_bench_commit(writer, &request, &output), sql.OK) || !testing.expect_value(t, output.count, 2) do return
	created, err := pr.parseAssetCreatedMessage(output.frames[0].payload)
	if !testing.expect(t, err == nil && created.asset.asset_type == .Monitor) do return
	fixture.monitor = created.asset.asset_id
	rows: [MONITOR_BENCH_INSTANCES]pr.Monitor_Observation
	defer for row in rows do delete(row.identity)
	for &row, i in rows do row = {fmt.aprintf("host-%02d", i + 1), 1, 42.25}
	size = pr.serializeApplyMonitorRunRequest({MONITOR_BENCH_CORRELATION, fixture.monitor, MONITOR_BENCH_REVISION, 1, false, rows[:]}, wire[:])
	if !testing.expect(t, size > 2) do return
	request.opcode, request.body, request.timestamp = .C_ApplyMonitorRun, wire[2:size], MONITOR_BENCH_OPENED
	db.destroy_command_output(&output)
	output.limit = MONITOR_BENCH_OUTPUT_LIMIT
	if !testing.expect_value(t, sqlite_monitor_bench_commit(writer, &request, &output), sql.OK) || !testing.expect_value(t, output.count, len(rows) + 1) do return
	for &id, i in fixture.incidents {
		incident, parse_err := pr.parseAssetCreatedMessage(output.frames[i].payload)
		if !testing.expect(t, parse_err == nil && incident.asset.asset_type == .Incident) do return
		id = incident.asset.asset_id
	}
	// Drop the bootstrap notifications only. Subsequent dirty state is made
	// by the real discard command; the 40 incidents remain open throughout.
	if !testing.expect_value(t, db.begin(writer), sql.OK) do return
	defer if sql.get_autocommit(writer.db) == 0 do db.rollback(writer)
	if !testing.expect_value(t, sql.exec(writer.db, "DELETE FROM monitor_deliveries WHERE workspace=CAST('monitor-delivery-00' AS BLOB) AND route=CAST('ops-v1' AS BLOB)", nil, nil, nil), sql.OK) do return
	for _ in 0 ..< MONITOR_BENCH_INSTANCES - 1 {
		if !testing.expect_value(t, db.enqueue_monitor_delivery(writer, request.workspace, background, 1, MONITOR_DELIVERY_BENCH_ROUTE, MONITOR_DELIVERY_BENCH_AT, transmute([]byte)string(MONITOR_DELIVERY_BENCH_BODY)), sql.OK) do return
	}
	ok = testing.expect_value(t, db.commit(writer), sql.OK)
	return
}

Monitor_Delivery_Bench_Reply :: struct {
	version, state:                              int,
	id, generation, sync_version, lost, next_id: string,
	incident_ids:                                []string,
}

sqlite_monitor_delivery_bench_command :: proc(
	t: ^testing.T,
	store: ^db.Store,
	args: pr.MonitorDeliveryRequest,
	at: i64,
	state: int,
	sample: ^Monitor_Transition_Sample = nil,
	warmup := false,
) -> (
	reply: Monitor_Delivery_Bench_Reply,
	ok: bool,
) {
	wire: [128]byte
	request, valid := sqlite_monitor_transition_delivery_request(t, args, wire[:])
	if !valid || !testing.expect_value(t, db.read_eligible(request), store.read_only) do return
	request.timestamp = at
	output := db.Command_Output {
		limit = MONITOR_BENCH_OUTPUT_LIMIT,
	}
	defer db.destroy_command_output(&output)
	elapsed, accepted := sqlite_monitor_transition_execute(t, store, request, &output)
	if !accepted || !testing.expect_value(t, output.count, 1) do return
	frame := output.frames[0].payload
	if !testing.expect(t, len(frame) > 6 && pr.get_opcode(frame) == .S_MonitorDelivery) do return
	correlation, _ := endian.get_u32(frame[2:], .Big)
	ok = testing.expect(t, correlation == MONITOR_BENCH_CORRELATION && json.unmarshal(frame[6:], &reply) == nil && reply.version == 1 && reply.state == state)
	if ok && sample != nil do sqlite_monitor_transition_record(sample, elapsed, warmup)
	return
}

sqlite_monitor_delivery_bench_enqueue :: proc(t: ^testing.T, writer: ^db.Store, monitor: u64, at: i64) -> bool {
	if !testing.expect_value(t, db.begin(writer), sql.OK) do return false
	defer if sql.get_autocommit(writer.db) == 0 do db.rollback(writer)
	rc := db.enqueue_monitor_delivery(
		writer,
		MONITOR_DELIVERY_BENCH_WORKSPACE,
		monitor,
		1,
		MONITOR_DELIVERY_BENCH_OPS,
		at,
		transmute([]byte)string(MONITOR_DELIVERY_BENCH_BODY),
	)
	return testing.expect_value(t, rc, sql.OK) && testing.expect_value(t, db.commit(writer), sql.OK)
}

sqlite_monitor_delivery_bench_mark_loss :: proc(t: ^testing.T, writer: ^db.Store, monitor: u64, at: i64) -> bool {
	if !testing.expect_value(t, db.begin(writer), sql.OK) do return false
	defer if sql.get_autocommit(writer.db) == 0 do db.rollback(writer)
	rc := db.mark_monitor_delivery_loss(writer, MONITOR_DELIVERY_BENCH_WORKSPACE, monitor, 1, MONITOR_DELIVERY_BENCH_OPS, at)
	return testing.expect_value(t, rc, sql.OK) && testing.expect_value(t, db.commit(writer), sql.OK)
}

sqlite_monitor_delivery_bench_cycle :: proc(t: ^testing.T, writer, reader: ^db.Store, fixture: Monitor_Delivery_Bench_Fixture, n: int) -> bool {
	labels := [12]string {
		"delivery_settle_retry_commit",
		"delivery_claim_retry_due_commit",
		"delivery_reclaim_expired_commit",
		"delivery_settle_dead_commit",
		"delivery_discard_dead_commit",
		"delivery_resync_claim_commit",
		"delivery_resync_first",
		"delivery_resync_next",
		"delivery_resync_settle_commit",
		"delivery_resync_stale",
		"delivery_resync_settle_stale_commit",
		"delivery_settle_receipt_replay",
	}
	samples: [len(labels)]Monitor_Transition_Sample
	workspace :: MONITOR_DELIVERY_BENCH_WORKSPACE
	route :: MONITOR_DELIVERY_BENCH_OPS
	for at, warmup := i64(MONITOR_DELIVERY_BENCH_AT), true;; at, warmup = at + 2 * MONITOR_DELIVERY_BENCH_LEASE_NS, false {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return false
		defer virtual.arena_destroy(&arena)
		context.allocator = virtual.arena_allocator(&arena)
		if !sqlite_monitor_delivery_bench_enqueue(t, writer, fixture.monitor, at) do return false
		claim := pr.MonitorDeliveryRequest {
			correlation_id = MONITOR_BENCH_CORRELATION,
			monitor_id     = fixture.monitor,
			stream         = 1,
			action         = 1,
			route          = route,
		}
		initial, claimed := sqlite_monitor_delivery_bench_command(t, writer, claim, at, 2)
		id, parsed := strconv.parse_u64(initial.id)
		if !claimed || !testing.expect(t, parsed && id > 0 && initial.generation == "1") do return false
		settle := claim
		settle.id, settle.generation, settle.action = id, 1, 3
		_, retried := sqlite_monitor_delivery_bench_command(t, writer, settle, at, 4, &samples[0], warmup)
		due := at + MONITOR_DELIVERY_BENCH_FIRST_RETRY_NS
		row, found, rc := db.monitor_delivery_head(reader, workspace, fixture.monitor, 1, route)
		if !retried || !testing.expect(t, rc == sql.OK && found && row.id == id && row.generation == 1 && row.attempts == 1 && row.lease_until == 0 && row.available_at == due && !row.dead) do return false
		_, claimed_again := sqlite_monitor_delivery_bench_command(t, writer, claim, due, 2, &samples[1], warmup)
		row, found, rc = db.monitor_delivery_head(reader, workspace, fixture.monitor, 1, route)
		expiry := due + MONITOR_DELIVERY_BENCH_LEASE_NS
		if !claimed_again || !testing.expect(t, rc == sql.OK && found && row.id == id && row.generation == 2 && row.attempts == 2 && row.lease_until == expiry) do return false
		_, reclaimed := sqlite_monitor_delivery_bench_command(t, writer, claim, expiry, 2, &samples[2], warmup)
		row, found, rc = db.monitor_delivery_head(reader, workspace, fixture.monitor, 1, route)
		if !reclaimed || !testing.expect(t, rc == sql.OK && found && row.id == id && row.generation == 3 && row.attempts == 3 && row.lease_until == expiry + MONITOR_DELIVERY_BENCH_LEASE_NS) do return false
		settle.action, settle.generation = 4, row.generation
		_, dead := sqlite_monitor_delivery_bench_command(t, writer, settle, expiry, 4, &samples[3], warmup)
		row, found, rc = db.monitor_delivery_head(reader, workspace, fixture.monitor, 1, route)
		if !dead || !testing.expect(t, rc == sql.OK && found && row.id == id && row.dead && row.lease_until == 0) do return false
		settle.action = 5
		_, discarded := sqlite_monitor_delivery_bench_command(t, writer, settle, expiry, 4, &samples[4], warmup)
		_, found, rc = db.monitor_delivery_head(reader, workspace, fixture.monitor, 1, route)
		loss, loss_rc := db.monitor_delivery_loss(reader, workspace, fixture.monitor, 1, route)
		if !discarded || !testing.expect(t, rc == sql.OK && !found && loss_rc == sql.OK && loss.lost == 1 && loss.version > 0 && loss.first_at == expiry && loss.last_at == expiry) do return false
		// Replaying the discard must return its receipt without recording loss again.
		for replay_warmup := warmup; replay_warmup || (!warmup && samples[11].elapsed < MONITOR_TRANSITION_SAMPLE_NS); replay_warmup = false {
			reply, replayed := sqlite_monitor_delivery_bench_command(t, writer, settle, expiry, 4, &samples[11], replay_warmup)
			if !replayed || !testing.expect(t, reply.id == fmt.aprintf("%d", id) && reply.generation == fmt.aprintf("%d", settle.generation) && reply.lost == "1") do return false
		}
		token, token_claimed := sqlite_monitor_delivery_bench_command(t, writer, claim, expiry, 2, &samples[5], warmup)
		row, found, rc = db.monitor_delivery_head(reader, workspace, fixture.monitor, 1, route)
		if !token_claimed || !testing.expect(t, rc == sql.OK && found && row.id != id && row.generation == 1 && row.sync_version == loss.version && token.sync_version == fmt.aprintf("%d", loss.version)) do return false
		page := claim
		page.action, page.generation = 7, row.sync_version
		for i in 0 ..< 2 {
			start, stop := 32 * i, min(32 * (i + 1), len(fixture.incidents))
			for {
				result, paged := sqlite_monitor_delivery_bench_command(t, reader, page, expiry, 6, &samples[6 + i], warmup)
				if !paged || !testing.expect_value(t, len(result.incident_ids), stop - start) do return false
				for incident, j in result.incident_ids {
					actual, number := strconv.parse_u64(incident)
					if !testing.expect(t, number && actual == fixture.incidents[start + j]) do return false
				}
				cursor, number := strconv.parse_u64(result.next_id)
				if !testing.expect(t, number && cursor == (i == 0 ? fixture.incidents[stop - 1] : 0)) do return false
				if warmup || samples[6 + i].elapsed >= MONITOR_TRANSITION_SAMPLE_NS {
					page.id = cursor
					break
				}
			}
		}
		settle.action, settle.id, settle.generation = 2, row.id, row.generation
		_, settled := sqlite_monitor_delivery_bench_command(t, writer, settle, expiry, 4, &samples[8], warmup)
		_, found, rc = db.monitor_delivery_head(reader, workspace, fixture.monitor, 1, route)
		loss, loss_rc = db.monitor_delivery_loss(reader, workspace, fixture.monitor, 1, route)
		if !settled || !testing.expect(t, rc == sql.OK && !found && loss_rc == sql.OK && loss.lost == 0 && loss.first_at == 0 && loss.last_at == 0) do return false
		// Advance the loss watermark directly as untimed fixture setup. The old
		// token must report stale and its settlement must preserve the new loss.
		if !sqlite_monitor_delivery_bench_mark_loss(t, writer, fixture.monitor, expiry) do return false
		_, claimed_old := sqlite_monitor_delivery_bench_command(t, writer, claim, expiry, 2)
		row, found, rc = db.monitor_delivery_head(reader, workspace, fixture.monitor, 1, route)
		if !claimed_old || !testing.expect(t, rc == sql.OK && found && row.generation == 1 && row.sync_version > 0) do return false
		if !sqlite_monitor_delivery_bench_mark_loss(t, writer, fixture.monitor, expiry + 1) do return false
		page.id, page.generation = 0, row.sync_version
		for {
			stale, fetched := sqlite_monitor_delivery_bench_command(t, reader, page, expiry + 1, 7, &samples[9], warmup)
			if !fetched || !testing.expect(t, len(stale.incident_ids) == 0 && stale.next_id == "0" && stale.lost == "2") do return false
			if warmup || samples[9].elapsed >= MONITOR_TRANSITION_SAMPLE_NS do break
		}
		settle.id, settle.generation = row.id, row.generation
		_, settled_old := sqlite_monitor_delivery_bench_command(t, writer, settle, expiry + 1, 4, &samples[10], warmup)
		_, found, rc = db.monitor_delivery_head(reader, workspace, fixture.monitor, 1, route)
		loss, loss_rc = db.monitor_delivery_loss(reader, workspace, fixture.monitor, 1, route)
		if !settled_old || !testing.expect(t, rc == sql.OK && !found && loss_rc == sql.OK && loss.lost == 2 && loss.version != row.sync_version) do return false
		// Drain the replacement token outside timing to leave the lane clean.
		_, replacement := sqlite_monitor_delivery_bench_command(t, writer, claim, expiry + 1, 2)
		row, found, rc = db.monitor_delivery_head(reader, workspace, fixture.monitor, 1, route)
		if !replacement || !testing.expect(t, rc == sql.OK && found && row.sync_version == loss.version) do return false
		settle.id, settle.generation = row.id, row.generation
		_, settled_new := sqlite_monitor_delivery_bench_command(t, writer, settle, expiry + 1, 4)
		loss, loss_rc = db.monitor_delivery_loss(reader, workspace, fixture.monitor, 1, route)
		if !settled_new || !testing.expect(t, loss_rc == sql.OK && loss.lost == 0) do return false
		complete := true
		for sample in samples do complete = complete && sample.elapsed >= MONITOR_TRANSITION_SAMPLE_NS
		if complete do break
	}
	if !sqlite_monitor_transition_scalar(t, reader, "SELECT sum(entries) FROM monitor_queue_usage", i64(n - 1)) do return false
	for sample, i in samples do fmt.printf("SQLITE_MONITORING_DELIVERY,%s,%d,%d,%d\n", labels[i], n, sample.rounds, sample.elapsed)
	// Exercise the claim-side attempt cap independently of permanent settlement.
	at :: MONITOR_DELIVERY_BENCH_AT
	if !sqlite_monitor_delivery_bench_enqueue(t, writer, fixture.monitor, at) do return false
	claim := pr.MonitorDeliveryRequest {
		correlation_id = MONITOR_BENCH_CORRELATION,
		monitor_id     = fixture.monitor,
		stream         = 1,
		action         = 1,
		route          = route,
	}
	cap_sample: Monitor_Transition_Sample
	for warmup := true; cap_sample.elapsed < MONITOR_TRANSITION_SAMPLE_NS; warmup = false {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return false
		defer virtual.arena_destroy(&arena)
		context.allocator = virtual.arena_allocator(&arena)
		// Set up the expired tenth lease without timing nine unrelated claims.
		rc := nrc.sqlite_chronicle_execute(
			writer,
			"UPDATE monitor_deliveries SET attempts=10,generation=10,lease_until=?4,dead=0 WHERE workspace=?1 AND monitor_id=?2 AND stream=1 AND route=?3",
			workspace,
			{fixture.monitor, route, i64(at)},
		)
		if !testing.expect_value(t, rc, sql.OK) do return false
		result, capped := sqlite_monitor_delivery_bench_command(t, writer, claim, at, 3, &cap_sample, warmup)
		row, found, read_rc := db.monitor_delivery_head(reader, workspace, fixture.monitor, 1, route)
		if !capped || !testing.expect(t, read_rc == sql.OK && found && row.dead && row.attempts == 10 && row.generation == 10 && row.lease_until == 0 && result.id == fmt.aprintf("%d", row.id)) do return false
	}
	fmt.printf("SQLITE_MONITORING_DELIVERY,delivery_claim_attempt_cap_commit,%d,%d,%d\n", n, cap_sample.rounds, cap_sample.elapsed)
	return true
}

// Incident actions have only two wire values. In addition to the existing
// first acknowledgment and changed-assignee cases, measure a fresh second
// actor's acknowledgment and an unchanged assignment (both advance the
// receipt/revision without new history), plus clearing a nonempty assignee.
sqlite_monitor_delivery_bench_incident_cases :: proc(t: ^testing.T, writer, reader: ^db.Store, n: int) -> bool {
	incident :: 2
	revision: i64 = MONITOR_BENCH_OPENED
	labels := [3]string{"incident_acknowledged_again_commit", "incident_assignment_unchanged_commit", "incident_assignment_clear_commit"}
	samples: [3]Monitor_Transition_Sample
	for warmup := true;; warmup = false {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return false
		defer virtual.arena_destroy(&arena)
		context.allocator = virtual.arena_allocator(&arena)
		for step in 0 ..< 5 {
			// First acknowledgment runs only once. Assigning Bob after a clear
			// prepares both the unchanged-assignee and clear branches.
			if step == 0 && !warmup do continue
			ack := step < 2
			actor := step == 1 ? "other" : "checker"
			assignee := step == 2 || step == 3 ? "bob" : ""
			wire: [64]byte
			size := pr.serializeActOnIncidentRequest({MONITOR_BENCH_CORRELATION, incident, revision, ack ? 0 : 1, assignee}, wire[:])
			if !testing.expect(t, size > 2) do return false
			revision += 1
			request := sqlite_monitor_bench_request(.C_ActOnIncident, wire[2:size], revision)
			request.actor, request.subject = actor, actor
			output := db.Command_Output {
				limit = MONITOR_BENCH_OUTPUT_LIMIT,
			}
			defer db.destroy_command_output(&output)
			elapsed, ok := sqlite_monitor_transition_execute(t, writer, request, &output)
			if !ok ||
			   !testing.expect_value(t, output.count, 2) ||
			   !testing.expect(t, sqlite_monitor_transition_ack(output.frames[1].payload, .S_IncidentActionApplied, incident, u64(revision))) {
				return false
			}
			asset, found, rc := nrc.sqlite_read_asset(reader, MONITOR_BENCH_WORKSPACE, actor, incident, true)
			record: nrc.Incident_Record
			if !testing.expect(
				t,
				rc == sql.OK &&
				found &&
				asset.updated_at == revision &&
				json.unmarshal(asset.preview, &record) == nil &&
				record.status == "firing" &&
				record.acknowledged_by == "checker" &&
				record.acknowledged_at == fmt.aprintf("%d", MONITOR_BENCH_OPENED + 1) &&
				record.assigned_to == assignee,
			) {
				return false
			}
			switch step {
			case 0, 2: // Untimed setup.
			case 1:
				sqlite_monitor_transition_record(&samples[0], elapsed, warmup)
			case 3:
				sqlite_monitor_transition_record(&samples[1], elapsed, warmup)
			case 4:
				sqlite_monitor_transition_record(&samples[2], elapsed, warmup)
			}
		}
		complete := true
		for sample in samples do complete = complete && sample.elapsed >= MONITOR_TRANSITION_SAMPLE_NS
		if complete do break
	}
	for sample, i in samples do fmt.printf("SQLITE_MONITORING_DELIVERY,%s,%d,%d,%d\n", labels[i], n, sample.rounds, sample.elapsed)
	return true
}
