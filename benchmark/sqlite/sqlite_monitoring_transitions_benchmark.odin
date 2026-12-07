package sqlite_bench

import nrc "../.."

import "../../clock"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"
import pr "../../protocol"
import sql "../../sqlite"
import db "../../workspace_db"

MONITOR_TRANSITION_SAMPLE_NS :: 500_000_000

Monitor_Transition_Sample :: struct {
	rounds:  int,
	elapsed: i64,
}

// Warm file-backed shards, normal cache and WAL checkpoints. Each timed
// command includes its transaction and output construction, not wire setup,
// fixture replenishment, independent reader checks or executor scheduling.
@(test)
benchmark_sqlite_monitoring_transitions :: proc(t: ^testing.T) {
	enabled := os.get_env("BENCH_SQLITE_MONITORING_TRANSITIONS", context.allocator)
	defer delete(enabled)
	if enabled != "1" do return
	base := os.get_env("BENCH_SQLITE_DIR", context.allocator)
	defer delete(base)
	fmt.eprintln("SQLite monitoring transitions: warm cache, WAL/FULL, one transaction per operation")
	fmt.println("suite,case,fixture_rows,rounds,elapsed_ns")
	for n in ([3]int{1_000, 10_000, 100_000}) {
		dir, err := os.make_directory_temp(base, "nrc-monitor-transitions-*", context.allocator)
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
		if !sqlite_monitor_transition_scalar(t, &reader, "SELECT count(*) FROM monitor_instances", i64(n)) ||
		   !sqlite_monitor_transition_scalar(t, &reader, "SELECT count(*) FROM monitor_episodes", i64(n)) ||
		   !sqlite_monitor_transition_runs(t, &writer, &reader, n) ||
		   !sqlite_monitor_transition_controls(t, &writer, &reader, n) ||
		   !sqlite_monitor_transition_deliveries(t, &writer, &reader, n) {
			return
		}
	}
}

sqlite_monitor_transition_scalar :: proc(t: ^testing.T, store: ^db.Store, query: cstring, expected: i64) -> bool {
	s: ^sql.Statement
	if !testing.expect_value(t, sql.prepare_v2(store.db, query, -1, &s, nil), sql.OK) do return false
	defer sql.finalize(s)
	return testing.expect_value(t, sql.step(s), sql.ROW) && testing.expect_value(t, sql.column_int64(s, 0), expected)
}

sqlite_monitor_transition_record :: proc(sample: ^Monitor_Transition_Sample, elapsed: i64, warmup: bool) {
	if !warmup && sample.elapsed < MONITOR_TRANSITION_SAMPLE_NS {
		sample.rounds += 1
		sample.elapsed += elapsed
	}
}

sqlite_monitor_transition_print :: proc(label: string, n: int, sample: Monitor_Transition_Sample) {
	fmt.printf("SQLITE_MONITORING_TRANSITIONS,%s,%d,%d,%d\n", label, n, sample.rounds, sample.elapsed)
}

sqlite_monitor_transition_execute :: proc(t: ^testing.T, store: ^db.Store, request: db.Request, output: ^db.Command_Output) -> (i64, bool) {
	r := request
	start := clock.now_monotonic()
	rc := sqlite_monitor_bench_commit(store, &r, output)
	elapsed := max(1, i64(time.diff(start, clock.now_monotonic())))
	return elapsed, testing.expectf(t, rc == sql.OK, "%v returned SQLite status %v", request.opcode, rc)
}

sqlite_monitor_transition_ack :: proc(frame: []byte, opcode: pr.Opcode, id, version: u64, replay := false, instance: u64 = 0) -> bool {
	size := instance == 0 ? 23 : 31
	if len(frame) != size || pr.get_opcode(frame) != opcode || frame[size - 1] != u8(replay) do return false
	correlation, _ := endian.get_u32(frame[2:], .Big)
	actual_id, _ := endian.get_u64(frame[6:], .Big)
	actual_version, _ := endian.get_u64(frame[size - 9:], .Big)
	if instance != 0 {
		actual_instance, _ := endian.get_u64(frame[14:], .Big)
		if actual_instance != instance do return false
	}
	return correlation == MONITOR_BENCH_CORRELATION && actual_id == id && actual_version == version
}

