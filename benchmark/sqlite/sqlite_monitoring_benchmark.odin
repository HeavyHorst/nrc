package sqlite_bench

import nrc "../.."

import "../../clock"
import "core:c"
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

MONITOR_BENCH_WORKSPACE :: "monitor-bench"
MONITOR_BENCH_REVISION :: 100
MONITOR_BENCH_OPENED :: 101
MONITOR_BENCH_INSTANCES :: 40
MONITOR_BENCH_PAGE :: 16
MONITOR_BENCH_CORRELATION :: 73
MONITOR_BENCH_OUTPUT_LIMIT :: 1024 * 1024

Monitor_Bench_Read :: enum {
	state_sequence,
	state_no_run,
	state_first,
	state_next,
	history_first,
	history_next,
	status_workspace,
	status_workspace_fresh,
	status_filtered,
	status_instance_first,
	status_instance_next,
	incidents_first,
	incidents_cross_priority,
	open_first,
	open_next,
	status_instance_byte_limit,
}

// N instances and N incident assets/episodes, 40 instances per monitor.
// Only the first 40 episodes remain firing. The rest actually recover, and
// real evaluator runs create the receipts, technical history and snapshot pages.
@(test)
benchmark_sqlite_monitoring :: proc(t: ^testing.T) {
	enabled := os.get_env("BENCH_SQLITE_MONITORING", context.allocator)
	defer delete(enabled)
	if enabled != "1" do return
	base := os.get_env("BENCH_SQLITE_DIR", context.allocator)
	defer delete(base)
	fmt.println("suite,case,instances,rounds,elapsed_ns")
	for n in ([3]int{1000, 10000, 100000}) {
		if COMPARE && n > COMPARE_MAX do break
		dir, err := os.make_directory_temp(base, "nrc-monitor-bench-*", context.allocator)
		if !testing.expect(t, err == nil) do return
		defer {os.remove_all(dir); delete(dir)}
		name := fmt.aprintf("%s/shard.sqlite3", dir)
		defer delete(name)
		path := strings.clone_to_cstring(name)
		defer delete(path)
		writer, rc := db.open(path, create = true)
		if !testing.expect_value(t, rc, sql.OK) do return
		defer db.close(&writer)
		// Fixed as-of times on either side of the stale boundary, independent
		// of how long it takes to seed the fixture or time other cases.
		run_epoch := nrc.nrc_time_unix_nanos() - 1_000_000_000
		if !sqlite_monitor_bench_seed(t, &writer, n, run_epoch) do return
		reader, read_rc := db.open(path, read_only = true)
		if !testing.expect_value(t, read_rc, sql.OK) do return
		defer db.close(&reader)

		for kind in Monitor_Bench_Read {
			if COMPARE && kind != .history_first do continue
			if kind == .status_instance_byte_limit {
				// The wire accepts 4 KiB UTF-8 identities. JSON-escaped quotes
				// make the byte limit bind before the 16-row limit.
				assert(db.begin(&writer) == sql.OK)
				for id in 1 ..= MONITOR_BENCH_INSTANCES {
					identity: [4096]byte
					for &b in identity do b = '"'
					_ = fmt.bprintf(identity[:2], "%02d", id)
					assert(nrc.sqlite_chronicle_execute(&writer, "UPDATE monitor_instances SET identity=?3 WHERE workspace=?1 AND id=?2", MONITOR_BENCH_WORKSPACE, {u64(id), string(identity[:])}) == sql.OK)
				}
				assert(db.commit(&writer) == sql.OK)
			}
			body: [64]byte
			request := sqlite_monitor_bench_read_request(kind, body[:], n, run_epoch)
			// History's first poll may capture pause evidence for disabled monitors,
			// so production routes it via the writer even when a snapshot exists.
			store := db.read_eligible(request) ? &reader : &writer
			expected: u64
			{
				output := db.Command_Output {
					limit = MONITOR_BENCH_OUTPUT_LIMIT,
				}
				defer db.destroy_command_output(&output)
				if !testing.expect_value(t, sqlite_monitor_bench_commit(store, &request, &output), sql.OK) do return
				if !testing.expectf(t, output.count == 1, "%v returned %d frames", kind, output.count) do return
				if !testing.expectf(t, sqlite_monitor_bench_validate(kind, request, output.frames[0].payload, n, run_epoch), "%v invalid response at N=%d", kind, n) do return
				expected = sqlite_monitor_bench_hash(output.frames[0].payload)
			}
			pilot_rounds := 1
			pilot: i64
			for {
				start := clock.now_monotonic()
				for _ in 0 ..< pilot_rounds do _ = sqlite_monitor_bench_read_once(store, &request)
				pilot = max(i64(time.diff(start, clock.now_monotonic())), 1)
				if pilot >= 50_000_000 do break
				pilot_rounds *= 2
			}
			rounds := max(1, int(600_000_000 * i64(pilot_rounds) / pilot))
			checksum: u64
			start := clock.now_monotonic()
			for _ in 0 ..< rounds do checksum += sqlite_monitor_bench_read_once(store, &request)
			elapsed := i64(time.diff(start, clock.now_monotonic()))
			if !testing.expectf(t, checksum == expected * u64(rounds), "%v changed response at N=%d", kind, n) do return
			fmt.printf("SQLITE_MONITORING,%v,%d,%d,%d\n", kind, n, rounds, elapsed)
		}
		if COMPARE do continue
		if !sqlite_monitor_bench_assign(t, &writer, &reader, n, run_epoch) do return
		if !sqlite_monitor_bench_apply(t, &writer, &reader, n, run_epoch) do return
	}
}

