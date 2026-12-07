package sqlite_bench

import nrc "../.."

import "../../clock"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import pr "../../protocol"
import sql "../../sqlite"
import db "../../workspace_db"

@(test)
benchmark_sqlite_projections :: proc(t: ^testing.T) {
	enabled := os.get_env("BENCH_SQLITE_PROJECTIONS", context.allocator); defer delete(enabled)
	if enabled != "1" do return
	base := os.get_env("BENCH_SQLITE_DIR", context.allocator); defer delete(base)
	fmt.println("suite,case,notes,cache,rounds,elapsed_ns")
	for n in ([3]int{1000, 10000, 100000}) {
		dir, err := os.make_directory_temp(base, "nrc-sqlite-projections-*", context.allocator); if !testing.expect(t, err == nil) do return
		defer {os.remove_all(dir); delete(dir)}
		name := fmt.aprintf("%s/shard.sqlite3", dir); defer delete(name)
		path := strings.clone_to_cstring(name); defer delete(path)
		{
			store, rc := db.open(path, create = true); assert(rc == sql.OK)
			assert(db.begin(&store) == sql.OK)
			for i in 1 ..= n {
				key := pr.Asset {
					asset_id = u64(i),
				}
				assert(
					nrc.sqlite_projection_write(
						&store,
						"INSERT INTO assets VALUES(?1,?2,?3,0,zeroblob(8),x'616c696365',13,29,0,0,?4,x'')",
						"bench",
						&key,
						{i64(pr.AssetType.Note), `{"project":"alpha","tags":["green","blue"]}`},
					) ==
					sql.OK,
				)
			}
			assert(db.commit(&store) == sql.OK)
			assert(db.close(&store) == sql.OK)
		}
		for label in ([?]string{"open_writer", "open_reader", "rebuild_notes_commit"}) {
			elapsed: i64
			rounds := 0
			for warmup := true; elapsed < 600_000_000; warmup = false {
				start := clock.now_monotonic()
				store, rc := db.open(path, read_only = label == "open_reader")
				assert(rc == sql.OK)
				if label == "rebuild_notes_commit" {
					// Every sample rebuilds missing indexes from the same canonical rows.
					assert(sql.exec(store.db, "DELETE FROM note_metadata; DELETE FROM note_tags", nil, nil, nil) == sql.OK)
					start = clock.now_monotonic()
					assert(nrc.sqlite_rebuild_projections(&store) == sql.OK)
				}
				duration := i64(time.diff(start, clock.now_monotonic()))
				assert(db.close(&store) == sql.OK)
				if warmup && label == "rebuild_notes_commit" {
					reader, read_rc := db.open(path, read_only = true); assert(read_rc == sql.OK)
					s: ^sql.Statement
					assert(
						sql.prepare_v2(
							reader.db,
							"SELECT (SELECT count(*) FROM note_metadata WHERE project=x'616c706861'), (SELECT count(*) FROM note_tags WHERE tag IN (x'677265656e',x'626c7565'))",
							-1,
							&s,
							nil,
						) ==
						sql.OK,
					)
					assert(sql.step(s) == sql.ROW && sql.column_int64(s, 0) == i64(n) && sql.column_int64(s, 1) == i64(2 * n))
					assert(sql.finalize(s) == sql.OK)
					assert(db.close(&reader) == sql.OK)
				}
				if !warmup {elapsed += duration; rounds += 1}
			}
			fmt.printf("SQLITE_PROJECTIONS,%s,%d,warm_os,%d,%d\n", label, n, rounds, elapsed)
		}
	}
}

@(test)
benchmark_sqlite_mixed_projection_rebuild :: proc(t: ^testing.T) {
	enabled := os.get_env("BENCH_SQLITE_PROJECTIONS", context.allocator); defer delete(enabled)
	if enabled != "1" do return
	base := os.get_env("BENCH_SQLITE_DIR", context.allocator); defer delete(base)
	fmt.println("suite,case,assets,tasks,edges,cache,rounds,elapsed_ns")
	for n in ([?]int{1000, 10000, 100000}) {
		dir, err := os.make_directory_temp(base, "nrc-mixed-projections-*", context.allocator)
		if !testing.expect(t, err == nil) do return
		defer {os.remove_all(dir); delete(dir)}
		name := fmt.aprintf("%s/shard.sqlite3", dir); defer delete(name)
		path := strings.clone_to_cstring(name); defer delete(path)
		groups := n / 8
		sqlite_mixed_projection_seed(path, groups)
		elapsed: i64
		rounds := 0
		for warmup := true; elapsed < 600_000_000; warmup = false {
			store, rc := db.open(path); assert(rc == sql.OK)
			// Reset outside timing. Ticket metadata deletes also remove the FTS docs.
			assert(
				sql.exec(
					store.db,
					`BEGIN IMMEDIATE;
DELETE FROM note_tags; DELETE FROM note_metadata; DELETE FROM reminder_metadata;
DELETE FROM appointment_people; DELETE FROM appointment_metadata; DELETE FROM slice_metadata;
DELETE FROM customer_metadata; DELETE FROM ticket_metadata; DELETE FROM ticket_entry_metadata;
DELETE FROM room_mappings; DELETE FROM slice_members; DELETE FROM slice_summaries;
DELETE FROM slice_projects; DELETE FROM task_slice_coverage; DELETE FROM workspace_task_counts;
INSERT INTO ticket_search_backfill VALUES(1); COMMIT;`,
					nil,
					nil,
					nil,
				) ==
				sql.OK,
			)
			start := clock.now_monotonic()
			rebuild_rc := nrc.sqlite_rebuild_projections(&store)
			duration := i64(time.diff(start, clock.now_monotonic()))
			assert(rebuild_rc == sql.OK)
			assert(db.close(&store) == sql.OK)
			if !warmup {elapsed += duration; rounds += 1}
			if warmup || elapsed >= 600_000_000 {
				if !sqlite_mixed_projection_check(t, path, groups) do return
			}
		}
		fmt.printf("SQLITE_MIXED_PROJECTIONS,rebuild_mixed_commit,%d,%d,%d,warm_os,%d,%d\n", n, groups, 2 * groups, rounds, elapsed)
	}
}