sqlite_monitor_transition_run :: proc(
	t: ^testing.T,
	writer: ^db.Store,
	monitor, sequence: u64,
	revision, at: i64,
	rows: []pr.Monitor_Observation,
	transitions: int,
	output: ^db.Command_Output,
) -> (
	i64,
	bool,
) {
	wire: [4096]byte
	size := pr.serializeApplyMonitorRunRequest({MONITOR_BENCH_CORRELATION, monitor, revision, sequence, false, rows}, wire[:])
	if !testing.expect(t, size > 2) do return 0, false
	request := sqlite_monitor_bench_request(.C_ApplyMonitorRun, wire[2:size], at)
	elapsed, ok := sqlite_monitor_transition_execute(t, writer, request, output)
	ok =
		ok &&
		testing.expect_value(t, output.count, transitions + 1) &&
		testing.expect(t, sqlite_monitor_transition_ack(output.frames[transitions].payload, .S_MonitorRunApplied, monitor, sequence))
	return elapsed, ok
}

sqlite_monitor_transition_incident :: proc(
	t: ^testing.T,
	reader: ^db.Store,
	id: u64,
	revision: i64,
	status, acknowledged_by, acknowledged_at: string,
) -> bool {
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return false
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	asset, found, rc := nrc.sqlite_read_asset(reader, MONITOR_BENCH_WORKSPACE, "checker", id, true)
	record: nrc.Incident_Record
	return testing.expect(
		t,
		rc == sql.OK &&
		found &&
		asset.updated_at == revision &&
		json.unmarshal(asset.preview, &record) == nil &&
		record.status == status &&
		record.acknowledged_by == acknowledged_by &&
		record.acknowledged_at == acknowledged_at,
	)
}

sqlite_monitor_transition_runs :: proc(t: ^testing.T, writer, reader: ^db.Store, n: int) -> bool {
	monitor :: MONITOR_BENCH_INSTANCES + 2 // The first recovered group.
	rows: [MONITOR_BENCH_INSTANCES]pr.Monitor_Observation
	defer for row in rows do delete(row.identity)
	for &row, i in rows do row = {fmt.aprintf("host-%02d", i + 1), 0, 42.25}
	labels := [2]string{"run_open_40_commit", "run_recover_40_commit"}
	samples: [2]Monitor_Transition_Sample
	sequence: u64 = 2
	incidents: [MONITOR_BENCH_INSTANCES]u64
	for warmup := true; samples[0].elapsed < MONITOR_TRANSITION_SAMPLE_NS || samples[1].elapsed < MONITOR_TRANSITION_SAMPLE_NS; warmup = false {
		for i in 0 ..< len(samples) {
			opening := i == 0
			for &row in rows do row.condition = u8(opening)
			sequence += 1
			at := 1000 + i64(sequence)
			output := db.Command_Output {
				limit = MONITOR_BENCH_OUTPUT_LIMIT,
			}
			defer db.destroy_command_output(&output)
			elapsed, ok := sqlite_monitor_transition_run(t, writer, monitor, sequence, MONITOR_BENCH_REVISION, at, rows[:], len(rows), &output)
			if !ok do return false
			for row, j in rows {
				if opening {
					created, err := pr.parseAssetCreatedMessage(output.frames[j].payload)
					if !testing.expect(t, err == nil && created.asset.asset_type == .Incident && created.asset.asset_id != incidents[j]) do return false
					incidents[j] = created.asset.asset_id
				} else {
					updated, err := pr.parseAssetUpdatedMessage(output.frames[j].payload)
					if !testing.expect(t, err == nil && updated.asset.asset_id == incidents[j]) do return false
				}
				state, found, rc := db.get_monitor_instance(reader, MONITOR_BENCH_WORKSPACE, monitor, row.identity)
				if !testing.expect(t, rc == sql.OK && found && state.state.last_sequence == sequence && state.state.incident_open == opening) ||
				   !sqlite_monitor_transition_incident(t, reader, incidents[j], at, opening ? "firing" : "recovered", "", "") {
					return false
				}
			}
			sqlite_monitor_transition_record(&samples[i], elapsed, warmup)
		}
	}
	for sample, i in samples do sqlite_monitor_transition_print(labels[i], n, sample)
	return true
}