sqlite_monitor_bench_apply :: proc(t: ^testing.T, writer, reader: ^db.Store, n: int, run_epoch: i64) -> bool {
	identities: [MONITOR_BENCH_INSTANCES]string
	rows: [MONITOR_BENCH_INSTANCES]pr.Monitor_Observation
	defer for identity in identities do delete(identity)
	for &identity, i in identities {
		identity = fmt.aprintf("host-%02d", i + 1)
		rows[i] = {identity, 0, 42.25}
	}
	// Group one has recovered during setup. Leave the firing group used by
	// incident benchmarks alone. The recorded receipt is reused byte-for-byte.
	id :: MONITOR_BENCH_INSTANCES + 2
	sequence: u64 = 2
	for label in ([?]string{"apply_40_steady", "apply_replay"}) {
		replay := label == "apply_replay"
		elapsed: i64
		rounds := 0
		for warmup := true; elapsed < 600_000_000; warmup = false {
			if !replay do sequence += 1
			wire: [4096]byte
			length := pr.serializeApplyMonitorRunRequest(
				{correlation_id = MONITOR_BENCH_CORRELATION, monitor_id = id, revision = MONITOR_BENCH_REVISION, sequence = sequence, observations = rows[:]},
				wire[:],
			)
			assert(length > 2)
			request := sqlite_monitor_bench_request(.C_ApplyMonitorRun, wire[2:length], run_epoch + 10_000 + i64(sequence))
			output := db.Command_Output {
				limit = MONITOR_BENCH_OUTPUT_LIMIT,
			}
			defer db.destroy_command_output(&output)
			start := clock.now_monotonic()
			rc := sqlite_monitor_bench_commit(writer, &request, &output)
			duration := i64(time.diff(start, clock.now_monotonic()))
			if !testing.expect_value(t, rc, sql.OK) do return false
			// An unchanged condition generates no incident frames.
			if !testing.expect_value(t, output.count, 1) do return false
			ack := output.frames[0].payload
			actual, _ := endian.get_u64(ack[14:], .Big)
			if !testing.expect(t, pr.get_opcode(ack) == .S_MonitorRunApplied && actual == sequence && ack[22] == (1 if replay else 0)) do return false
			if !warmup {elapsed += duration; rounds += 1}
		}
		instance, found, rc := db.get_monitor_instance(reader, MONITOR_BENCH_WORKSPACE, id, identities[0])
		if !testing.expect(t, rc == sql.OK && found && instance.state.last_sequence == sequence && !instance.state.incident_open) do return false
		fmt.printf("SQLITE_MONITORING,%s,%d,%d,%d\n", label, n, rounds, elapsed)
	}
	return true
}

