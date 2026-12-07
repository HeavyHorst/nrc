package sqlite_bench

import nrc "../.."

import "../../clock"
import "core:fmt"
import "core:testing"
import "core:time"
import pr "../../protocol"
import sql "../../sqlite"
import db "../../workspace_db"

sqlite_write_bench_count :: proc(t: ^testing.T, reader: ^db.Store, query: cstring, workspace: string, args: []nrc.SQLite_Projection_Value, want: i64) -> bool {
	s, rc := nrc.sqlite_chronicle_statement(reader, query, workspace, args)
	if !testing.expect_value(t, rc, sql.OK) do return false
	defer sql.finalize(s)
	if !testing.expect_value(t, sql.step(s), sql.ROW) do return false
	got := sql.column_int64(s, 0)
	return testing.expectf(t, got == want, "%s: expected %d, got %d", string(query), want, got)
}

sqlite_write_bench_floor :: proc(reader: ^db.Store, domain: string) -> u64 {
	s: ^sql.Statement
	assert(sql.prepare_v2(reader.db, "SELECT high_water FROM sequences WHERE domain=CAST(?1 AS TEXT)", -1, &s, nil) == sql.OK)
	defer sql.finalize(s)
	assert(sql.bind_bytes(s, 1, transmute([]byte)domain) == sql.OK)
	if sql.step(s) == sql.DONE do return 0
	floor, rc := sql.column_id(s, 0)
	assert(rc == sql.OK)
	return floor
}

sqlite_write_bench_history :: proc(t: ^testing.T, reader: ^db.Store, workspace: string, kind: i64, first, last: u64, action: string, want: i64) -> bool {
	return sqlite_write_bench_count(
		t,
		reader,
		`SELECT count(*) FROM history WHERE workspace=?1 AND entity_kind=?2
 AND entity_id BETWEEN ?3 AND ?4 AND json_extract(CAST(body AS TEXT),'$.action')=CAST(?5 AS TEXT)`,
		workspace,
		{kind, first, last, action},
		want,
	)
}

SQLite_Asset_Projection_Bench_Case :: struct {
	label:           string,
	kind:            pr.AssetType,
	preview:         [2]string,
	total, matches:  cstring,
	projection_rows: i64,
}

