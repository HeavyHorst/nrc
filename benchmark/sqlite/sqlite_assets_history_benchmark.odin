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

ASSETS_HISTORY_BENCH_WORKSPACE :: "bench-assets"
ASSETS_HISTORY_BENCH_CORRELATION :: 74
ASSETS_HISTORY_BENCH_PAGE :: 16
ASSETS_HISTORY_BENCH_DOCUMENTS :: 40
ASSETS_HISTORY_BENCH_PAYLOAD :: "bench\x00asset"

// Warm repeated executor commands against the normal file-backed store; no
// worker queue or socket time. n is both the asset count and the event count.
@(test)
benchmark_sqlite_assets_history :: proc(t: ^testing.T) {
	sqlite_assets_bench_sizes(t, "BENCH_SQLITE_ASSETS_HISTORY", false)
}

@(test)
benchmark_sqlite_asset_writes :: proc(t: ^testing.T) {
	sqlite_assets_bench_sizes(t, "BENCH_SQLITE_ASSET_WRITES", true)
}

sqlite_assets_bench_sizes :: proc(t: ^testing.T, flag: string, writes: bool) {
	enabled := os.get_env(flag, context.allocator)
	defer delete(enabled)
	if enabled != "1" do return
	base := os.get_env("BENCH_SQLITE_DIR", context.allocator)
	defer delete(base)
	fmt.println(writes ? "suite,case,assets,children,rounds,elapsed_ns" : "suite,case,assets,events,rounds,elapsed_ns")
	for n in ([3]int{1000, 10000, 100000}) {
		if COMPARE && n > COMPARE_MAX do break
		dir, err := os.make_directory_temp(base, "nrc-sqlite-assets-history-bench-*", context.allocator)
		if !testing.expect(t, err == nil) do return
		defer {os.remove_all(dir); delete(dir)}
		name := fmt.aprintf("%s/shard.sqlite3", dir)
		defer delete(name)
		path := strings.clone_to_cstring(name)
		defer delete(path)
		store, rc := db.open(path, create = true)
		if !testing.expect_value(t, rc, sql.OK) do return
		defer db.close(&store)
		sqlite_assets_history_bench_seed(&store, n)
		if COMPARE {
			if !sqlite_assets_bench_pages(t, &store, n) do return
			continue
		}
		if writes {
			reader, reader_rc := db.open(path, read_only = true)
			if !testing.expect_value(t, reader_rc, sql.OK) do return
			defer db.close(&reader)
			if !sqlite_assets_bench_projections(t, &store, &reader, n) do return
			if !sqlite_assets_bench_writes(t, &store, &reader, n) do return
			if !sqlite_assets_bench_special_creates(t, &store, &reader, n) do return
			continue
		}
		if !sqlite_assets_bench_reads(t, &store, n) do return
		if !sqlite_assets_bench_pages(t, &store, n) do return
		if !sqlite_assets_bench_history(t, &store, n) do return
	}
}