// A one-instance monitor cycles through a fresh firing episode, pause, resume,
// acknowledgment and retirement. A present result after retirement opens the
// next episode on the same instance, so these are real changes, not no-ops.
sqlite_monitor_transition_controls :: proc(t: ^testing.T, writer, reader: ^db.Store, n: int) -> bool {
	monitor := u64(n + n / MONITOR_BENCH_INSTANCES + 1) // Seeded monitor without runs.
	rows := [1]pr.Monitor_Observation{{"controlled", 1, 42.25}}
	labels := [6]string {
		"instance_pause_commit",
		"instance_resume_commit",
		"incident_acknowledge_commit",
		"incident_acknowledge_replay",
		"instance_retire_firing_commit",
		"run_reactivate_open_commit",
	}
	samples: [6]Monitor_Transition_Sample
	revision: i64 = MONITOR_BENCH_REVISION
	for sequence: u64 = 1;; sequence += 1 {
		warmup := sequence == 1
		at := revision + 1
		output := db.Command_Output {
			limit = MONITOR_BENCH_OUTPUT_LIMIT,
		}
		defer db.destroy_command_output(&output)
		elapsed, ok := sqlite_monitor_transition_run(t, writer, monitor, sequence, revision, at, rows[:], 1, &output)
		if !ok do return false
		created, err := pr.parseAssetCreatedMessage(output.frames[0].payload)
		incident := created.asset.asset_id
		state, found, rc := db.get_monitor_instance(reader, MONITOR_BENCH_WORKSPACE, monitor, rows[0].identity)
		if !testing.expect(
			   t,
			   err == nil &&
			   created.asset.asset_type == .Incident &&
			   rc == sql.OK &&
			   found &&
			   !state.state.retired &&
			   state.state.incident_open &&
			   state.state.episode == sequence &&
			   state.state.last_sequence == sequence,
		   ) ||
		   !sqlite_monitor_transition_incident(t, reader, incident, at, "firing", "", "") {
			return false
		}
		sqlite_monitor_transition_record(&samples[5], elapsed, sequence <= 2)
		ack_at := at + 3
		ack_time := fmt.aprintf("%d", ack_at)
		defer delete(ack_time)
		for i in 0 ..< 5 {
			wire: [64]byte
			acknowledge := i == 2 || i == 3
			replay := i == 3
			opcode: pr.Opcode = .C_ControlMonitorInstance
			answer: pr.Opcode = .S_MonitorInstanceControlled
			id, target_instance := monitor, state.id
			count := 2
			command_at := max(at + 1, revision + 1)
			size: int
			if acknowledge {
				opcode, answer = .C_ActOnIncident, .S_IncidentActionApplied
				id, target_instance = incident, 0
				command_at = ack_at
				if replay do count = 1
				size = pr.serializeActOnIncidentRequest({MONITOR_BENCH_CORRELATION, incident, at, 0, ""}, wire[:])
			} else {
				action := i == 4 ? u8(2) : u8(i)
				if action == 2 {
					count = 3
					command_at = ack_at + 1 // Advance past the incident's human-action revision too.
				}
				size = pr.serializeControlMonitorInstanceRequest({MONITOR_BENCH_CORRELATION, monitor, revision, state.id, action}, wire[:])
			}
			if !testing.expect(t, size > 2) do return false
			request := sqlite_monitor_bench_request(opcode, wire[2:size], command_at)
			action_output := db.Command_Output {
				limit = MONITOR_BENCH_OUTPUT_LIMIT,
			}
			defer db.destroy_command_output(&action_output)
			duration, accepted := sqlite_monitor_transition_execute(t, writer, request, &action_output)
			if !accepted ||
			   !testing.expect_value(t, action_output.count, count) ||
			   !testing.expect(
					   t,
					   sqlite_monitor_transition_ack(action_output.frames[count - 1].payload, answer, id, u64(command_at), replay, target_instance),
				   ) {
				return false
			}
			if acknowledge {
				if !sqlite_monitor_transition_incident(t, reader, incident, ack_at, "firing", "checker", ack_time) do return false
			} else {
				revision = command_at
				after, present, read_rc := db.get_monitor_instance(reader, MONITOR_BENCH_WORKSPACE, monitor, rows[0].identity)
				if !testing.expect(
					t,
					read_rc == sql.OK &&
					present &&
					after.id == state.id &&
					after.state.last_sequence == sequence &&
					after.state.paused == (i == 0) &&
					after.state.retired == (i == 4) &&
					after.state.incident_open == (i != 4),
				) {
					return false
				}
				if i == 4 && !sqlite_monitor_transition_incident(t, reader, incident, revision, "removed", "checker", ack_time) do return false
			}
			sqlite_monitor_transition_record(&samples[i], duration, warmup)
		}
		complete := true
		for sample in samples do complete = complete && sample.elapsed >= MONITOR_TRANSITION_SAMPLE_NS
		if complete do break
	}
	for sample, i in samples do sqlite_monitor_transition_print(labels[i], n, sample)
	return true
}