sqlite_assets_bench_projections :: proc(t: ^testing.T, store, reader: ^db.Store, n: int) -> bool {
	workspace :: ASSETS_HISTORY_BENCH_WORKSPACE
	files := [2][2]pr.Attachment {
		{{file_id = transmute([]byte)string("old"), filename = transmute([]byte)string("old.txt"), size = 23}, {}},
		{
			{file_id = transmute([]byte)string("new"), filename = transmute([]byte)string("new.txt"), size = 42},
			{file_id = transmute([]byte)string("extra"), filename = transmute([]byte)string("extra.txt"), size = 53},
		},
	}
	fixtures := [?]SQLite_Asset_Projection_Bench_Case {
		{
			"asset_attachments",
			.File,
			{`{"title":"Benchmark"}`, `{"title":"Benchmark"}`},
			"SELECT count(*) FROM asset_attachments WHERE workspace=?1 AND asset_id=?2",
			"SELECT count(*) FROM asset_attachments WHERE workspace=?1 AND asset_id=?2 AND file_id=?3 AND size=?4",
			1,
		},
		{
			"appointment",
			.Appointment,
			{
				`{"version":2,"title":"First","start_at":"1792404000000000000","end_at":"1792407600000000000","timezone":"UTC","repeat":"weekly","weekdays":[1,3],"until":"","participants":["bob"],"conference":"nrc","exceptions":[],"assignee":"alice","project":"old"}`,
				`{"version":2,"title":"Second","start_at":"1792404000000000000","end_at":"1792407600000000000","timezone":"UTC","repeat":"weekly","weekdays":[1,3],"until":"","participants":["carol"],"conference":"nrc","exceptions":[],"assignee":"alice","project":"new"}`,
			},
			"SELECT count(*) FROM appointment_metadata WHERE workspace=?1 AND asset_id=?2",
			"SELECT count(*) FROM appointment_metadata WHERE workspace=?1 AND asset_id=?2 AND project=?3 AND start_at=1792404000000000000",
			1,
		},
		{
			"slice",
			.Slice,
			{`{"version":1,"name":"old"}`, `{"version":1,"name":"new"}`},
			"SELECT count(*) FROM slice_metadata WHERE workspace=?1 AND asset_id=?2",
			"SELECT count(*) FROM slice_metadata WHERE workspace=?1 AND asset_id=?2 AND name=?3",
			1,
		},
		{
			"customer_contact",
			.CustomerContact,
			{
				`{"version":1,"title":"Old","email":"old@example.test","archived":false}`,
				`{"version":1,"title":"New","email":"new@example.test","archived":true}`,
			},
			"SELECT count(*) FROM customer_metadata WHERE workspace=?1 AND asset_id=?2",
			"SELECT count(*) FROM customer_metadata WHERE workspace=?1 AND asset_id=?2 AND email=?3 AND archived=?4 AND active_contact=1-?4 AND instr(search_text,?3)>0",
			1,
		},
		{
			"monitor",
			.Monitor,
			{
				`{"version":1,"name":"HTTP","evaluator":"checker","enabled":true,"interval_ns":60,"timeout_ns":10,"failures":2,"recoveries":2,"missing":3,"webhooks":["old"]}`,
				`{"version":1,"name":"HTTP","evaluator":"checker","enabled":false,"interval_ns":60,"timeout_ns":10,"failures":2,"recoveries":2,"missing":3,"webhooks":["new"]}`,
			},
			"SELECT count(*) FROM monitor_delivery_lanes WHERE workspace=?1 AND monitor_id=?2",
			"SELECT count(*) FROM monitor_delivery_lanes WHERE workspace=?1 AND monitor_id=?2 AND route=?3 AND configured=1 AND lost=0",
			1,
		},
	}
	// Replace a fixed share of the n canonical rows with a warm mix of the
	// relevant projections. Keep the same n-row background for all cases.
	assert(db.begin(store) == sql.OK)
	for i in 0 ..< n / 2 {
		id := u64(n - i)
		f := fixtures[i % len(fixtures)]
		payload := f.kind == .Monitor ? `{"kind":"http"}` : ""
		assert(nrc.sqlite_chronicle_execute(store, "DELETE FROM assets WHERE workspace=?1 AND id=?2", workspace, {id}) == sql.OK)
		a := pr.Asset {
			asset_id        = id,
			asset_type      = f.kind,
			owner           = transmute([]byte)string("alice"),
			preview         = transmute([]byte)f.preview[0],
			payload         = transmute([]byte)payload,
			payload_raw_len = u32(len(payload)),
			attachments     = f.kind == .File ? files[0][:1] : nil,
		}
		assert(nrc.sqlite_put_asset(store, workspace, &a, insert_only = true) == sql.OK)
	}
	assert(db.commit(store) == sql.OK)
	next := sqlite_write_bench_floor(reader, "asset") + 1
	for f in fixtures {
		elapsed: [3]i64
		rounds := 0
		for min(elapsed[0], elapsed[1], elapsed[2]) < 600_000_000 {
			for phase in 0 ..< 3 {
				preview := f.preview[min(phase, 1)]
				payload := f.kind == .Monitor ? `{"kind":"http"}` : ""
				attachments := f.kind == .File ? files[min(phase, 1)][:min(phase + 1, 2)] : nil
				wire: [1024]byte
				length: int
				switch phase {
				case 0:
					length = pr.serializeCreateAssetRequest(
						{
							asset_type = f.kind,
							preview = transmute([]byte)preview,
							payload = transmute([]byte)payload,
							payload_raw_len = u32(len(payload)),
							attachments = attachments,
							correlation_id = 74,
						},
						wire[:],
					)
				case 1:
					length = pr.serializeUpdateAssetRequest(
						{
							asset_id = next,
							preview = transmute([]byte)preview,
							payload = transmute([]byte)payload,
							payload_raw_len = u32(len(payload)),
							attachments = attachments,
							correlation_id = 74,
						},
						wire[:],
					)
				case 2:
					length = pr.serializeDeleteAssetRequest(0, next, wire[:], 74)
				}
				assert(length > 2)
				at := i64(next) * 3 + i64(phase)
				request := db.Request {
					opcode    = pr.get_opcode(wire[:length]),
					workspace = workspace,
					actor     = "alice",
					subject   = "bench",
					timestamp = at,
					body      = wire[2:length],
				}
				output := db.Command_Output {
					limit = 256 * 1024,
				}
				defer db.destroy_command_output(&output)
				start := clock.now_monotonic()
				assert(db.begin(store) == sql.OK)
				assert(nrc.sqlite_execute_task_command(store, &request, &output) == sql.OK)
				assert(db.commit(store) == sql.OK)
				if rounds > 0 do elapsed[phase] += i64(time.diff(start, clock.now_monotonic()))
				live := phase < 2 || f.kind == .Monitor
				opcodes := [3]pr.Opcode{.S_AssetCreated, .S_AssetUpdated, .S_AssetDeleted}
				if phase == 2 && live {opcodes[2] = .S_ErrorResponse}
				if !testing.expect(t, output.count > 0 && pr.get_opcode(output.frames[0].payload) == opcodes[phase], f.label) do return false
				if phase == 2 && live {
					e, err := pr.parseErrorResponseMessage(output.frames[0].payload)
					if !testing.expect(t, err == nil && e.correlation_id == 74 && string(e.error_msg) == "Monitoring records cannot be deleted; disable the monitor instead") do return false
				}
				if !sqlite_write_bench_count(t, reader, "SELECT count(*) FROM assets WHERE workspace=?1 AND id=?2", workspace, {next}, live ? 1 : 0) do return false
				if live && !sqlite_write_bench_count(t, reader, "SELECT count(*) FROM assets WHERE workspace=?1 AND id=?2 AND asset_type=?3 AND preview=?4 AND updated_at=?5", workspace, {next, i64(f.kind), preview, phase == 2 ? at - 1 : at}, 1) do return false
				if !sqlite_write_bench_count(t, reader, f.total, workspace, {next}, live ? (f.kind == .File ? i64(len(attachments)) : f.projection_rows) : 0) do return false
				if f.kind == .Appointment {
					if !sqlite_write_bench_count(t, reader, "SELECT count(*) FROM appointment_people WHERE workspace=?1 AND asset_id=?2", workspace, {next}, live ? 2 : 0) do return false
					if live && !sqlite_write_bench_count(t, reader, "SELECT count(*) FROM appointment_people WHERE workspace=?1 AND asset_id=?2 AND person=?3", workspace, {next, phase == 0 ? "bob" : "carol"}, 1) do return false
				}
				if live {
					value := phase == 0 ? "old" : "new"
					#partial switch f.kind {
					case .File:
						for a in attachments {
							if !sqlite_write_bench_count(t, reader, f.matches, workspace, {next, string(a.file_id), a.size}, 1) do return false
						}
					case .CustomerContact:
						if !sqlite_write_bench_count(t, reader, f.matches, workspace, {next, phase == 0 ? "old@example.test" : "new@example.test", i64(min(phase, 1))}, 1) do return false
					case:
						if !sqlite_write_bench_count(t, reader, f.matches, workspace, {next, value}, 1) do return false
					}
				}
				action := [3]string{"created", "updated", "deleted"}
				if !sqlite_write_bench_history(t, reader, workspace, 2, next, next, action[phase], phase == 2 && live ? 0 : 1) do return false
			}
			if f.kind == .Monitor {
				// Monitor deletion is forbidden. Reclaim the disposable benchmark
				// row outside timing so each round has the same live cardinality.
				assert(db.begin(store) == sql.OK)
				assert(nrc.sqlite_chronicle_execute(store, "DELETE FROM monitor_delivery_lanes WHERE workspace=?1 AND monitor_id=?2", workspace, {next}) == sql.OK)
				assert(nrc.sqlite_chronicle_execute(store, "DELETE FROM assets WHERE workspace=?1 AND id=?2", workspace, {next}) == sql.OK)
				assert(db.commit(store) == sql.OK)
			}
			rounds += 1
			next += 1
		}
		labels := [3]string{"create", "update", "delete"}
		if f.kind == .Monitor {labels[1], labels[2] = "disable_rotate_route", "delete_rejected"}
		for label, i in labels do fmt.printf("SQLITE_ASSETS_WRITE,%s_%s,%d,0,%d,%d\n", label, f.label, n, rounds - 1, elapsed[i])
	}
	return true
}