sqlite_assets_bench_writes :: proc(t: ^testing.T, store, reader: ^db.Store, n: int) -> bool {
	workspace :: ASSETS_HISTORY_BENCH_WORKSPACE
	next := sqlite_write_bench_floor(reader, "asset") + 1
	for fanout in ([3]int{0, 8, n / 100}) {
		elapsed: [3]i64; rounds := 0
		for elapsed[2] < 600_000_000 || (fanout == 0 && min(elapsed[0], elapsed[1]) < 600_000_000) {
			for phase in 0 ..< 3 {
				wire: [256]byte
				payload := transmute([]byte)string("note body")
				preview := transmute([]byte)string(`{"title":"Fixture","project":"bench-a"}`)
				length: int
				switch phase {
				case 0:
					length = pr.serializeCreateAssetRequest(
						{asset_type = .Note, preview = preview, payload = payload, payload_raw_len = u32(len(payload)), correlation_id = 74},
						wire[:],
					)
				case 1:
					preview = transmute([]byte)string(`{"title":"Fixture","project":"bench-b"}`)
					length = pr.serializeUpdateAssetRequest(
						{asset_id = next, preview = preview, payload = payload, payload_raw_len = u32(len(payload)), correlation_id = 74},
						wire[:],
					)
				case 2:
					if fanout > 0 {
						assert(db.begin(store) == sql.OK)
						for j in 1 ..= fanout {
							child := pr.Asset {
								asset_id    = next + u64(j),
								asset_type  = .Document,
								parent_type = .Asset,
								parent_id   = next,
								owner       = transmute([]byte)string("alice"),
							}
							assert(nrc.sqlite_put_asset(store, workspace, &child, insert_only = true) == sql.OK)
						}
						assert(db.advance_floor(store, next + u64(fanout), .Asset) == sql.OK)
						assert(db.commit(store) == sql.OK)
					}
					length = pr.serializeDeleteAssetRequest(0, next, wire[:], 74)
				}
				assert(length > 2)
				request := db.Request {
					opcode    = pr.get_opcode(wire[:length]),
					workspace = workspace,
					actor     = "alice",
					subject   = "bench",
					body      = wire[2:length],
					timestamp = i64(n + rounds * 3 + phase + 1),
				}
				output := db.Command_Output {
					limit = 256 * 1024,
				}
				defer db.destroy_command_output(&output)
				start := clock.now_monotonic()
				assert(db.begin(store) == sql.OK)
				assert(nrc.sqlite_execute_command(store, &request, &output) == sql.OK)
				assert(db.commit(store) == sql.OK)
				elapsed[phase] += i64(time.diff(start, clock.now_monotonic()))
				if !testing.expect(t, output.count > 0) do return false
				switch phase {
				case 0:
					msg, err := pr.parseAssetCreatedMessage(output.frames[0].payload)
					if !testing.expect(t, err == nil && msg.asset.asset_id == next && string(msg.asset.preview) == string(preview)) do return false
					if !sqlite_write_bench_count(t, reader, "SELECT count(*) FROM note_metadata WHERE workspace=?1 AND asset_id=?2 AND project=x'62656e63682d61'", workspace, {next}, 1) do return false
				case 1:
					msg, err := pr.parseAssetUpdatedMessage(output.frames[0].payload)
					if !testing.expect(t, err == nil && msg.asset.asset_id == next && string(msg.asset.preview) == string(preview)) do return false
					if !sqlite_write_bench_count(t, reader, "SELECT count(*) FROM note_metadata WHERE workspace=?1 AND asset_id=?2 AND project=x'62656e63682d62'", workspace, {next}, 1) do return false
				case 2:
					if !sqlite_write_bench_count(t, reader, "SELECT count(*) FROM assets WHERE workspace=?1 AND id BETWEEN ?2 AND ?3", workspace, {next, next + u64(fanout)}, 0) do return false
					if !sqlite_write_bench_count(t, reader, "SELECT count(*) FROM note_metadata WHERE workspace=?1 AND asset_id=?2", workspace, {next}, 0) do return false
					if !sqlite_write_bench_count(t, reader, "SELECT count(*) FROM history WHERE workspace=?1 AND entity_kind=2 AND entity_id BETWEEN ?2 AND ?3 AND json_extract(CAST(body AS TEXT),'$.action')='deleted'", workspace, {next, next + u64(fanout)}, i64(fanout + 1)) do return false
				}
			}
			next += u64(fanout + 1); rounds += 1
		}
		for label, phase in ([3]string{"create_note", "update_note_project", "delete_note"}) {
			if fanout > 0 && phase != 2 do continue
			fmt.printf("SQLITE_ASSETS_WRITE,%s,%d,%d,%d,%d\n", label, n, fanout, rounds, elapsed[phase])
		}
	}
	return true
}