sqlite_monitor_bench_commit :: proc(store: ^db.Store, request: ^db.Request, output: ^db.Command_Output) -> c.int {
	if rc := db.begin(store); rc != sql.OK do return rc
	rc := nrc.sqlite_execute_command(store, request, output)
	if rc == sql.OK do rc = db.commit(store)
	if rc != sql.OK do db.rollback(store)
	return rc
}

sqlite_monitor_bench_hash :: proc(payload: []byte) -> u64 {
	hash: u64 = 1
	for b in payload do hash = hash * 31 + u64(b)
	return hash
}

sqlite_monitor_bench_read_once :: proc(store: ^db.Store, request: ^db.Request) -> u64 {
	output := db.Command_Output {
		limit = MONITOR_BENCH_OUTPUT_LIMIT,
	}
	defer db.destroy_command_output(&output)
	if sqlite_monitor_bench_commit(store, request, &output) != sql.OK || output.count != 1 do return 0
	return sqlite_monitor_bench_hash(output.frames[0].payload)
}

sqlite_monitor_bench_request :: proc(opcode: pr.Opcode, body: []byte, timestamp: i64 = 0) -> db.Request {
	return {
		operation = .Command,
		opcode = opcode,
		workspace = MONITOR_BENCH_WORKSPACE,
		actor = "checker",
		subject = "checker",
		body = body,
		timestamp = timestamp,
	}
}

sqlite_monitor_bench_seed :: proc(t: ^testing.T, store: ^db.Store, n: int, run_epoch: i64 = 0) -> bool {
	groups := n / MONITOR_BENCH_INSTANCES
	wire: [4096]byte
	config :: `","evaluator":"checker","enabled":true,"interval_ns":60,"timeout_ns":10,"failures":1,"recoveries":1,"missing":3,"webhooks":[]}`
	firing_preview :: `{"version":1,"name":"Firing group` + config
	recovered_preview :: `{"version":1,"name":"Recovered group` + config
	no_runs_preview :: `{"version":1,"name":"No runs` + config
	payload :: `{"kind":"tcp"}`
	identities: [MONITOR_BENCH_INSTANCES]string
	defer for identity in identities do delete(identity)
	for &identity, i in identities do identity = fmt.aprintf("host-%02d", i + 1)
	if !testing.expect_value(t, db.begin(store), sql.OK) do return false
	defer if sql.get_autocommit(store.db) == 0 do db.rollback(store)
	for group in 0 ..= groups {
		preview: string = group == 0 ? firing_preview : (group == groups ? no_runs_preview : recovered_preview)
		allocated := false
		if run_epoch != 0 do preview, allocated = strings.replace_all(preview, `"interval_ns":60`, `"interval_ns":1000000`)
		defer if allocated do delete(preview)
		size := pr.serializeCreateAssetRequest(
			{
				asset_type = .Monitor,
				preview = transmute([]byte)preview,
				payload = transmute([]byte)string(payload),
				payload_raw_len = u32(len(payload)),
				correlation_id = MONITOR_BENCH_CORRELATION,
			},
			wire[:],
		)
		if !testing.expect(t, size > 2) do return false
		request := sqlite_monitor_bench_request(.C_CreateAsset, wire[2:size], MONITOR_BENCH_REVISION)
		id := u64(group * (MONITOR_BENCH_INSTANCES + 1) + 1)
		{
			output := db.Command_Output {
				limit = MONITOR_BENCH_OUTPUT_LIMIT,
			}
			defer db.destroy_command_output(&output)
			if !testing.expect_value(t, nrc.sqlite_execute_command(store, &request, &output), sql.OK) do return false
			if output.count > 0 && pr.get_opcode(output.frames[0].payload) == .S_ErrorResponse {
				rejected, parse_err := pr.parseErrorResponseMessage(output.frames[0].payload)
				return testing.expectf(
					t,
					false,
					"create monitor group %d at N=%d rejected: %s (parse: %v; preview: %s)",
					group,
					n,
					string(rejected.error_msg),
					parse_err,
					preview,
				)
			}
			if !testing.expectf(t, output.count == 2, "create monitor group %d at N=%d returned %d frames", group, n, output.count) do return false
			created, err := pr.parseAssetCreatedMessage(output.frames[0].payload)
			if !testing.expectf(
				t,
				err == nil && created.asset.asset_id == id && created.asset.asset_type == .Monitor,
				"create monitor group %d at N=%d: expected Monitor %d, got %v %d (parse: %v)",
				group,
				n,
				id,
				created.asset.asset_type,
				created.asset.asset_id,
				err,
			) {
				return false
			}
		}
		if group < groups {
			for sequence in 1 ..= (group == 0 ? 1 : 2) {
				rows: [MONITOR_BENCH_INSTANCES]pr.Monitor_Observation
				for &row, i in rows do row = {identities[i], sequence == 1 ? 1 : 0, 42.25}
				size = pr.serializeApplyMonitorRunRequest(
					{
						correlation_id = MONITOR_BENCH_CORRELATION,
						monitor_id = id,
						revision = MONITOR_BENCH_REVISION,
						sequence = u64(sequence),
						observations = rows[:],
					},
					wire[:],
				)
				if !testing.expect(t, size > 2) do return false
				request = sqlite_monitor_bench_request(.C_ApplyMonitorRun, wire[2:size], run_epoch + MONITOR_BENCH_OPENED + i64(group + sequence - 1))
				output := db.Command_Output {
					limit = MONITOR_BENCH_OUTPUT_LIMIT,
				}
				defer db.destroy_command_output(&output)
				if !testing.expect_value(t, nrc.sqlite_execute_command(store, &request, &output), sql.OK) do return false
				if !testing.expect_value(t, output.count, MONITOR_BENCH_INSTANCES + 1) do return false
				ack := output.frames[output.count - 1].payload
				seq, _ := endian.get_u64(ack[14:], .Big)
				if !testing.expect(t, pr.get_opcode(ack) == .S_MonitorRunApplied && seq == u64(sequence) && ack[22] == 0) do return false
			}
		}
		if group % 64 == 63 && group != groups {
			if !testing.expect_value(t, db.commit(store), sql.OK) || !testing.expect_value(t, db.begin(store), sql.OK) do return false
		}
	}
	return testing.expect_value(t, db.commit(store), sql.OK)
}