sqlite_mixed_projection_seed :: proc(path: cstring, groups: int) {
	fixtures := [?]struct {
		kind:             pr.AssetType,
		preview, payload: string,
	} {
		{.Note, `{"project":"alpha","tags":["green","blue"]}`, ""},
		{.Reminder, `{"visibility":"personal","title":"preview","deadline_at":"77"}`, `{"title":"payload","deadlineAt":19}`},
		{.Appointment, `{"version":1,"title":"Meet","start_at":"100","end_at":"200","assignee":"carol"}`, ""},
		{.Slice, `{"version":1,"name":"Work","owner":"bob"}`, ""},
		{.CustomerContact, `{"version":1,"title":"Contact","email":"c@example.test","archived":false}`, ""},
		{
			.Ticket,
			`{"version":1,"title":"Ticket","assignee":"dave","status":"open","priority":"high","company_id":"","contact_id":"","requester":"","requester_name":""}`,
			"",
		},
		{.TicketEntry, `{"version":1,"kind":"customer_reply","author":"alice"}`, "projectionneedle"},
		{.RoomMapping, "", ""},
	}
	store, rc := db.open(path, create = true); assert(rc == sql.OK)
	assert(db.begin(&store) == sql.OK)
	for group in 0 ..< groups {
		first := u64(group * len(fixtures) + 1)
		for f, i in fixtures {
			key := pr.Asset {
				asset_id = first + u64(i),
			}
			room: [32]byte
			preview := f.kind == .RoomMapping ? fmt.bprintf(room[:], "projectroom%d", group) : f.preview
			parent_type := f.kind == .TicketEntry ? pr.ParentType.Asset : pr.ParentType.None
			parent := f.kind == .TicketEntry ? first + 5 : 0
			assert(
				nrc.sqlite_projection_write(
					&store,
					"INSERT INTO assets VALUES(?1,?2,?3,?4,?5,x'616c696365',13,29,0,?6,?7,?8)",
					"bench",
					&key,
					{i64(f.kind), i64(parent_type), parent, i64(len(f.payload)), preview, f.payload},
				) ==
				sql.OK,
			)
		}
		task := pr.Task {
			id      = first,
			status  = .Todo,
			project = transmute([]byte)string("alpha"),
		}
		assert(db.put_task(&store, "bench", &task) == sql.OK)
		for source in ([?]pr.TargetType{.Asset, .Task}) {
			key := pr.Asset {
				asset_id = first + u64(source),
			}
			assert(
				nrc.sqlite_projection_write(
					&store,
					"INSERT INTO edges VALUES(?1,?2,?3,?4,?5,?6,?7,0,x'')",
					"bench",
					&key,
					{i64(source), first, i64(pr.TargetType.Asset), first + 3, i64(pr.RelationType.MemberOf)},
				) ==
				sql.OK,
			)
		}
	}
	assert(db.commit(&store) == sql.OK)
	assert(db.close(&store) == sql.OK)
}

sqlite_mixed_projection_check :: proc(t: ^testing.T, path: cstring, groups: int) -> bool {
	reader, rc := db.open(path, read_only = true)
	if !testing.expect_value(t, rc, sql.OK) do return false
	defer db.close(&reader)
	s: ^sql.Statement
	assert(
		sql.prepare_v2(
			reader.db,
			`SELECT
 (SELECT count(*) FROM note_metadata WHERE project=x'616c706861' AND updated_at=29),
 (SELECT count(*) FROM note_tags WHERE tag IN (x'677265656e',x'626c7565')),
 (SELECT count(*) FROM reminder_metadata WHERE personal=1 AND deadline=19 AND title=x'7061796c6f6164'),
 (SELECT count(*) FROM appointment_metadata WHERE start_at=100 AND end_at=200),
 (SELECT count(*) FROM appointment_people WHERE person=x'6361726f6c'),
 (SELECT count(*) FROM customer_metadata WHERE active_contact=1 AND email=x'63406578616d706c652e74657374'),
 (SELECT count(*) FROM ticket_metadata WHERE assignee=x'64617665' AND priority=x'68696768'),
 (SELECT count(*) FROM ticket_entry_metadata e JOIN ticket_metadata t ON t.workspace=e.workspace AND t.asset_id=e.ticket_id
  WHERE e.kind=x'637573746f6d65725f7265706c79' AND e.created_at=13),
 (SELECT count(*) FROM ticket_trigrams WHERE body MATCH 'projectionneedle'),
 (SELECT count(*) FROM room_mappings WHERE CAST(name AS TEXT) GLOB 'PROJECTROOM[0-9]*'),
 (SELECT count(*) FROM slice_summaries WHERE todo=1 AND notes=1 AND work=1),
 (SELECT count(*) FROM slice_members),
 (SELECT coalesce(sum(covered),0) FROM workspace_task_counts),
 (SELECT count(*) FROM ticket_search_backfill)`,
			-1,
			&s,
			nil,
		) ==
		sql.OK,
	)
	defer sql.finalize(s)
	if !testing.expect_value(t, sql.step(s), sql.ROW) do return false
	for multiplier, i in ([?]int{1, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 1, 0}) {
		if !testing.expect_value(t, sql.column_int64(s, i32(i)), i64(multiplier * groups)) do return false
	}
	return true
}