sqlite_assets_history_bench_seed :: proc(store: ^db.Store, n: int) {
	assert(db.begin(store) == sql.OK)
	task := pr.Task {
		id    = 1,
		title = transmute([]byte)string("History task"),
	}
	assert(db.put_task(store, ASSETS_HISTORY_BENCH_WORKSPACE, &task) == sql.OK)
	batch, rc := db.begin_history_batch(store, ASSETS_HISTORY_BENCH_WORKSPACE, u64(n))
	assert(rc == sql.OK)
	defer sql.finalize(batch.insert)
	// A bounded legacy list and eight background facet names. Hot project/tag
	// matches are spaced across the workspace, so their count stays ~40.
	for i in 1 ..= n {
		kind: pr.AssetType = .Document
		owner, preview, payload := "alice", `{}`, ASSETS_HISTORY_BENCH_PAYLOAD
		preview_buf: [128]byte
		if i == 41 || i == 42 {
			kind, owner = .Reminder, i == 41 ? "alice" : "bob"
			preview = `{"visibility":"personal"}`
			payload = preview
		} else if i > 42 {
			kind = .Note
			project_buf, tag_buf: [16]byte
			project := i % (n / 40) == 0 ? "hot" : fmt.bprintf(project_buf[:], "p%d", i % 8)
			tag := i % (n / 40) == 1 ? "hot" : fmt.bprintf(tag_buf[:], "t%d", i % 8)
			// Odin treats an opening brace in format strings as a substitution.
			preview = fmt.bprintf(preview_buf[:], `%s"title":"Bench note","project":"%s","tags":["%s"]}`, "{", project, tag)
		}
		asset := pr.Asset {
			asset_id        = u64(i),
			asset_type      = kind,
			owner           = transmute([]byte)owner,
			preview         = transmute([]byte)preview,
			payload         = transmute([]byte)payload,
			payload_raw_len = u32(len(payload)),
			created_at      = i64(i / 4),
			updated_at      = i64(i / 4), // Deliberate timestamp ties exercise the ID tie-break.
		}
		assert(nrc.sqlite_put_asset(store, ASSETS_HISTORY_BENCH_WORKSPACE, &asset, insert_only = true) == sql.OK)
	}
	fields := [1]string{"preview"}
	for i in 1 ..= n {
		// One asset's scope exercises direct writes and both edge endpoint
		// arms. Other public rows refer to a spread of live assets.
		entity := db.History_Reference{2, u64(i <= 43 ? 44 : i)}
		source, target: db.History_Reference
		owner := ""
		id_buf, source_buf, target_buf: [24]byte
		event := pr.History_Event {
			timestamp   = "100",
			actor_id    = "bench",
			actor_name  = "alice",
			entity_type = "asset",
			action      = "updated",
			fields      = fields[:],
		}
		switch i % 8 {
		case 0:
			entity.id = 43
		case 1, 2:
			entity = {3, 1}
			source, target = {2, 43}, {2, 44}
			if i % 8 == 2 do source, target = target, source
			event.entity_type, event.action, event.fields = "edge", "created", nil
			event.source_type, event.target_type = "asset", "asset"
			event.source_id = fmt.bprintf(source_buf[:], "%d", source.id)
			event.target_id = fmt.bprintf(target_buf[:], "%d", target.id)
		case 3, 4:
			entity = {3, 2}
			source, target = {1, 1}, {2, 44}
			event.entity_type, event.action, event.fields = "edge", "deleted", nil
			event.source_type, event.source_id, event.target_type, event.target_id = "task", "1", "asset", "44"
			if i % 8 == 4 {
				source, target = target, source
				event.source_type, event.source_id, event.target_type, event.target_id = "asset", "44", "task", "1"
			}
		case 5:
			entity = {1, 1}
			event.entity_type = "task"
		case 6, 7:
			entity.id = i % 8 == 6 ? 41 : 42
			owner = i % 8 == 6 ? "alice" : "bob"
			event.actor_name = owner
		}
		event.entity_id = fmt.bprintf(id_buf[:], "%d", entity.id)
		assert(db.append_history_event(store, ASSETS_HISTORY_BENCH_WORKSPACE, event, entity, source, target, owner, &batch) == sql.OK)
	}
	assert(batch.remaining == 0 && db.commit(store) == sql.OK)
}

sqlite_assets_history_bench_read :: proc(t: ^testing.T, store: ^db.Store, request: ^db.Request, output: ^db.Command_Output) -> bool {
	if !testing.expect_value(t, db.begin(store), sql.OK) do return false
	if !testing.expect_value(t, nrc.sqlite_execute_command(store, request, output), sql.OK) {
		db.rollback(store)
		return false
	}
	return testing.expect_value(t, db.commit(store), sql.OK) && testing.expect_value(t, output.count, 1)
}

sqlite_assets_history_bench_time :: proc(t: ^testing.T, store: ^db.Store, request: ^db.Request, label: string, n: int) -> bool {
	expected := sqlite_graph_bench_once(store, request)
	if !testing.expect(t, expected != 0) do return false
	pilot_rounds := 1
	pilot: i64
	for {
		start := clock.now_monotonic()
		for _ in 0 ..< pilot_rounds do _ = sqlite_graph_bench_once(store, request)
		pilot = max(i64(time.diff(start, clock.now_monotonic())), 1)
		if pilot >= 50_000_000 do break
		pilot_rounds *= 2
	}
	rounds := max(1, int(600_000_000 * i64(pilot_rounds) / pilot))
	checksum: u64
	start := clock.now_monotonic()
	for _ in 0 ..< rounds do checksum += sqlite_graph_bench_once(store, request)
	elapsed := i64(time.diff(start, clock.now_monotonic()))
	if !testing.expect_value(t, checksum, expected * u64(rounds)) do return false
	fmt.printf("SQLITE_ASSETS_HISTORY,%s,%d,%d,%d,%d\n", label, n, n, rounds, elapsed)
	return true
}