sqlite_monitor_bench_read_request :: proc(kind: Monitor_Bench_Read, body: []byte, n: int, run_epoch: i64) -> db.Request {
	endian.put_u32(body, .Big, MONITOR_BENCH_CORRELATION)
	request: db.Request
	switch kind {
	case .state_sequence, .state_no_run, .state_first, .state_next:
		id := kind == .state_no_run ? u64(n + n / MONITOR_BENCH_INSTANCES + 1) : 1
		endian.put_u64(body[4:], .Big, id)
		length := 12
		if kind == .state_first || kind == .state_next {
			endian.put_u64(body[12:], .Big, kind == .state_next ? MONITOR_BENCH_PAGE : 0)
			endian.put_i64(body[20:], .Big, MONITOR_BENCH_REVISION)
			endian.put_u64(body[28:], .Big, 1)
			endian.put_i64(body[36:], .Big, nrc.nrc_time_unix_nanos())
			length = 44
		}
		request = sqlite_monitor_bench_request(.C_GetMonitorState, body[:length])
	case .history_first, .history_next:
		endian.put_u64(body[4:], .Big, 1)
		if kind == .history_next {
			endian.put_u64(body[12:], .Big, 1) // First accepted run gets capture ID 1.
			endian.put_u64(body[20:], .Big, MONITOR_BENCH_PAGE)
			endian.put_i64(body[28:], .Big, run_epoch + MONITOR_BENCH_OPENED)
		}
		request = sqlite_monitor_bench_request(.C_MonitorHistory, body[:37])
	case .status_workspace, .status_workspace_fresh, .status_filtered, .status_instance_first, .status_instance_next, .status_instance_byte_limit:
		if kind == .status_instance_first || kind == .status_instance_next || kind == .status_instance_byte_limit do endian.put_u64(body[4:], .Big, 1)
		if kind == .status_instance_next do endian.put_u64(body[12:], .Big, MONITOR_BENCH_PAGE)
		endian.put_i64(body[21:], .Big, run_epoch + (1_000_000 if kind == .status_workspace_fresh else 10_000_000))
		body[29] = MONITOR_BENCH_PAGE
		length := 31
		if kind == .status_filtered {
			body[31] = 1 // Problem status, plus a case-insensitive name match.
			length = 32 + copy(body[32:], "recovered")
		}
		request = sqlite_monitor_bench_request(.C_QueryMonitorStatus, body[:length])
	case .incidents_first, .incidents_cross_priority:
		if kind == .incidents_cross_priority {
			endian.put_i64(body[4:], .Big, run_epoch + MONITOR_BENCH_OPENED)
			endian.put_u64(body[12:], .Big, 2) // The oldest/lowest-ID firing episode.
			body[21] = 1
		}
		body[20] = MONITOR_BENCH_PAGE
		request = sqlite_monitor_bench_request(.C_ListIncidents, body[:22])
	case .open_first, .open_next:
		if kind == .open_next do endian.put_u64(body[4:], .Big, MONITOR_BENCH_PAGE)
		body[12] = MONITOR_BENCH_PAGE
		request = sqlite_monitor_bench_request(.C_ListOpenIncidents, body[:13])
	}
	return request
}