MONITOR_DELIVERY_BENCH_WORKSPACE :: "monitor-delivery-00"
MONITOR_DELIVERY_BENCH_ROUTE :: "route-00"
MONITOR_DELIVERY_BENCH_BODY :: `{"version":1,"incident_id":"1"}`
MONITOR_DELIVERY_BENCH_AT :: 1000

// The outbox schema caps each workspace at 10k pending rows. Grow the queried
// workspace from 1k to 10k, then add nine full workspaces in the same shard for
// the 100k case. Discovery returns fixed 32-route pages from 64 populated lanes.
sqlite_monitor_transition_delivery_seed :: proc(t: ^testing.T, writer: ^db.Store, n: int) -> (target: u64, ok: bool) {
	preview :: `{"version":1,"name":"Delivery fixture","evaluator":"checker","enabled":true,"interval_ns":60,"timeout_ns":10,"failures":1,"recoveries":1,"missing":3,"webhooks":[]}`
	payload :: `{"kind":"tcp"}`
	wire: [1024]byte
	size := pr.serializeCreateAssetRequest(
		{asset_type = .Monitor, preview = transmute([]byte)string(preview), payload = transmute([]byte)string(payload), payload_raw_len = u32(len(payload))},
		wire[:],
	)
	if !testing.expect(t, size > 2) do return
	routes: [64]string
	defer for route in routes do delete(route)
	for &route, i in routes do route = fmt.aprintf("route-%02d", i)
	for base := 0; base < n; base += 10_000 {
		workspace := fmt.aprintf("monitor-delivery-%02d", base / 10_000)
		defer delete(workspace)
		request := sqlite_monitor_bench_request(.C_CreateAsset, wire[2:size], MONITOR_BENCH_REVISION)
		request.workspace = workspace
		output := db.Command_Output {
			limit = MONITOR_BENCH_OUTPUT_LIMIT,
		}
		defer db.destroy_command_output(&output)
		if !testing.expect_value(t, sqlite_monitor_bench_commit(writer, &request, &output), sql.OK) || !testing.expect_value(t, output.count, 2) {
			return
		}
		created, err := pr.parseAssetCreatedMessage(output.frames[0].payload)
		monitor := created.asset.asset_id
		if !testing.expect(t, err == nil && monitor != 0 && created.asset.asset_type == .Monitor) do return
		if base == 0 do target = monitor
		if !testing.expect_value(t, db.begin(writer), sql.OK) do return
		defer if sql.get_autocommit(writer.db) == 0 do db.rollback(writer)
		for i in 0 ..< min(10_000, n - base) {
			route := routes[base == 0 ? i % len(routes) : 0]
			rc := db.enqueue_monitor_delivery(
				writer,
				workspace,
				monitor,
				1,
				route,
				MONITOR_DELIVERY_BENCH_AT,
				transmute([]byte)string(MONITOR_DELIVERY_BENCH_BODY),
			)
			if !testing.expect_value(t, rc, sql.OK) do return
		}
		if !testing.expect_value(t, db.commit(writer), sql.OK) do return
	}
	ok = true
	return
}