sqlite_assets_bench_reads :: proc(t: ^testing.T, store: ^db.Store, n: int) -> bool {
	for f in ([?]struct {
			label:  string,
			opcode: pr.Opcode,
			full:   bool,
		}{{"get_hit", .C_GetAsset, true}, {"get_miss", .C_GetAsset, false}, {"by_ids_headers", .C_GetAssetsByIDs, false}, {"by_ids_full", .C_GetAssetsByIDs, true}, {"legacy_typed_list", .C_ListAssets, false}, {"note_projects", .C_ListNoteProjects, false}, {"note_tags", .C_ListNoteTags, false}}) {
		wire: [128]byte
		length: int
		corr :: ASSETS_HISTORY_BENCH_CORRELATION
		// Input order, duplicate, unknown ID and unauthorized personal reminder.
		ids := [6]u64{u64(n), 2, u64(n + 1), u64(n), 42, u64(n / 2)}
		#partial switch f.opcode {
		case .C_GetAsset:
			length = pr.serializeGetAssetRequest(0, u64(f.full ? n : n + 1), wire[:], corr)
		case .C_GetAssetsByIDs:
			length = pr.serializeGetRecordsByIDsRequest({ids = ids[:], full_content = f.full, correlation_id = corr}, wire[:], f.opcode)
		case .C_ListAssets:
			length = pr.serializeListAssetsRequest(0, true, .Document, false, wire[:], corr)
		case .C_ListNoteProjects:
			length = pr.serializeListNoteProjectsRequest(0, wire[:], corr)
		case .C_ListNoteTags:
			length = pr.serializeListNoteTagsRequest(0, wire[:], corr)
		}
		if !testing.expect(t, length > 2 && pr.get_opcode(wire[:length]) == f.opcode) do return false
		request := db.Request {
			workspace = ASSETS_HISTORY_BENCH_WORKSPACE,
			actor     = "alice",
			opcode    = f.opcode,
			body      = wire[2:length],
		}
		output := db.Command_Output {
			limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE + size_of(db.Command_Frame),
		}
		defer db.destroy_command_output(&output)
		if !sqlite_assets_history_bench_read(t, store, &request, &output) do return false
		body := output.frames[0].payload
		#partial switch f.opcode {
		case .C_GetAsset:
			if f.full {
				msg, err := pr.parseAssetFullMessage(body, nil)
				if !testing.expect(
					t,
					err == nil &&
					msg.correlation_id == corr &&
					msg.asset.asset_id == u64(n) &&
					msg.asset.asset_type == .Note &&
					string(msg.asset.payload) == ASSETS_HISTORY_BENCH_PAYLOAD,
				) {
					return false
				}
			} else {
				msg, err := pr.parseErrorResponseMessage(body)
				if !testing.expect(
					t,
					err == nil && msg.correlation_id == corr && msg.origin_opcode == f.opcode && string(msg.error_msg) == "Asset not found",
				) {
					return false
				}
			}
		case .C_GetAssetsByIDs:
			page, err := pr.parseAssetListPageMessage(body)
			defer delete(page.assets)
			if !testing.expect(
				t,
				err == nil &&
				page.correlation_id == corr &&
				page.conv_id == 0 &&
				len(page.assets) == 3 &&
				page.total_count == 3 &&
				!page.has_more &&
				page.full_content == f.full &&
				page.next_cursor_asset_id == 0,
			) {
				return false
			}
			for asset, i in page.assets {
				want := [3]u64{u64(n), 2, u64(n / 2)}
				if !testing.expect(t, asset.asset_id == want[i] && string(asset.payload) == (f.full ? ASSETS_HISTORY_BENCH_PAYLOAD : "")) do return false
			}
		case .C_ListAssets:
			list, err := pr.parseAssetListMessage(body)
			defer delete(list.assets)
			if !testing.expect(
				t,
				err == nil && list.correlation_id == corr && list.conv_id == 0 && !list.full_content && len(list.assets) == ASSETS_HISTORY_BENCH_DOCUMENTS,
			) {
				return false
			}
			for asset, i in list.assets {
				if !testing.expect(t, asset.asset_type == .Document && asset.asset_id == u64(ASSETS_HISTORY_BENCH_DOCUMENTS - i)) do return false
			}
		case .C_ListNoteProjects, .C_ListNoteTags:
			names: []string
			defer delete(names)
			prefix := "p"
			if f.opcode == .C_ListNoteProjects {
				msg, err := pr.parseNoteProjectListMessage(body)
				names = msg.projects
				if !testing.expect(t, err == nil && msg.conv_id == 0 && msg.correlation_id == corr) do return false
			} else {
				msg, err := pr.parseNoteTagListMessage(body)
				names, prefix = msg.tags, "t"
				if !testing.expect(t, err == nil && msg.conv_id == 0 && msg.correlation_id == corr) do return false
			}
			if !testing.expect_value(t, len(names), 9) || !testing.expect_value(t, names[0], "hot") do return false
			for name, i in names[1:] {
				buf: [8]byte
				if !testing.expect_value(t, name, fmt.bprintf(buf[:], "%s%d", prefix, i)) do return false
			}
		}
		if !sqlite_assets_history_bench_time(t, store, &request, f.label, n) do return false
	}
	return true
}