sqlite_monitor_bench_validate :: proc(kind: Monitor_Bench_Read, request: db.Request, frame: []byte, n: int, run_epoch: i64) -> bool {
	if len(frame) < 6 do return false
	correlation, _ := endian.get_u32(frame[2:], .Big)
	if correlation != MONITOR_BENCH_CORRELATION do return false
	opcode := pr.get_opcode(frame)
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil do return false
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	switch kind {
	case .state_sequence, .state_no_run, .state_first, .state_next, .history_first, .history_next:
		if opcode != .S_MonitorState || len(frame) < 30 do return false
		id, _ := endian.get_u64(frame[6:], .Big)
		revision, _ := endian.get_i64(frame[14:], .Big)
		sequence, _ := endian.get_u64(frame[22:], .Big)
		want_id := kind == .state_no_run ? u64(n + n / MONITOR_BENCH_INSTANCES + 1) : 1
		if id != want_id || revision != MONITOR_BENCH_REVISION || sequence != (kind == .state_no_run ? 0 : 1) do return false
		if kind == .state_sequence || kind == .state_no_run do return len(frame) == 30
		history := kind == .history_first || kind == .history_next
		continued := kind == .state_next || kind == .history_next
		row_size :: 26 // 19 fixed bytes, plus seven ASCII bytes (host-NN).
		if len(frame) != 56 + MONITOR_BENCH_PAGE * row_size + (history ? 9 : 0) do return false
		next, _ := endian.get_u64(frame[46:], .Big)
		count, _ := endian.get_u16(frame[54:], .Big)
		if count != MONITOR_BENCH_PAGE || next != (continued ? 2 * MONITOR_BENCH_PAGE : MONITOR_BENCH_PAGE) do return false
		if history {
			at, _ := endian.get_i64(frame[30:], .Big)
			capture, _ := endian.get_u64(frame[len(frame) - 9:], .Big)
			if at != run_epoch + MONITOR_BENCH_OPENED || capture != 1 || frame[len(frame) - 1] != 0 do return false
		} else {
			at, _ := endian.get_i64(frame[30:], .Big)
			requested, _ := endian.get_i64(request.body[36:], .Big)
			if at != requested do return false
		}
		for i in 0 ..< MONITOR_BENCH_PAGE {
			row := frame[56 + i * row_size:][:row_size]
			instance, _ := endian.get_u64(row, .Big)
			identity_len, _ := endian.get_u16(row[8:], .Big)
			want_instance := i + 1 + (continued ? MONITOR_BENCH_PAGE : 0)
			// Failing at capture time, expired now.
			if instance != u64(want_instance) ||
			   identity_len != 7 ||
			   string(row[10:17]) != fmt.aprintf("host-%02d", want_instance) ||
			   row[17] != (history ? 1 : 2) {
				return false
			}
		}
	case .status_instance_byte_limit:
		page: nrc.Monitor_Status_Page
		if opcode != .S_MonitorStatusPage || json.unmarshal(frame[6:], &page) != nil || page.version != 1 || page.monitor_id != "1" ||
		   len(frame) < 110_000 || len(frame) > 120_000 || len(page.rows) == 0 || len(page.rows) >= MONITOR_BENCH_PAGE || !page.has_more || page.cursor_rank != 0 ||
		   page.cursor_id != page.rows[len(page.rows) - 1].id {
			return false
		}
		for row, i in page.rows {
			if row.id != fmt.aprintf("%d", i + 1) || row.status != "firing" || len(row.identity) != 4096 ||
			   row.identity[:2] != fmt.aprintf("%02d", i + 1) || strings.count(row.identity, "\"") != 4094 {
				return false
			}
		}
		fmt.printf("SQLITE_MONITORING_PAGE,status_instance_byte_limit,%d,%d,%d\n", n, len(page.rows), len(frame))
	case .status_workspace, .status_workspace_fresh, .status_filtered, .status_instance_first, .status_instance_next:
		page: nrc.Monitor_Status_Page
		if opcode != .S_MonitorStatusPage ||
		   json.unmarshal(frame[6:], &page) != nil ||
		   page.version != 1 ||
		   len(page.rows) != MONITOR_BENCH_PAGE ||
		   !page.has_more ||
		   page.cursor_id != page.rows[MONITOR_BENCH_PAGE - 1].id {
			return false
		}
		if kind == .status_workspace_fresh && page.cursor_rank != 6 do return false
		for row, i in page.rows {
			if kind == .status_workspace_fresh {
				// One firing group, then the group with no runs, then healthy groups.
				group := 0 if i == 0 else (n / MONITOR_BENCH_INSTANCES if i == 1 else i - 1)
				rank := 0 if i == 0 else (4 if i == 1 else 6)
				status := "firing" if i == 0 else ("unknown" if i == 1 else "healthy")
				counts: [9]u64
				if i != 1 do counts[rank] = MONITOR_BENCH_INSTANCES
				if row.id != fmt.aprintf("%d", group * (MONITOR_BENCH_INSTANCES + 1) + 1) ||
				   row.monitor_id != row.id || row.status != status || row.counts != counts {
					return false
				}
			} else if kind == .status_workspace || kind == .status_filtered {
				group := i + (kind == .status_filtered ? 1 : 0)
				id, ok := strconv.parse_u64(row.id)
				if !ok ||
				   id != u64(group * (MONITOR_BENCH_INSTANCES + 1) + 1) ||
				   row.monitor_id != row.id ||
				   row.status != (group == 0 ? "firing" : "no_data") ||
				   row.counts[group == 0 ? 0 : 3] != MONITOR_BENCH_INSTANCES {
					return false
				}
			} else {
				instance := i + 1 + (kind == .status_instance_next ? MONITOR_BENCH_PAGE : 0)
				if row.id != fmt.aprintf("%d", instance) ||
				   row.identity != fmt.aprintf("host-%02d", instance) ||
				   row.status != "firing" ||
				   !row.incident_open ||
				   row.incident_id != fmt.aprintf("%d", instance + 1) {
					return false
				}
			}
		}
	case .incidents_first, .incidents_cross_priority:
		page: nrc.Incident_Page
		firing := kind == .incidents_first
		if opcode != .S_IncidentPage ||
		   json.unmarshal(frame[6:], &page) != nil ||
		   page.version != 1 ||
		   len(page.rows) != MONITOR_BENCH_PAGE ||
		   !page.has_more ||
		   page.cursor_priority != (firing ? 1 : 0) ||
		   page.cursor_id != page.rows[MONITOR_BENCH_PAGE - 1].id {
			return false
		}
		last_group := n / MONITOR_BENCH_INSTANCES - 1
		first_id := firing ? MONITOR_BENCH_INSTANCES + 1 : n + n / MONITOR_BENCH_INSTANCES
		for row, i in page.rows {
			record: nrc.Incident_Record
			if row.id != fmt.aprintf("%d", first_id - i) ||
			   row.payload != fmt.aprintf("host-%02d", MONITOR_BENCH_INSTANCES - i) ||
			   json.unmarshal(transmute([]byte)row.preview, &record) != nil ||
			   record.status != (firing ? "firing" : "recovered") ||
			   record.opened_at != fmt.aprintf("%d", run_epoch + MONITOR_BENCH_OPENED + i64(firing ? 0 : last_group)) {
				return false
			}
		}
	case .open_first, .open_next:
		page: nrc.Open_Incident_Page
		cursor := kind == .open_next ? MONITOR_BENCH_PAGE : 0
		if opcode != .S_OpenIncidentPage ||
		   json.unmarshal(frame[6:], &page) != nil ||
		   page.version != 1 ||
		   len(page.rows) != MONITOR_BENCH_PAGE ||
		   !page.has_more ||
		   page.cursor_id != fmt.aprintf("%d", cursor + MONITOR_BENCH_PAGE) {
			return false
		}
		for row, i in page.rows {
			record: nrc.Incident_Record
			if row.id != fmt.aprintf("%d", cursor + i + 2) ||
			   json.unmarshal(transmute([]byte)row.preview, &record) != nil ||
			   record.status != "firing" ||
			   record.instance_id != fmt.aprintf("%d", cursor + i + 1) {
				return false
			}
		}
	}
	return true
}