Monitor_Transition_Delivery_Page :: struct {
	version, state:                       int,
	id, generation, lease_until, payload: string,
	routes:                               []string,
	next_route:                           string,
}

sqlite_monitor_transition_delivery_decode :: proc(t: ^testing.T, output: ^db.Command_Output, page: ^Monitor_Transition_Delivery_Page) -> bool {
	if !testing.expect_value(t, output.count, 1) do return false
	frame := output.frames[0].payload
	if !testing.expect(t, len(frame) > 6 && pr.get_opcode(frame) == .S_MonitorDelivery) do return false
	correlation, _ := endian.get_u32(frame[2:], .Big)
	return testing.expect(t, correlation == MONITOR_BENCH_CORRELATION && json.unmarshal(frame[6:], page) == nil && page.version == 1)
}

sqlite_monitor_transition_delivery_request :: proc(t: ^testing.T, args: pr.MonitorDeliveryRequest, wire: []byte) -> (db.Request, bool) {
	size := pr.serializeMonitorDeliveryRequest(args, wire)
	if !testing.expect(t, size > 2) do return {}, false
	request := sqlite_monitor_bench_request(.C_MonitorDelivery, wire[2:size], MONITOR_DELIVERY_BENCH_AT)
	request.workspace = MONITOR_DELIVERY_BENCH_WORKSPACE
	return request, true
}

sqlite_monitor_transition_delivery_reads :: proc(t: ^testing.T, reader: ^db.Store, monitor: u64, n: int) -> bool {
	for label, i in ([3]string{"delivery_list_first", "delivery_list_next", "delivery_peek"}) {
		args := pr.MonitorDeliveryRequest {
			correlation_id = MONITOR_BENCH_CORRELATION,
			monitor_id     = monitor,
			stream         = 1,
			action         = 6,
		}
		if i == 1 do args.route = "route-31"
		if i == 2 do args.action, args.route = 0, MONITOR_DELIVERY_BENCH_ROUTE
		wire: [128]byte
		request, valid := sqlite_monitor_transition_delivery_request(t, args, wire[:])
		if !valid || !testing.expect(t, db.read_eligible(request)) do return false
		sample: Monitor_Transition_Sample
		expected: u64
		for warmup := true; sample.elapsed < MONITOR_TRANSITION_SAMPLE_NS; warmup = false {
			output := db.Command_Output {
				limit = MONITOR_BENCH_OUTPUT_LIMIT,
			}
			defer db.destroy_command_output(&output)
			elapsed, ok := sqlite_monitor_transition_execute(t, reader, request, &output)
			if !ok || !testing.expect_value(t, output.count, 1) do return false
			hash := sqlite_monitor_bench_hash(output.frames[0].payload)
			if warmup {
				arena: virtual.Arena
				if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return false
				defer virtual.arena_destroy(&arena)
				context.allocator = virtual.arena_allocator(&arena)
				page: Monitor_Transition_Delivery_Page
				if !sqlite_monitor_transition_delivery_decode(t, &output, &page) do return false
				if i == 2 {
					id, parsed := strconv.parse_u64(page.id)
					if !testing.expect(t, page.state == 1 && parsed && id != 0 && page.generation == "0" && page.payload == MONITOR_DELIVERY_BENCH_BODY) do return false
				} else {
					if !testing.expect(t, page.state == 5 && len(page.routes) == 32 && page.next_route == (i == 0 ? "route-31" : "")) do return false
					for route, j in page.routes {
						if !testing.expect_value(t, route, fmt.aprintf("route-%02d", i * 32 + j)) do return false
					}
				}
				expected = hash
			} else if !testing.expect_value(t, hash, expected) do return false
			sqlite_monitor_transition_record(&sample, elapsed, warmup)
		}
		sqlite_monitor_transition_print(label, n, sample)
	}
	return true
}