sqlite_assets_bench_pages :: proc(t: ^testing.T, store: ^db.Store, n: int) -> bool {
	for f in ([?]struct {
			label:  string,
			opcode: pr.Opcode,
		}{{"type", .C_ListAssetsPaged}, {"project", .C_ListAssetsPagedByProject}, {"tag", .C_ListAssetsPagedByTag}}) {
		if COMPARE && f.label != "tag" do continue
		corr :: ASSETS_HISTORY_BENCH_CORRELATION
		count :: ASSETS_HISTORY_BENCH_PAGE
		cursor: u64
		at: i64
		for part in 0 ..< 2 {
			wire: [128]byte
			length: int
			#partial switch f.opcode {
			case .C_ListAssetsPaged:
				length = pr.serializeListAssetsPagedRequest(0, .Note, false, count, part != 0, at, cursor, wire[:], corr)
			case .C_ListAssetsPagedByProject:
				length = pr.serializeListAssetsPagedByProjectRequest(0, .Note, false, count, part != 0, at, cursor, "hot", wire[:], corr)
			case .C_ListAssetsPagedByTag:
				length = pr.serializeListAssetsPagedByTagRequest(0, .Note, false, count, part != 0, at, cursor, "hot", wire[:], corr)
			}
			if !testing.expect(t, length > 2 && pr.get_opcode(wire[:length]) == f.opcode) do return false
			request := db.Request {
				workspace = ASSETS_HISTORY_BENCH_WORKSPACE,
				actor     = "alice",
				opcode    = f.opcode,
				body      = wire[2:length],
			}
			output := db.Command_Output {
				limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE + size_of(db.Command_Frame),
			}
			defer db.destroy_command_output(&output)
			if !sqlite_assets_history_bench_read(t, store, &request, &output) do return false
			page, err := pr.parseAssetListPageMessage(output.frames[0].payload)
			defer delete(page.assets)
			if !testing.expect(
				t,
				err == nil && page.correlation_id == corr && page.conv_id == 0 && len(page.assets) == count && page.has_more && !page.full_content,
			) {
				return false
			}
			seen, last := 0, 0
			for j in 0 ..< n - 42 {
				id := n - j
				if f.opcode == .C_ListAssetsPagedByProject && id % (n / 40) != 0 do continue
				if f.opcode == .C_ListAssetsPagedByTag && id % (n / 40) != 1 do continue
				if seen >= part * count && seen < (part + 1) * count {
					asset := page.assets[seen - part * count]
					if !testing.expect(t, asset.asset_id == u64(id) && asset.asset_type == .Note && asset.updated_at == i64(id / 4)) do return false
					last = id
				}
				seen += 1
			}
			if !testing.expect(
				t,
				seen > (part + 1) * count &&
				page.total_count == u32(seen) &&
				page.next_cursor_asset_id == u64(last) &&
				page.next_cursor_updated_at == i64(last / 4),
			) {
				return false
			}
			cursor, at = page.next_cursor_asset_id, page.next_cursor_updated_at
			label_buf: [64]byte
			label := fmt.bprintf(label_buf[:], "%s_%s", f.label, part == 0 ? "first" : "next")
			if !sqlite_assets_history_bench_time(t, store, &request, label, n) do return false
			if COMPARE do break
		}
	}
	return true
}