// Alternate assignment on the same firing incident so every sample modifies
// the record and appends technical history. Each command has its own FULL/WAL
// commit; validation reads the final revision and assignee on the reader lane.
sqlite_monitor_bench_assign_once :: proc(writer: ^db.Store, revision: i64) -> bool {
	wire: [64]byte
	assignee := revision % 2 == 0 ? "alice" : "bobby"
	size := pr.serializeActOnIncidentRequest(
		{correlation_id = MONITOR_BENCH_CORRELATION, incident_id = 2, revision = revision, action = 1, assignee = assignee},
		wire[:],
	)
	if size <= 2 do return false
	request := sqlite_monitor_bench_request(.C_ActOnIncident, wire[2:size], revision + 1)
	output := db.Command_Output {
		limit = MONITOR_BENCH_OUTPUT_LIMIT,
	}
	defer db.destroy_command_output(&output)
	if sqlite_monitor_bench_commit(writer, &request, &output) != sql.OK || output.count != 2 do return false
	ack := output.frames[1].payload
	if len(ack) != 23 || pr.get_opcode(ack) != .S_IncidentActionApplied || ack[22] != 0 do return false
	id, _ := endian.get_u64(ack[6:], .Big)
	updated, _ := endian.get_i64(ack[14:], .Big)
	return id == 2 && updated == revision + 1
}