sqlite_monitor_transition_deliveries :: proc(t: ^testing.T, writer, reader: ^db.Store, n: int) -> bool {
	monitor, seeded := sqlite_monitor_transition_delivery_seed(t, writer, n)
	if !seeded ||
	   !sqlite_monitor_transition_scalar(t, reader, "SELECT sum(entries) FROM monitor_queue_usage", i64(n)) ||
	   !sqlite_monitor_transition_delivery_reads(t, reader, monitor, n) {
		return false
	}
	claim, settle: Monitor_Transition_Sample
	for warmup := true; claim.elapsed < MONITOR_TRANSITION_SAMPLE_NS || settle.elapsed < MONITOR_TRANSITION_SAMPLE_NS; warmup = false {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return false
		defer virtual.arena_destroy(&arena)
		context.allocator = virtual.arena_allocator(&arena)
		args := pr.MonitorDeliveryRequest {
			correlation_id = MONITOR_BENCH_CORRELATION,
			monitor_id     = monitor,
			stream         = 1,
			action         = 1,
			route          = MONITOR_DELIVERY_BENCH_ROUTE,
		}
		wire: [128]byte
		request, valid := sqlite_monitor_transition_delivery_request(t, args, wire[:])
		if !valid || !testing.expect(t, !db.read_eligible(request)) do return false
		claim_output := db.Command_Output {
			limit = MONITOR_BENCH_OUTPUT_LIMIT,
		}
		defer db.destroy_command_output(&claim_output)
		claim_ns, claimed := sqlite_monitor_transition_execute(t, writer, request, &claim_output)
		page: Monitor_Transition_Delivery_Page
		if !claimed || !sqlite_monitor_transition_delivery_decode(t, &claim_output, &page) do return false
		id, parsed := strconv.parse_u64(page.id)
		if !testing.expect(t, parsed && id != 0 && page.state == 2 && page.generation == "1" && page.payload == MONITOR_DELIVERY_BENCH_BODY) do return false
		leased, found, rc := db.monitor_delivery_head(reader, request.workspace, monitor, 1, args.route)
		if !testing.expect(
			t,
			rc == sql.OK &&
			found &&
			leased.id == id &&
			leased.generation == 1 &&
			leased.attempts == 1 &&
			leased.actor == request.actor &&
			leased.subject == request.subject &&
			leased.lease_until > request.timestamp,
		) {
			return false
		}
		sqlite_monitor_transition_record(&claim, claim_ns, warmup)

		args.action, args.id, args.generation = 2, id, leased.generation
		request, valid = sqlite_monitor_transition_delivery_request(t, args, wire[:])
		if !valid || !testing.expect(t, !db.read_eligible(request)) do return false
		settle_output := db.Command_Output {
			limit = MONITOR_BENCH_OUTPUT_LIMIT,
		}
		defer db.destroy_command_output(&settle_output)
		settle_ns, settled := sqlite_monitor_transition_execute(t, writer, request, &settle_output)
		if !settled ||
		   !sqlite_monitor_transition_delivery_decode(t, &settle_output, &page) ||
		   !testing.expect(t, page.state == 4 && page.id == fmt.aprintf("%d", id) && page.generation == "1") {
			return false
		}
		next, present, read_rc := db.monitor_delivery_head(reader, request.workspace, monitor, 1, args.route)
		if !testing.expect(t, read_rc == sql.OK && present && next.id > id && next.generation == 0 && next.lease_until == 0) do return false
		sqlite_monitor_transition_record(&settle, settle_ns, warmup)

		// Keep the lane depth and queue usage fixed. The next sample claims a
		// distinct fresh head, never the previously claimed lease or receipt.
		if !testing.expect_value(t, db.begin(writer), sql.OK) do return false
		defer if sql.get_autocommit(writer.db) == 0 do db.rollback(writer)
		if !testing.expect_value(
			   t,
			   db.enqueue_monitor_delivery(
				   writer,
				   request.workspace,
				   monitor,
				   1,
				   args.route,
				   request.timestamp,
				   transmute([]byte)string(MONITOR_DELIVERY_BENCH_BODY),
			   ),
			   sql.OK,
		   ) ||
		   !testing.expect_value(t, db.commit(writer), sql.OK) {
			return false
		}
	}
	if !sqlite_monitor_transition_scalar(t, reader, "SELECT sum(entries) FROM monitor_queue_usage", i64(n)) do return false
	sqlite_monitor_transition_print("delivery_claim_fresh_commit", n, claim)
	sqlite_monitor_transition_print("delivery_settle_delivered_commit", n, settle)
	return true
}