sqlite_assets_bench_history :: proc(t: ^testing.T, store: ^db.Store, n: int) -> bool {
	for f in ([?]struct {
			label, actor: string,
			kind:         u8,
			entity:       u64,
		}{{"history_workspace_owner", "alice", 0, 0}, {"history_workspace_nonowner", "viewer", 0, 0}, {"history_asset_and_endpoints", "alice", 2, 43}, {"history_private_asset", "alice", 2, 41}, {"history_task_and_endpoints", "alice", 1, 1}, {"history_edge", "alice", 3, 1}}) {
		before: u64
		for part in 0 ..< 2 {
			corr :: ASSETS_HISTORY_BENCH_CORRELATION
			count :: ASSETS_HISTORY_BENCH_PAGE
			wire: [128]byte
			length := pr.serializeListHistoryRequest({kind = f.kind, entity = f.entity, before = before, limit = count, correlation_id = corr}, wire[:])
			if !testing.expect(t, length > 2 && pr.get_opcode(wire[:length]) == .C_ListHistory) do return false
			request := db.Request {
				workspace = ASSETS_HISTORY_BENCH_WORKSPACE,
				actor     = f.actor,
				opcode    = .C_ListHistory,
				body      = wire[2:length],
			}
			output := db.Command_Output {
				limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE + size_of(db.Command_Frame),
			}
			defer db.destroy_command_output(&output)
			if !sqlite_assets_history_bench_read(t, store, &request, &output) do return false
			body := output.frames[0].payload
			if !testing.expect(t, len(body) > 6 && pr.get_opcode(body) == .S_HistoryPage) do return false
			correlation, _ := endian.get_u32(body[2:], .Big)
			arena: virtual.Arena
			if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return false
			defer virtual.arena_destroy(&arena)
			page: struct {
				events: []pr.History_Event,
				next:   string `json:"nextBefore"`,
			}
			if !testing.expect(
				t,
				json.unmarshal(body[6:], &page, allocator = virtual.arena_allocator(&arena)) == nil && correlation == corr && len(page.events) == count,
			) {
				return false
			}
			id := before == 0 ? n : int(before) - 1
			for event in page.events {
				for id > 0 {
					bucket := id % 8
					visible := bucket < 6 || (bucket == 6 && f.actor == "alice")
					in_scope :=
						f.kind == 0 ||
						(f.kind == 2 && ((f.entity == 43 && bucket <= 2) || (f.entity == 41 && bucket == 6))) ||
						(f.kind == 1 && bucket >= 3 && bucket <= 5) ||
						(f.kind == 3 && (bucket == 1 || bucket == 2))
					if visible && in_scope do break
					id -= 1
				}
				seen_id, id_ok := strconv.parse_u64(event.id)
				if !testing.expect(t, id > 0 && id_ok && seen_id == u64(id)) do return false
				switch id % 8 {
				case 1, 2:
					if !testing.expect(
						t,
						event.entity_type == "edge" &&
						event.entity_id == "1" &&
						!event.entity_available &&
						event.source_available &&
						event.target_available &&
						event.source_id == (id % 8 == 1 ? "43" : "44") &&
						event.target_id == (id % 8 == 1 ? "44" : "43"),
					) {
						return false
					}
				case 3, 4:
					if !testing.expect(
						t,
						event.entity_type == "edge" &&
						event.entity_id == "2" &&
						!event.entity_available &&
						event.source_available &&
						event.target_available &&
						event.source_id == (id % 8 == 3 ? "1" : "44") &&
						event.target_id == (id % 8 == 3 ? "44" : "1"),
					) {
						return false
					}
				case 5:
					if !testing.expect(t, event.entity_type == "task" && event.entity_id == "1" && event.entity_available) do return false
				case:
					entity, ok := strconv.parse_u64(event.entity_id)
					want_entity := id % 8 == 0 ? 43 : id % 8 == 6 ? 41 : id <= 43 ? 44 : id
					want_type := id % 8 == 6 ? pr.AssetType.Reminder : .Note
					if !testing.expect(
						t,
						event.entity_type == "asset" && event.entity_available && ok && entity == u64(want_entity) && event.asset_type == u16(want_type),
					) {
						return false
					}
				}
				id -= 1
			}
			next, ok := strconv.parse_u64(page.next)
			if !testing.expect(t, ok && next != 0 && next == u64(id + 1)) do return false
			before = next
			label_buf: [64]byte
			label := fmt.bprintf(label_buf[:], "%s_%s", f.label, part == 0 ? "first" : "next")
			if !sqlite_assets_history_bench_time(t, store, &request, label, n) do return false
		}
	}
	return true
}