sqlite_monitor_bench_assign :: proc(t: ^testing.T, writer, reader: ^db.Store, n: int, run_epoch: i64) -> bool {
	revision := run_epoch + MONITOR_BENCH_OPENED
	pilot_rounds :: 32
	accepted := 0
	start := clock.now_monotonic()
	for i in 0 ..< pilot_rounds do accepted += int(sqlite_monitor_bench_assign_once(writer, revision + i64(i)))
	pilot := max(i64(time.diff(start, clock.now_monotonic())), 1)
	if !testing.expect_value(t, accepted, pilot_rounds) do return false
	revision += pilot_rounds
	rounds := max(1, int(600_000_000 * pilot_rounds / pilot))
	accepted = 0
	start = clock.now_monotonic()
	for i in 0 ..< rounds do accepted += int(sqlite_monitor_bench_assign_once(writer, revision + i64(i)))
	elapsed := i64(time.diff(start, clock.now_monotonic()))
	if !testing.expect_value(t, accepted, rounds) do return false
	last := revision + i64(rounds)
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return false
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	asset, found, rc := nrc.sqlite_read_asset(reader, MONITOR_BENCH_WORKSPACE, "checker", 2, true)
	record: nrc.Incident_Record
	if !testing.expect(
		t,
		rc == sql.OK &&
		found &&
		asset.updated_at == last &&
		json.unmarshal(asset.preview, &record) == nil &&
		record.status == "firing" &&
		record.assigned_to == ((last - 1) % 2 == 0 ? "alice" : "bobby"),
	) {
		return false
	}
	fmt.printf("SQLITE_MONITORING,incident_assign_commit,%d,%d,%d\n", n, rounds, elapsed)
	return true
}