// Both wire operations are CreateAsset, but a hit in the singleton or name
// lookup takes a different path from inserting a new record.
sqlite_assets_bench_special_creates :: proc(t: ^testing.T, store, reader: ^db.Store, n: int) -> bool {
	workspace :: ASSETS_HISTORY_BENCH_WORKSPACE
	correlation :: 74
	base := sqlite_write_bench_floor(reader, "asset")
	assert(db.begin(store) == sql.OK)
	for i in 1 ..= n {
		name_buf: [32]byte
		name := fmt.bprintf(name_buf[:], "BENCH-ROOM-%06d", i)
		asset := pr.Asset {
			asset_id   = base + u64(i),
			asset_type = .RoomMapping,
			preview    = transmute([]byte)name,
		}
		assert(nrc.sqlite_put_asset(store, workspace, &asset, insert_only = true) == sql.OK)
	}
	assert(db.commit(store) == sql.OK)
	if !sqlite_write_bench_count(t, reader, "SELECT count(*) FROM room_mappings WHERE workspace=?1", workspace, nil, i64(n)) do return false
	for kind in ([2]pr.AssetType{.RoomMapping, .Agenda}) {
		room := kind == .RoomMapping
		previews := [2]string{" #special-room ", "SPECIAL-ROOM"} if room else [2]string{"Initial agenda", "New agenda"}
		labels := [2]string{"create_room_mapping", "reuse_room_mapping"} if room else [2]string{"create_agenda", "replace_agenda"}
		elapsed: [2]i64
		rounds: [2]int
		for iteration := 0; min(elapsed[0], elapsed[1]) < 600_000_000; iteration += 1 {
			asset_id: u64
			for preview, phase in previews {
				at := i64(2 * iteration + phase + 1)
				wire: [128]byte
				length := pr.serializeCreateAssetRequest({asset_type = kind, preview = transmute([]byte)preview, correlation_id = correlation}, wire[:])
				assert(length > 2)
				request := db.Request {
					opcode    = .C_CreateAsset,
					workspace = workspace,
					actor     = "alice",
					timestamp = at,
					body      = wire[2:length],
				}
				reuse := room && phase == 1
				// The idempotent hit leaves the fixture untouched, so sample it
				// repeatedly without doing thousands of unrelated durable creates.
				for {
					output := db.Command_Output {
						limit = 256 * 1024,
					}
					defer db.destroy_command_output(&output)
					start := clock.now_monotonic()
					assert(db.begin(store) == sql.OK)
					assert(nrc.sqlite_execute_task_command(store, &request, &output) == sql.OK)
					assert(db.commit(store) == sql.OK)
					if iteration != 0 && elapsed[phase] < 600_000_000 {
						elapsed[phase] += i64(time.diff(start, clock.now_monotonic()))
						rounds[phase] += 1
					}
					if !testing.expect_value(t, output.count, reuse ? 1 : 2) do return false
					asset: pr.Asset
					if room || phase == 0 {
						msg, err := pr.parseAssetCreatedMessage(output.frames[0].payload)
						if !testing.expect(t, err == nil && msg.correlation_id == correlation) do return false
						asset = msg.asset
					} else {
						msg, err := pr.parseAssetUpdatedMessage(output.frames[0].payload)
						if !testing.expect(t, err == nil && msg.correlation_id == correlation) do return false
						asset = msg.asset
					}
					if phase == 0 do asset_id = asset.asset_id
					if !testing.expect(t, asset_id > base + u64(n) && asset.asset_id == asset_id && asset.asset_type == kind) do return false
					if room {
						if !sqlite_write_bench_count(t, reader, "SELECT count(*) FROM room_mappings WHERE workspace=?1 AND asset_id=?2 AND name=?3 AND conversation_id=?4", workspace, {asset_id, previews[1], u64(nrc.make_room_mapping_conv_id(workspace, previews[1]))}, 1) do return false
					} else if !sqlite_write_bench_count(t, reader, "SELECT count(*) FROM assets WHERE workspace=?1 AND id=?2 AND preview=?3 AND updated_at=?4", workspace, {asset_id, preview, at}, 1) do return false
					if !reuse || iteration == 0 || elapsed[phase] >= 600_000_000 do break
				}
			}
			if !sqlite_write_bench_history(t, reader, workspace, 2, asset_id, asset_id, "created", 1) ||
			   !sqlite_write_bench_history(t, reader, workspace, 2, asset_id, asset_id, "updated", room ? 0 : 1) {
				return false
			}
			assert(nrc.sqlite_chronicle_execute(store, "DELETE FROM assets WHERE workspace=?1 AND id=?2", workspace, {asset_id}) == sql.OK)
		}
		for label, i in labels do fmt.printf("SQLITE_ASSETS_WRITE,%s,%d,0,%d,%d\n", label, n, rounds[i], elapsed[i])
	}
	return true
}
