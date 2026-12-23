package workspace_db

import pr "../protocol"
import sql "../sqlite"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

test_database_path :: proc(t: ^testing.T) -> (directory: string, path: cstring) {
	dir, err := os.make_directory_temp("", "nrc-sqlite-*", context.allocator)
	if !testing.expect(t, err == nil) do return
	name := fmt.aprintf("%s/workspace.db", dir)
	defer delete(name)
	return dir, strings.clone_to_cstring(name)
}

test_remove_database :: proc(directory: string, path: cstring) {
	os.remove_all(directory)
	delete(directory)
	delete(path)
}

expect_task :: proc(t: ^testing.T, got, expected: pr.Task) {
	// Compare the public wire representation: all scalar fields, binary byte
	// fields and attachment order, independent of SQL column/allocator layout.
	actual := make([]byte, pr.getSizeTask(got))
	want := make([]byte, pr.getSizeTask(expected))
	defer delete(actual); defer delete(want)
	testing.expect_value(t, pr.serializeTask(got, actual), len(actual))
	testing.expect_value(t, pr.serializeTask(expected, want), len(want))
	testing.expect_value(t, string(actual), string(want))
}

@(test)
test_slice_finalization_reuse_after_rollback_and_failure :: proc(t: ^testing.T) {
	dir, path := test_database_path(t); if path == nil do return
	defer test_remove_database(dir, path)
	store, rc := open(path, create = true)
	if !testing.expect_value(t, rc, sql.OK) do return
	defer close(&store)
	testing.expect_value(
		t,
		execute(
			&store,
			`
 INSERT INTO assets VALUES(x'77',x'0000000000000002',0,0,zeroblob(8),x'',1,1,0,0,x'',x'');
 INSERT INTO slice_metadata(workspace,asset_id,name,owner,outcome,closed,closed_at,closed_by) VALUES(x'77',x'0000000000000002',x'73',x'',x'',0,0,x'');
 INSERT INTO edges VALUES(x'77',x'0000000000000003',2,x'0000000000000001',1,x'0000000000000002',7,1,x'');`,
		),
		sql.OK,
	)
	task := pr.Task {
		id         = 1,
		status     = .Todo,
		created_at = 17,
		updated_at = 29,
	}
	// First initialization is rolled back, including its TEMP schema. Later
	// calls must recreate it and must not reuse any rolled-back contributions.
	for attempt in 0 ..< 4 {
		testing.expect_value(t, begin(&store), sql.OK)
		task.status = attempt == 3 ? .Done : .Todo
		testing.expect_value(t, put_task(&store, "w", &task), sql.OK)
		if attempt == 2 {
			testing.expect_value(
				t,
				execute(&store, "CREATE TEMP TRIGGER fail_finalize BEFORE DELETE ON main.slice_pending BEGIN SELECT RAISE(ABORT,'test'); END"),
				sql.OK,
			)
			testing.expect_value(t, finalize_slices(&store), sql.CONSTRAINT)
			testing.expect_value(t, rollback(&store), sql.OK)
			continue
		}
		testing.expect_value(t, finalize_slices(&store), sql.OK)
		if attempt == 0 {
			testing.expect_value(t, rollback(&store), sql.OK)
			continue
		}
		testing.expect_value(t, commit(&store), sql.OK)
		value, status := scalar(&store, "SELECT todo*10+done FROM slice_summaries")
		testing.expect_value(t, status, sql.OK)
		testing.expect_value(t, value, attempt == 3 ? 1 : 10)
		covered, covered_rc := scalar(&store, "SELECT sum(covered) FROM workspace_task_counts")
		testing.expect(t, covered_rc == sql.OK && covered == 1)
	}
}

@(test)
test_reader_open_transient_wal_lock :: proc(t: ^testing.T) {
	dir, path := test_database_path(t); if path == nil do return
	defer test_remove_database(dir, path)
	writer, rc := open(path, create = true)
	if !testing.expect_value(t, rc, sql.OK) do return
	// An exclusive WAL owner reproduces the lock seen during concurrent WAL
	// initialization. Transfer its handle to the releasing thread exclusively.
	testing.expect_value(t, execute(&writer, "PRAGMA locking_mode=EXCLUSIVE; BEGIN EXCLUSIVE"), sql.OK)
	blocked, blocked_rc := open(path, read_only = true)
	testing.expect(t, blocked_rc == sql.BUSY && blocked.db == nil, "failed initialization must close its handle")
	if blocked.db != nil do close(&blocked)
	releaser := thread.create_and_start_with_poly_data(&writer, proc(store: ^Store) {
		time.sleep(10 * time.Millisecond)
		assert(rollback(store) == sql.OK)
		assert(close(store) == sql.OK)
	})
	reader, read_rc := open(path, read_only = true)
	thread.join(releaser); thread.destroy(releaser)
	if !testing.expect_value(t, read_rc, sql.OK) do return
	defer close(&reader)
	count, count_rc := scalar(&reader, "SELECT count(*) FROM tasks")
	testing.expect(t, count_rc == sql.OK && count == 0)
	timeout, timeout_rc := scalar(&reader, "PRAGMA busy_timeout")
	testing.expect(t, timeout_rc == sql.OK && timeout == 0, "initialization wait leaked into ordinary reads")
}

@(test)
test_history_batch_unsigned_boundary_and_rollback :: proc(t: ^testing.T) {
	dir, path := test_database_path(t); if path == nil do return
	defer test_remove_database(dir, path)
	store, rc := open(path, create = true); if !testing.expect_value(t, rc, sql.OK) do return
	defer close(&store)
	for persist in ([2]bool{false, true}) {
		testing.expect_value(t, begin(&store), sql.OK)
		testing.expect_value(t, sql.exec(store.db, "INSERT INTO history_sequences VALUES(x'77',x'fffffffffffffffd')", nil, nil, nil), sql.OK)
		_, overflow := begin_history_batch(&store, "w", 3); testing.expect_value(t, overflow, sql.FULL)
		batch, status := begin_history_batch(&store, "w", 2); testing.expect_value(t, status, sql.OK)
		if status == sql.OK {
			for id in ([2]u64 {
					1,
					2,
				}) {testing.expect_value(t, append_history_event(&store, "w", {entity_type = "edge", action = "deleted"}, {3, id}, batch = &batch), sql.OK)}
			sql.finalize(batch.insert)
		}
		if persist {testing.expect_value(t, commit(&store), sql.OK)} else {testing.expect_value(t, rollback(&store), sql.OK)}
		count, count_rc := scalar(
			&store,
			"SELECT count(*) FROM history",
		); testing.expect_value(t, count_rc, sql.OK); testing.expect_value(t, count, persist ? 2 : 0)
	}
	s, status := prepare(
		&store,
		"SELECT id,CAST(json_extract(body,'$.id') AS BLOB) FROM history ORDER BY id",
	); if !testing.expect_value(t, status, sql.OK) do return
	defer sql.finalize(s)
	for expected in ([2]u64{max(u64) - 1, max(u64)}) {
		testing.expect_value(t, sql.step(s), sql.ROW)
		id, id_rc := sql.column_id(s, 0); testing.expect_value(t, id_rc, sql.OK); testing.expect_value(t, id, expected)
		text := fmt.aprintf("%d", expected); defer delete(text)
		testing.expect_value(t, string(sql.column_bytes_view(s, 1)), text)
	}
	testing.expect_value(t, sql.step(s), sql.DONE)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, append_history_event(&store, "w", {entity_type = "edge"}, {3, 3}), sql.FULL)
	testing.expect_value(t, rollback(&store), sql.OK)
}

@(test)
test_task_reopen_workspace_and_owned_results :: proc(t: ^testing.T) {
	dir, path := test_database_path(t)
	if path == nil do return
	defer test_remove_database(dir, path)
	store, rc := open(path, create = true)
	if !testing.expect_value(t, rc, sql.OK) do return
	defer close(&store)
	// A negative cache_size is KiB, not a count of database pages.
	cache, cache_rc := scalar(&store, "PRAGMA cache_size")
	testing.expect_value(t, cache_rc, sql.OK)
	testing.expect_value(t, cache, -4096)
	attachments := [2]pr.Attachment {
		{
			file_id = transmute([]byte)string("z-last"),
			filename = transmute([]byte)string("z.txt"),
			size = (u64(1) << 63) + 17,
			mime_type = transmute([]byte)string("text/plain"),
			uploaded_at = -17,
		},
		{
			file_id = transmute([]byte)string("a-first"),
			filename = transmute([]byte)string("a.bin"),
			size = 31,
			mime_type = transmute([]byte)string("application/octet-stream"),
			uploaded_at = 291,
		},
	}
	original := pr.Task {
		id           = (u64(1) << 63) + 255,
		title        = transmute([]byte)string("Grüße\x00'"),
		description  = transmute([]byte)string("description"),
		status       = .Note,
		order_index  = 513,
		assignee     = transmute([]byte)string("assignee"),
		priority     = 7,
		color        = .Gold,
		created_by   = transmute([]byte)string("creator"),
		created_at   = -99,
		updated_at   = 12345,
		external_ref = transmute([]byte)string("https://example.test/42"),
		due_at       = 8765,
		blocked_by   = max(u64),
		completed_at = 5432,
		completed_by = transmute([]byte)string("finisher"),
		project      = transmute([]byte)string("project"),
		attachments  = attachments[:],
	}
	testing.expect_value(t, put_task(&store, "alpha", &original), sql.MISUSE)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, put_task(&store, "alpha", &original), sql.OK)
	other := original
	other.title = transmute([]byte)string("other workspace")
	other.attachments = nil
	testing.expect_value(t, put_task(&store, "beta", &other), sql.OK)
	other.conv_id = (u64(1) << 63) + 13
	testing.expect_value(t, put_task(&store, "alpha", &other), sql.CONSTRAINT)
	testing.expect_value(t, remove_task(&store, "alpha", other.conv_id, other.id), sql.CONSTRAINT)
	private, private_found, private_rc := get_task(&store, "alpha", other.conv_id, other.id)
	defer destroy_task(&private)
	testing.expect(t, !private_found && private_rc == sql.CONSTRAINT)
	other.conv_id = 0
	testing.expect_value(t, commit(&store), sql.OK)
	testing.expect_value(t, close(&store), sql.OK)
	store, rc = open(path)
	if !testing.expect_value(t, rc, sql.OK) do return
	cache, cache_rc = scalar(&store, "PRAGMA cache_size")
	testing.expect_value(t, cache_rc, sql.OK)
	testing.expect_value(t, cache, -4096)
	got, found, read_rc := get_task(&store, "alpha", original.conv_id, original.id)
	if !testing.expect(t, read_rc == sql.OK && found) do return
	defer destroy_task(&got)
	expect_task(t, got, original)
	public, public_found, public_rc := get_task(&store, "beta", 0, original.id)
	defer destroy_task(&public)
	testing.expect(t, public_found && public_rc == sql.OK)
	expect_task(t, public, other)
	missing, present, missing_rc := get_task(&store, "absent", original.conv_id, original.id)
	defer destroy_task(&missing)
	testing.expect(t, !present && missing_rc == sql.OK)

	// Replacing the attachment set must not leave stale attachments; empty byte
	// fields must remain empty BLOBs rather than becoming SQL NULL.
	replacement := pr.Task {
		id      = original.id,
		conv_id = original.conv_id,
		title   = transmute([]byte)string("changed"),
	}
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, put_task(&store, "alpha", &replacement), sql.OK)
	testing.expect_value(t, commit(&store), sql.OK)
	changed, changed_found, changed_rc := get_task(&store, "alpha", original.conv_id, original.id)
	defer destroy_task(&changed)
	testing.expect(t, changed_found && changed_rc == sql.OK)
	testing.expect_value(t, close(&store), sql.OK)
	expect_task(t, changed, replacement)
	expect_task(t, got, original) // Still valid after another query, update and close.
}

@(test)
test_transaction_visibility_rollback_and_id_floors :: proc(t: ^testing.T) {
	dir, path := test_database_path(t)
	if path == nil do return
	defer test_remove_database(dir, path)
	writer, rc := open(path, create = true)
	if !testing.expect_value(t, rc, sql.OK) do return
	defer close(&writer)
	reader, reader_rc := open(path)
	if !testing.expect_value(t, reader_rc, sql.OK) do return
	defer close(&reader)
	task := pr.Task {
		id    = 11,
		title = transmute([]byte)string("committed"),
	}
	testing.expect_value(t, begin(&writer), sql.OK)
	testing.expect_value(t, put_task(&writer, "w", &task), sql.OK)
	hidden, hidden_found, hidden_rc := get_task(&reader, "w", 0, 11)
	defer destroy_task(&hidden)
	testing.expect(t, !hidden_found && hidden_rc == sql.OK, "uncommitted writes must be invisible")
	testing.expect_value(t, commit(&writer), sql.OK)
	visible, visible_found, visible_rc := get_task(&reader, "w", 0, 11)
	defer destroy_task(&visible)
	testing.expect(t, visible_found && visible_rc == sql.OK)
	expect_task(t, visible, task)

	testing.expect_value(t, begin(&writer), sql.OK)
	testing.expect_value(t, remove_task(&writer, "w", 0, 11), sql.OK)
	issued, issued_rc := next_id(&writer)
	testing.expect(t, issued_rc == sql.OK && issued == 12)
	task.id = issued
	testing.expect_value(t, put_task(&writer, "w", &task), sql.OK)
	invalid := task
	invalid.id = 0
	testing.expect_value(t, put_task(&writer, "w", &invalid), sql.CONSTRAINT)
	testing.expect_value(t, rollback(&writer), sql.OK)
	still_present, still_found, still_rc := get_task(&reader, "w", 0, 11)
	defer destroy_task(&still_present)
	testing.expect(t, still_found && still_rc == sql.OK)
	not_committed, not_found, not_rc := get_task(&reader, "w", 0, 12)
	defer destroy_task(&not_committed)
	testing.expect(t, !not_found && not_rc == sql.OK)
	testing.expect_value(t, begin(&writer), sql.OK)
	again, again_rc := next_id(&writer)
	testing.expect(t, again_rc == sql.OK && again == 12, "sequence allocation rolls back with the transaction")
	testing.expect_value(t, remove_task(&writer, "w", 0, 11), sql.OK)
	// Import floors survive deletion and must compare unsigned across 2^63.
	testing.expect_value(t, advance_floor(&writer, (u64(1) << 63) + 255), sql.OK)
	testing.expect_value(t, advance_floor(&writer, (u64(1) << 63) - 1), sql.OK)
	testing.expect_value(t, commit(&writer), sql.OK)
	testing.expect_value(t, close(&writer), sql.OK)
	writer, rc = open(path)
	if !testing.expect_value(t, rc, sql.OK) do return
	testing.expect_value(t, begin(&writer), sql.OK)
	next, next_rc := next_id(&writer)
	testing.expect(t, next_rc == sql.OK && next == (u64(1) << 63) + 256)
	testing.expect_value(t, advance_floor(&writer, max(u64)), sql.OK)
	_, exhausted := next_id(&writer)
	testing.expect_value(t, exhausted, sql.FULL)
	testing.expect_value(t, rollback(&writer), sql.OK)
}

@(test)
test_slice_schema_upgrade_is_explicit_and_atomic :: proc(t: ^testing.T) {
	// Historical schemas predate the ticket-rank finalizer.
	commit :: proc(store: ^Store) -> c.int {
		rc := finalize_slices(store)
		return execute(store, "COMMIT") if rc == sql.OK else rc
	}
	dir, path := test_database_path(t)
	if path == nil do return
	defer test_remove_database(dir, path)
	store: Store
	if !testing.expect_value(t, sql.open_v2(path, &store.db, sql.OPEN_READWRITE | sql.OPEN_CREATE, nil), sql.OK) do return
	defer close(&store)
	testing.expect_value(t, execute(&store, #load("schema.sql", string)), sql.OK)
	task := pr.Task {
		id     = max(u64),
		title  = transmute([]byte)string("preserved"),
		status = .Todo,
		due_at = 10,
	}
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, put_task(&store, "upgrade", &task), sql.OK)
	testing.expect_value(t, execute(&store, "COMMIT"), sql.OK)
	testing.expect_value(t, close(&store), sql.OK)
	rejected, rc := open(path)
	testing.expect(t, rc == sql.NOTADB && rejected.db == nil)
	testing.expect_value(t, sql.open_v2(path, &store.db, sql.OPEN_READWRITE, nil), sql.OK)
	// Force a DDL failure partway through, then verify rollback retains v1.
	testing.expect_value(t, execute(&store, "CREATE TABLE slice_projects(dummy INTEGER)"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect(t, execute(&store, #load("slice_summaries.sql", string)) != sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc := scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 1)
	partial, partial_rc := scalar(&store, "SELECT count(*) FROM sqlite_schema WHERE name='slice_summaries'")
	testing.expect(t, partial_rc == sql.OK && partial == 0)
	testing.expect_value(t, execute(&store, "DROP TABLE slice_projects"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, #load("slice_summaries.sql", string)), sql.OK)
	testing.expect_value(t, execute(&store, "COMMIT"), sql.OK)
	testing.expect_value(t, close(&store), sql.OK)
	rejected, rc = open(path)
	testing.expect(t, rc == sql.NOTADB && rejected.db == nil)
	testing.expect_value(t, sql.open_v2(path, &store.db, sql.OPEN_READWRITE, nil), sql.OK)
	// A failed v3 migration must restore the v2 tables and triggers it dropped.
	testing.expect_value(t, execute(&store, "CREATE TABLE slice_members(dummy INTEGER)"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect(t, execute(&store, #load("slice_incremental.sql", string)) != sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 2)
	partial, partial_rc = scalar(&store, "SELECT count(*) FROM sqlite_schema WHERE name IN ('slice_summaries','slice_task_update')")
	testing.expect(t, partial_rc == sql.OK && partial == 2)
	testing.expect_value(t, execute(&store, "DROP TABLE slice_members"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, #load("slice_incremental.sql", string)), sql.OK)
	testing.expect_value(t, commit(&store), sql.OK)
	testing.expect_value(t, close(&store), sql.OK)
	rejected, rc = open(path)
	testing.expect(t, rc == sql.NOTADB && rejected.db == nil)
	testing.expect_value(t, sql.open_v2(path, &store.db, sql.OPEN_READWRITE, nil), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, #load("slice_pagination.sql", string)), sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 3)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, #load("slice_pagination.sql", string)), sql.OK)
	testing.expect_value(t, commit(&store), sql.OK)
	testing.expect_value(t, close(&store), sql.OK)
	rejected, rc = open(path)
	testing.expect(t, rc == sql.NOTADB && rejected.db == nil)
	testing.expect_value(t, sql.open_v2(path, &store.db, sql.OPEN_READWRITE, nil), sql.OK)
	// Fail after allocating the new sequence; all schema changes must roll back.
	testing.expect_value(t, execute(&store, "CREATE TABLE monitor_instances(dummy INTEGER)"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect(t, execute(&store, #load("monitoring.sql", string)) != sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 4)
	partial, partial_rc = scalar(&store, "SELECT count(*) FROM sequences WHERE domain='monitor_instance'")
	testing.expect(t, partial_rc == sql.OK && partial == 0)
	testing.expect_value(t, execute(&store, "DROP TABLE monitor_instances"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, #load("monitoring.sql", string)), sql.OK)
	testing.expect_value(t, commit(&store), sql.OK)
	// Reapplying the migration is refused, without changing canonical data.
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect(t, execute(&store, #load("monitoring.sql", string)) != sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	testing.expect_value(t, close(&store), sql.OK)
	rejected, rc = open(path, create = true)
	testing.expect(t, rc == sql.NOTADB && rejected.db == nil)
	testing.expect_value(t, sql.open_v2(path, &store.db, sql.OPEN_READWRITE, nil), sql.OK)
	// Fail after the first chronicle table is created. Rollback must leave v5
	// and its canonical records intact, with no TEMP migration guard remaining.
	testing.expect_value(t, execute(&store, "CREATE TABLE chronicle_inputs(dummy INTEGER)"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect(t, execute(&store, #load("chronicle.sql", string)) != sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 5)
	partial, partial_rc = scalar(&store, "SELECT count(*) FROM sqlite_schema WHERE name='chronicle_workspaces'")
	testing.expect(t, partial_rc == sql.OK && partial == 0)
	guard, guard_rc := scalar(&store, "SELECT count(*) FROM sqlite_temp_schema WHERE name='nrc_chronicle_v6_guard'")
	testing.expect(t, guard_rc == sql.OK && guard == 0)
	testing.expect_value(t, execute(&store, "DROP TABLE chronicle_inputs"), sql.OK)
	// The v5 version alone is insufficient: reject another application's file.
	testing.expect_value(t, execute(&store, "PRAGMA application_id=123"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect(t, execute(&store, #load("chronicle.sql", string)) != sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	testing.expect_value(t, execute(&store, "PRAGMA application_id=0x4e524351"), sql.OK)
	// Reject a foreign version without leaving even the TEMP guard behind.
	testing.expect_value(t, execute(&store, "PRAGMA user_version=999"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect(t, execute(&store, #load("chronicle.sql", string)) != sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 999)
	testing.expect_value(t, execute(&store, "PRAGMA user_version=5"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, #load("chronicle.sql", string)), sql.OK)
	testing.expect_value(t, commit(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 6)
	empty, empty_rc := scalar(
		&store,
		"SELECT (SELECT count(*) FROM chronicle_workspaces)+(SELECT count(*) FROM chronicle_inputs)+(SELECT count(*) FROM chronicle_raw)+(SELECT count(*) FROM chronicle_gaps)+(SELECT count(*) FROM chronicle_jobs)+(SELECT count(*) FROM chronicle_job_inputs)+(SELECT count(*) FROM chronicle_deletions)+(SELECT count(*) FROM chronicle_budgets)",
	)
	testing.expect(t, empty_rc == sql.OK && empty == 0)
	// Applying v6 twice is an error, not an implicit enable or backfill.
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect(t, execute(&store, #load("chronicle.sql", string)) != sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 6)
	// Preserve an active reservation, its immutable source membership and a
	// completed receipt while widening the CHECK constraint, including rollback.
	testing.expect_value(
		t,
		execute(
			&store,
			`
INSERT INTO chronicle_workspaces(workspace,enabled,epoch) VALUES(x'77',1,1);
INSERT INTO chronicle_jobs(workspace,generation,note_id,epoch,owner,consumer,lease_until,input_tokens,reserved,source_key,created_at,first_at,last_at)
 VALUES(x'77',x'0000000000000001',x'0000000000000001',1,x'61',x'61',100,16000,1,zeroblob(32),1,1,1);
INSERT INTO chronicle_job_inputs VALUES(x'77',x'0000000000000001',0,x'0000000000000001',x'',x'');
INSERT INTO chronicle_jobs(workspace,generation,note_id,epoch,owner,consumer,lease_until,state,summary,source_key,created_at,first_at,last_at)
 VALUES(x'77',x'0000000000000002',x'0000000000000001',1,x'61',x'62',100,1,x'6f6b',zeroblob(32),1,1,1);
INSERT INTO chronicle_budgets VALUES(x'77',1,1,16000,1000);
PRAGMA foreign_keys=ON;`,
		),
		sql.OK,
	)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect(t, execute(&store, #load("chronicle_input_budget.sql", string)) != sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	testing.expect_value(t, execute(&store, "PRAGMA foreign_keys=OFF"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, #load("chronicle_input_budget.sql", string)), sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 6)
	testing.expect(t, execute(&store, "UPDATE chronicle_jobs SET input_tokens=128000 WHERE state=0") != sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, #load("chronicle_input_budget.sql", string)), sql.OK)
	testing.expect_value(t, commit(&store), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect(t, execute(&store, #load("chronicle_input_budget.sql", string)) != sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	testing.expect_value(t, execute(&store, "UPDATE chronicle_jobs SET input_tokens=128000 WHERE state=0"), sql.OK)
	testing.expect(t, execute(&store, "UPDATE chronicle_jobs SET input_tokens=128001 WHERE state=0") != sql.OK)
	preserved_jobs, jobs_rc := scalar(
		&store,
		`SELECT
 (SELECT count(*) FROM chronicle_jobs WHERE state=0 AND input_tokens=128000 AND reserved=1)+
 (SELECT count(*) FROM chronicle_jobs WHERE state=1 AND summary=x'6f6b')+
 (SELECT count(*) FROM chronicle_job_inputs WHERE source_id=x'0000000000000001')+
 (SELECT count(*) FROM chronicle_budgets WHERE input_tokens=16000 AND output_tokens=1000)`,
	)
	testing.expect(t, jobs_rc == sql.OK && preserved_jobs == 4)
	orphans, orphans_rc := scalar(&store, "SELECT count(*) FROM pragma_foreign_key_check")
	testing.expect(t, orphans_rc == sql.OK && orphans == 0)
	// Availability export is an explicit additive migration; rollback and a
	// repeated application must not silently adopt another schema version.
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, #load("monitor_snapshots.sql", string)), sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 7)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, #load("monitor_snapshots.sql", string)), sql.OK)
	testing.expect_value(t, commit(&store), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect(t, execute(&store, #load("monitor_snapshots.sql", string)) != sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, #load("ticket_trigram.sql", string)), sql.OK)
	testing.expect_value(t, commit(&store), sql.OK)
	// Parallel publication is additive: rolling it back must keep schema 9,
	// the reserved active receipt, its membership, and the public summary.
	testing.expect_value(t, execute(&store, "PRAGMA foreign_keys=ON"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, #load("chronicle_parallel.sql", string)), sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 9)
	testing.expect_value(t, execute(&store, "PRAGMA application_id=0"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect(t, execute(&store, #load("chronicle_parallel.sql", string)) != sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	testing.expect_value(t, execute(&store, "PRAGMA application_id=0x4e524351"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, #load("chronicle_parallel.sql", string)), sql.OK)
	testing.expect_value(t, commit(&store), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect(t, execute(&store, #load("chronicle_parallel.sql", string)) != sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	publication_preserved, publication_rc := scalar(
		&store,
		`SELECT
 (SELECT count(*) FROM chronicle_jobs WHERE state=0 AND input_tokens=128000 AND reserved=1 AND publication_generation IS NULL)+
 (SELECT count(*) FROM chronicle_jobs WHERE state=1 AND summary=x'6f6b' AND publication_generation=generation)+
 (SELECT count(*) FROM chronicle_job_inputs WHERE source_id=x'0000000000000001')+
 (SELECT count(*) FROM chronicle_budgets WHERE input_tokens=16000 AND output_tokens=1000)+
 (SELECT count(*) FROM chronicle_workspaces WHERE workspace=x'77' AND publication_generation=x'0000000000000002')`,
	)
	testing.expect(t, publication_rc == sql.OK && publication_preserved == 5)
	// Review storage is an explicit upgrade; failure must not strand a partial schema.
	testing.expect_value(t, execute(&store, "CREATE TABLE review_answers(dummy INTEGER)"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect(t, execute(&store, #load("reviews.sql", string)) != sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 10)
	partial, partial_rc = scalar(&store, "SELECT count(*) FROM sqlite_schema WHERE name IN ('review_runs','review_participants','review_invites')")
	testing.expect(t, partial_rc == sql.OK && partial == 0)
	testing.expect_value(t, execute(&store, "DROP TABLE review_answers"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, #load("reviews.sql", string)), sql.OK)
	testing.expect_value(t, execute(&store, "COMMIT"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect(t, execute(&store, #load("reviews.sql", string)) != sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 11)
	_, old_schema_rc := open(path)
	testing.expect(t, old_schema_rc == sql.NOTADB, "startup requires the explicit portal account migration")
	testing.expect_value(t, execute(&store, "CREATE TABLE portal_account_audit(dummy INTEGER)"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect(t, execute(&store, #load("portal_accounts.sql", string)) != sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 11)
	partial, partial_rc = scalar(&store, "SELECT count(*) FROM sqlite_schema WHERE name='portal_accounts'")
	testing.expect(t, partial_rc == sql.OK && partial == 0)
	testing.expect_value(t, execute(&store, "DROP TABLE portal_account_audit"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, #load("portal_accounts.sql", string)), sql.OK)
	testing.expect_value(t, execute(&store, "COMMIT"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect(t, execute(&store, #load("portal_accounts.sql", string)) != sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 12)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, #load("slice_groups.sql", string)), sql.OK)
	testing.expect_value(t, execute(&store, "COMMIT"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect(t, execute(&store, #load("slice_groups.sql", string)) != sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 13)
	// Index creation failure after ALTER TABLE must roll back the entire migration.
	testing.expect_value(
		t,
		execute(
			&store,
			"INSERT INTO assets VALUES(x'77',x'ffffffffffffffff',16,0,zeroblob(8),x'',1,9,0,0,CAST('{\"opened_at\":\"123\"}' AS BLOB),x''); CREATE INDEX incident_opened_page ON assets(workspace);",
		),
		sql.OK,
	)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect(t, execute(&store, #load("incident_pagination.sql", string)) != sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	columns, columns_rc := scalar(&store, "SELECT count(*) FROM pragma_table_xinfo('assets') WHERE name='incident_opened_at'")
	testing.expect(t, columns_rc == sql.OK && columns == 0)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 13)
	testing.expect_value(t, execute(&store, "DROP INDEX incident_opened_page"), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, #load("incident_pagination.sql", string)), sql.OK)
	testing.expect_value(t, execute(&store, "COMMIT"), sql.OK)
	indexed, indexed_rc := scalar(
		&store,
		"SELECT incident_opened_at FROM assets INDEXED BY incident_opened_page WHERE workspace=x'77' AND asset_type=16 ORDER BY incident_opened_at DESC,id DESC LIMIT 1",
	)
	testing.expect(t, indexed_rc == sql.OK && indexed == 123)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect(t, execute(&store, #load("incident_pagination.sql", string)) != sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 14)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, #load("incident_priority.sql", string)), sql.OK)
	// Interrupted migration must restore both the old index and virtual columns.
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 14)
	columns, columns_rc = scalar(&store, "SELECT count(*) FROM pragma_table_xinfo('assets') WHERE name='incident_priority'")
	testing.expect(t, columns_rc == sql.OK && columns == 0)
	indexed, indexed_rc = scalar(&store, "SELECT count(*) FROM pragma_index_xinfo('incident_opened_page') WHERE name='incident_opened_at'")
	testing.expect(t, indexed_rc == sql.OK && indexed == 1)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, #load("incident_priority.sql", string)), sql.OK)
	testing.expect_value(t, execute(&store, "COMMIT"), sql.OK)
	priority, priority_rc := scalar(&store, "SELECT incident_priority FROM assets WHERE workspace=x'77' AND id=x'ffffffffffffffff'")
	testing.expect(t, priority_rc == sql.OK && priority == 0)
	testing.expect_value(
		t,
		execute(&store, "UPDATE assets SET preview=CAST('{\"opened_at\":\"123\",\"status\":\"firing\"}' AS BLOB) WHERE workspace=x'77'"),
		sql.OK,
	)
	priority, priority_rc = scalar(&store, "SELECT incident_priority FROM assets WHERE workspace=x'77' AND id=x'ffffffffffffffff'")
	testing.expect(t, priority_rc == sql.OK && priority == 1)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect(t, execute(&store, #load("incident_priority.sql", string)) != sql.OK)
	testing.expect_value(t, rollback(&store), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	for migration in ([?]string{
		#load("ticket_company_page.sql", string),
		#load("ticket_register_sorts.sql", string),
		#load("monitor_rank_projection.sql", string),
		#load("customer_company_counts.sql", string),
	}) {
		if !testing.expect_value(t, execute(&store, migration), sql.OK) do return
	}
	testing.expect_value(t, sql.register_ticket_link_title(store.db), sql.OK)
	testing.expect_value(t, execute(&store, `
 INSERT INTO assets(workspace,id,asset_type,parent_type,parent_id,owner,created_at,updated_at,payload_encoding,payload_raw_len,preview,payload)
 VALUES(x'77',x'0000000000000030',8,0,zeroblob(8),x'',1,1,0,0,x'',x'');
 INSERT INTO customer_metadata VALUES(x'77',x'0000000000000030',x'51756172747a',x'71756172747a',0,0,x'',1);`), sql.OK)
	testing.expect_value(t, execute(&store, #load("customer_trigram.sql", string)), sql.OK)
	testing.expect_value(t, execute(&store, "COMMIT"), sql.OK)
	indexed, indexed_rc = scalar(&store, `SELECT count(*) FROM customer_trigrams f JOIN customer_search_docs d ON d.docid=f.rowid
 WHERE customer_trigrams MATCH 'quartz' AND d.workspace=x'77' AND d.asset_id=x'0000000000000030'`)
	testing.expect(t, indexed_rc == sql.OK && indexed == 1)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, `
 INSERT INTO assets(workspace,id,asset_type,parent_type,parent_id,owner,created_at,updated_at,payload_encoding,payload_raw_len,preview,payload)
 VALUES(x'77',x'0000000000000031',13,0,zeroblob(8),x'',1,1,0,0,x'',x'');
 INSERT INTO ticket_metadata VALUES(x'77',x'0000000000000031',x'',x'',x'',x'',x'',x'',x'',x'757267656e74',42);`), sql.OK)
	testing.expect_value(t, execute(&store, #load("ticket_priority_due.sql", string)), sql.OK)
	testing.expect_value(t, execute(&store, "COMMIT"), sql.OK)
	indexed, indexed_rc = scalar(&store, `SELECT count(*) FROM ticket_metadata INDEXED BY ticket_priority_due
 WHERE workspace=x'77' AND priority=x'757267656e74' AND follow_up_at>0 AND follow_up_at<=42`)
	testing.expect(t, indexed_rc == sql.OK && indexed == 1)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, `
 INSERT INTO assets(workspace,id,asset_type,parent_type,parent_id,owner,created_at,updated_at,payload_encoding,payload_raw_len,preview,payload)
 VALUES(x'77',x'0000000000000032',14,2,x'0000000000000031',x'',5,5,0,0,x'',x''),
 (x'77',x'0000000000000033',14,2,x'0000000000000031',x'',3,3,0,0,x'',x''),
 (x'77',x'0000000000000034',14,2,x'0000000000000031',x'',8,8,0,0,x'',x'');
 INSERT INTO ticket_entry_metadata SELECT workspace,id,parent_id,x'',created_at FROM assets
 WHERE workspace=x'77' AND asset_type=14 AND id!=x'0000000000000034';`), sql.OK)
	testing.expect_value(t, execute(&store, #load("ticket_activity.sql", string)), sql.OK)
	testing.expect_value(t, execute(&store, "COMMIT"), sql.OK)
	activity_query :: "SELECT last_activity_at FROM ticket_activity WHERE workspace=x'77' AND asset_id=x'0000000000000031'"
	activity, activity_rc := scalar(&store, activity_query)
	testing.expect(t, activity_rc == sql.OK && activity == 5)
	total_query :: "SELECT coalesce((SELECT total FROM ticket_workspace_counts WHERE workspace=x'77'),0)"
	total, total_rc := scalar(&store, total_query)
	testing.expect(t, total_rc == sql.OK && total == 1)
	testing.expect_value(t, execute(&store, "PRAGMA foreign_keys=ON"), sql.OK)
	// Restoring metadata omitted before the migration must also repair rank.
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, `INSERT INTO ticket_entry_metadata
 SELECT workspace,id,parent_id,x'',created_at FROM assets WHERE workspace=x'77' AND id=x'0000000000000034'`), sql.OK)
	activity, activity_rc = scalar(&store, activity_query)
	testing.expect(t, activity_rc == sql.OK && activity == 8)
	testing.expect_value(t, rollback(&store), sql.OK)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, "DELETE FROM assets WHERE workspace=x'77' AND id=x'0000000000000032'"), sql.OK)
	activity, activity_rc = scalar(&store, activity_query)
	testing.expect(t, activity_rc == sql.OK && activity == 3)
	testing.expect_value(t, execute(&store, "DELETE FROM assets WHERE workspace=x'77' AND id=x'0000000000000031'"), sql.OK)
	total, total_rc = scalar(&store, total_query)
	testing.expect(t, total_rc == sql.OK && total == 0)
	testing.expect_value(t, rollback(&store), sql.OK)
	total, total_rc = scalar(&store, total_query)
	testing.expect(t, total_rc == sql.OK && total == 1)
	activity, activity_rc = scalar(&store, activity_query)
	testing.expect(t, activity_rc == sql.OK && activity == 5)
	// Seed two answers in reverse point order on schema 22 before indexing them.
	if !testing.expect_value(
		t,
		execute(
			&store,
			`
 INSERT INTO assets(workspace,id,asset_type,parent_type,parent_id,owner,created_at,updated_at,payload_encoding,payload_raw_len,preview,payload)
 VALUES(x'77',x'0000000000000040',18,0,zeroblob(8),x'',1,1,0,0,x'',x''),
 (x'77',x'0000000000000041',19,0,zeroblob(8),x'',1,1,0,1,x'',x'41'),
 (x'77',x'8000000000000000',19,0,zeroblob(8),x'',1,1,0,1,x'',x'42'),
 (x'77',x'0000000000000044',19,0,zeroblob(8),x'',1,1,0,1,x'',x'43');
 INSERT INTO review_runs(workspace,id,form_id,label,kind,previous_run,revision)
 VALUES(x'77',x'0000000000000042',x'0000000000000040',x'','qa',zeroblob(8),1),
 (x'77',x'0000000000000045',x'0000000000000040',x'','qa',zeroblob(8),1);
 INSERT INTO review_participants VALUES(x'77',x'0000000000000042',x'0000000000000043','staff',x'61',x'41',1,zeroblob(8)),
 (x'77',x'0000000000000045',x'0000000000000043','staff',x'61',x'41',1,zeroblob(8));
 INSERT INTO review_answers VALUES
 (x'77',x'0000000000000042',x'0000000000000043',x'32',x'0000000000000041'),
 (x'77',x'0000000000000042',x'0000000000000043',x'31',x'8000000000000000'),
 (x'77',x'0000000000000045',x'0000000000000043',x'31',x'0000000000000044');`,
		),
		sql.OK,
	) {
		return
	}
	review_migration :: #load("review_answers_run_order.sql", string)
	testing.expect_value(t, begin(&store), sql.OK)
	if !testing.expect_value(t, execute(&store, review_migration), sql.OK) do return
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 22)
	// Reapplying the non-idempotent CREATE INDEX also checks that it rolled back.
	testing.expect_value(t, begin(&store), sql.OK)
	if !testing.expect_value(t, execute(&store, review_migration), sql.OK) do return
	testing.expect_value(t, commit(&store), sql.OK)
	// Backfill both fault types from schema 23, including a closed slice.
	testing.expect_value(t, begin(&store), sql.OK)
	if !testing.expect_value(t, execute(&store, `
 INSERT INTO assets(workspace,id,asset_type,parent_type,parent_id,owner,created_at,updated_at,payload_encoding,payload_raw_len,preview,payload)
 VALUES(x'77',x'0000000000000051',11,0,zeroblob(8),x'',1,1,0,0,x'',x''),
       (x'77',x'0000000000000052',11,0,zeroblob(8),x'',1,1,0,0,x'',x'');
 INSERT INTO slice_metadata(workspace,asset_id,name,owner,outcome,closed,closed_at,closed_by)
 VALUES(x'77',x'0000000000000051',x'41',x'',x'',0,0,x''),
       (x'77',x'0000000000000052',x'42',x'',x'',1,1,x'');`), sql.OK) {
		return
	}
	if !testing.expect_value(t, finalize_slices(&store), sql.OK) do return
	if !testing.expect_value(t, execute(&store, `
 UPDATE slice_summaries SET todo=65536 WHERE workspace=x'77' AND slice_id=x'0000000000000051';
 DELETE FROM slice_summaries WHERE workspace=x'77' AND slice_id=x'0000000000000052';`), sql.OK) {
		return
	}
	testing.expect_value(t, commit(&store), sql.OK)
	slice_register_migration :: #load("slice_register_counts.sql", string)
	testing.expect_value(t, begin(&store), sql.OK)
	if !testing.expect_value(t, execute(&store, slice_register_migration), sql.OK) do return
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 23)
	testing.expect_value(t, begin(&store), sql.OK)
	if !testing.expect_value(t, execute(&store, slice_register_migration), sql.OK) do return
	testing.expect_value(t, commit(&store), sql.OK)
	for query in ([?]cstring{
		"SELECT count(*) FROM slice_register_totals WHERE workspace=x'77' AND total=1 AND closed=0",
		"SELECT count(*) FROM slice_register_totals WHERE workspace=x'77' AND total=1 AND closed=1",
		"SELECT count(*) FROM slice_register_issues WHERE workspace=x'77' AND slice_id=x'0000000000000051' AND closed=0 AND issue=2",
		"SELECT count(*) FROM slice_register_issues WHERE workspace=x'77' AND slice_id=x'0000000000000052' AND closed=1 AND issue=1",
	}) {
		actual, status := scalar(&store, query)
		testing.expect_value(t, status, sql.OK)
		testing.expect_value(t, actual, 1)
	}
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 24)
	testing.expect_value(t, begin(&store), sql.OK)
	if !testing.expect_value(t, execute(&store, #load("task_priority_page.sql", string)), sql.OK) do return
	testing.expect_value(t, commit(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 25)
	testing.expect_value(t, execute(&store, "UPDATE tasks SET blocked_by=x'0000000000000001' WHERE workspace=x'75706772616465'"), sql.OK)
	blocked_migration :: #load("task_blocked_page.sql", string)
	testing.expect_value(t, begin(&store), sql.OK)
	if !testing.expect_value(t, execute(&store, blocked_migration), sql.OK) do return
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 25)
	testing.expect_value(t, begin(&store), sql.OK)
	if !testing.expect_value(t, execute(&store, blocked_migration), sql.OK) do return
	testing.expect_value(t, commit(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 26)
	revision_migration :: #load("work_order_revision.sql", string)
	testing.expect_value(t, begin(&store), sql.OK)
	if !testing.expect_value(t, execute(&store, revision_migration), sql.OK) do return
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 26)
	testing.expect_value(t, begin(&store), sql.OK)
	if !testing.expect_value(t, execute(&store, revision_migration), sql.OK) do return
	testing.expect_value(t, commit(&store), sql.OK)
	color_migration :: #load("task_color_page.sql", string)
	testing.expect_value(t, begin(&store), sql.OK)
	if !testing.expect_value(t, execute(&store, color_migration), sql.OK) do return
	testing.expect_value(t, rollback(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 27)
	testing.expect_value(t, begin(&store), sql.OK)
	if !testing.expect_value(t, execute(&store, color_migration), sql.OK) do return
	testing.expect_value(t, commit(&store), sql.OK)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 28)
	title_migration :: #load("ticket_title_page.sql", string)
	if !testing.expect_value(t, sql.register_lower(store.db), sql.OK) do return
	if !testing.expect_value(t, execute(&store, `UPDATE ticket_metadata SET title=CAST('ÄPFEL' AS BLOB) WHERE workspace=x'77'`), sql.OK) do return
	if !testing.expect_value(t, begin(&store), sql.OK) do return
	if !testing.expect_value(t, execute(&store, title_migration), sql.OK) do return
	if !testing.expect_value(t, rollback(&store), sql.OK) do return
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 28)
	if !testing.expect_value(t, begin(&store), sql.OK) do return
	if !testing.expect_value(t, execute(&store, title_migration), sql.OK) do return
	if !testing.expect_value(t, commit(&store), sql.OK) do return
	overview_migration :: #load("overview_hours.sql", string)
	for retry in 0 ..< 2 {
		if !testing.expect_value(t, begin(&store), sql.OK) do return
		if !testing.expect_value(t, execute(&store, overview_migration), sql.OK) do return
		rows, rows_rc := scalar(&store, "SELECT count(*) FROM overview_counts WHERE workspace=x'77' AND n=1 AND ((kind=0 AND bucket IN (0,5)) OR (kind=1 AND bucket=-1))")
		testing.expect(t, rows_rc == sql.OK && rows == 3)
		if retry == 0 {
			if !testing.expect_value(t, rollback(&store), sql.OK) do return
			version, version_rc = scalar(&store, "PRAGMA user_version")
			testing.expect(t, version_rc == sql.OK && version == 29)
		} else if !testing.expect_value(t, commit(&store), sql.OK) do return
	}
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 30)
	seed_ack :: `INSERT INTO chronicle_inputs(workspace,source_id,note_id,epoch,captured_at,expires_at,actor_id,actor_name,operation,
 before_present,after_present,before_version,after_version,before_bytes,after_bytes,before_hash,after_hash,state,reason)
 VALUES(x'77',x'0000000000000003',x'0000000000000002',1,1,2,x'',x'',1,0,1,0,1,0,0,x'',x'',2,x'');`
	if !testing.expect_value(t, execute(&store, seed_ack), sql.OK) do return
	if !testing.expect_value(t, begin(&store), sql.OK) do return
	if !testing.expect_value(t, execute(&store, #load("chronicle_status.sql", string)), sql.OK) do return
	if !testing.expect_value(t, commit(&store), sql.OK) do return
	ack, ack_rc := scalar(
		&store,
		`SELECT count(*) FROM chronicle_inputs INDEXED BY chronicle_ack_note
 WHERE workspace=x'77' AND note_id=x'0000000000000002' AND state=2`,
	)
	testing.expect(t, ack_rc == sql.OK && ack == 1)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 31)
	seed_pending :: `INSERT INTO chronicle_inputs(workspace,source_id,note_id,epoch,captured_at,expires_at,actor_id,actor_name,operation,
 before_present,after_present,before_version,after_version,before_bytes,after_bytes,before_hash,after_hash,state,reason)
 VALUES(x'77',x'0000000000000004',x'0000000000000002',1,1,10,x'',x'',1,0,1,0,1,0,0,x'',x'',0,x'');`
	if !testing.expect_value(t, execute(&store, seed_pending), sql.OK) do return
	if !testing.expect_value(t, begin(&store), sql.OK) do return
	if !testing.expect_value(t, execute(&store, #load("chronicle_pending_status.sql", string)), sql.OK) do return
	if !testing.expect_value(t, commit(&store), sql.OK) do return
	pending, pending_rc := scalar(
		&store,
		`SELECT count(*) FROM chronicle_inputs INDEXED BY chronicle_pending_status
 WHERE workspace=x'77' AND note_id=x'0000000000000002' AND state=0 AND expires_at>5`,
	)
	testing.expect(t, pending_rc == sql.OK && pending == 1)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 32)
	due_migration :: #load("task_due_page.sql", string)
	for retry in 0 ..< 2 {
		if !testing.expect_value(t, begin(&store), sql.OK) do return
		if !testing.expect_value(t, execute(&store, due_migration), sql.OK) do return
		if retry == 0 {
			if !testing.expect_value(t, rollback(&store), sql.OK) do return
			version, version_rc = scalar(&store, "PRAGMA user_version")
			testing.expect(t, version_rc == sql.OK && version == 32)
		} else if !testing.expect_value(t, commit(&store), sql.OK) do return
	}
	for query in ([2]cstring{
		"SELECT count(*) FROM tasks INDEXED BY tasks_due_page_asc WHERE workspace=x'75706772616465' AND (due_at=0)=0 AND id=x'ffffffffffffffff'",
		"SELECT count(*) FROM tasks INDEXED BY tasks_due_page_desc WHERE workspace=x'75706772616465' AND (due_at=0)=0 AND id=x'ffffffffffffffff'",
	}) {
		rows, rows_rc := scalar(&store, query)
		testing.expect(t, rows_rc == sql.OK && rows == 1)
	}
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 33)
	overdue_migration :: #load("task_overdue.sql", string)
	for retry in 0 ..< 2 {
		if !testing.expect_value(t, begin(&store), sql.OK) do return
		if !testing.expect_value(t, execute(&store, overdue_migration), sql.OK) do return
		if retry == 0 {
			if !testing.expect_value(t, rollback(&store), sql.OK) do return
			version, version_rc = scalar(&store, "PRAGMA user_version")
			testing.expect(t, version_rc == sql.OK && version == 33)
		} else if !testing.expect_value(t, commit(&store), sql.OK) do return
	}
	overdue, overdue_rc := scalar(
		&store,
		`SELECT count(*) FROM tasks INDEXED BY tasks_overdue
 WHERE workspace=x'75706772616465' AND +status BETWEEN 0 AND 2 AND due_at>0 AND due_at<20 AND id=x'ffffffffffffffff'`,
	)
	testing.expect(t, overdue_rc == sql.OK && overdue == 1)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 34)
	created_migration :: #load("task_created_page.sql", string)
	for retry in 0 ..< 2 {
		if !testing.expect_value(t, begin(&store), sql.OK) do return
		if !testing.expect_value(t, execute(&store, created_migration), sql.OK) do return
		if retry == 0 {
			if !testing.expect_value(t, rollback(&store), sql.OK) do return
			version, version_rc = scalar(&store, "PRAGMA user_version")
			testing.expect(t, version_rc == sql.OK && version == 34)
		} else if !testing.expect_value(t, commit(&store), sql.OK) do return
	}
	for query in ([2]cstring{"SELECT count(*) FROM tasks INDEXED BY tasks_created_asc WHERE workspace=x'75706772616465' AND id=x'ffffffffffffffff'", "SELECT count(*) FROM tasks INDEXED BY tasks_created_desc WHERE workspace=x'75706772616465' AND id=x'ffffffffffffffff'"}) {
		rows, rows_rc := scalar(&store, query)
		testing.expect(t, rows_rc == sql.OK && rows == 1)
	}
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 35)
	task_title_migration :: #load("task_title_page.sql", string)
	if !testing.expect_value(t, begin(&store), sql.OK) do return
	if !testing.expect_value(t, execute(&store, task_title_migration), sql.OK) do return
	if !testing.expect_value(t, rollback(&store), sql.OK) do return
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 35)
	if !testing.expect_value(t, begin(&store), sql.OK) do return
	if !testing.expect_value(t, execute(&store, task_title_migration), sql.OK) do return
	if !testing.expect_value(t, commit(&store), sql.OK) do return
	for query in ([2]cstring{"SELECT count(*) FROM tasks INDEXED BY tasks_title_asc WHERE workspace=x'75706772616465' AND id=x'ffffffffffffffff'", "SELECT count(*) FROM tasks INDEXED BY tasks_title_desc WHERE workspace=x'75706772616465' AND id=x'ffffffffffffffff'"}) {
		rows, rows_rc := scalar(&store, query)
		testing.expect(t, rows_rc == sql.OK && rows == 1)
	}
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 36)
	priority_migration :: #load("ticket_priority_page.sql", string)
	if !testing.expect_value(t, begin(&store), sql.OK) do return
	if !testing.expect_value(t, execute(&store, priority_migration), sql.OK) do return
	if !testing.expect_value(t, rollback(&store), sql.OK) do return
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 36)
	if !testing.expect_value(t, begin(&store), sql.OK) do return
	if !testing.expect_value(t, execute(&store, priority_migration), sql.OK) do return
	if !testing.expect_value(t, commit(&store), sql.OK) do return
	for query in ([2]cstring{`SELECT count(*) FROM ticket_metadata INDEXED BY ticket_priority_order WHERE workspace=x'77' AND priority_key=3`, `SELECT count(*) FROM ticket_metadata INDEXED BY ticket_priority_filtered_order WHERE workspace=x'77' AND status=x'' AND assignee=x'' AND priority_key=3`}) {
		rows, rows_rc := scalar(&store, query)
		testing.expect(t, rows_rc == sql.OK && rows == 1)
	}
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 37)
	if !testing.expect_value(t, begin(&store), sql.OK) do return
	if !testing.expect_value(t, execute(&store, #load("ticket_read_floor.sql", string)), sql.OK) do return
	if !testing.expect_value(t, commit(&store), sql.OK) do return
	floors, floors_rc := scalar(&store, "SELECT count(*) FROM ticket_read_floor")
	testing.expect(t, floors_rc == sql.OK && floors == 0)
	// One grouped open slice and one ungrouped closed slice before migration.
	if !testing.expect_value(t, execute(&store, "UPDATE slice_metadata SET group_id=x'0000000000000053' WHERE workspace=x'77' AND closed=0"), sql.OK) do return
	migration :: #load("slice_ungrouped_counts.sql", string)
	if !testing.expect_value(t, begin(&store), sql.OK) do return
	if !testing.expect_value(t, execute(&store, migration), sql.OK) do return
	if !testing.expect_value(t, rollback(&store), sql.OK) do return
	if !testing.expect_value(t, begin(&store), sql.OK) do return
	if !testing.expect_value(t, execute(&store, migration), sql.OK) do return
	if !testing.expect_value(t, commit(&store), sql.OK) do return
	for query in ([?]cstring{
		"SELECT count(*) FROM slice_register_totals WHERE workspace=x'77' AND closed=0 AND total=1 AND ungrouped=0",
		"SELECT count(*) FROM slice_register_totals WHERE workspace=x'77' AND closed=1 AND total=1 AND ungrouped=1",
	}) {
		rows, status := scalar(&store, query)
		testing.expect(t, status == sql.OK && rows == 1)
	}
	testing.expect_value(t, begin(&store), sql.OK)
	for edit in ([?]string{
		"UPDATE slice_metadata SET closed=0,group_id=x'0000000000000053' WHERE workspace=x'77' AND closed=1",
		"UPDATE slice_metadata SET group_id=zeroblob(8) WHERE workspace=x'77'",
		"DELETE FROM slice_metadata WHERE workspace=x'77' AND asset_id=x'0000000000000051'",
	}) {
		if !testing.expect_value(t, execute(&store, edit), sql.OK) do return
		mismatches, status := scalar(&store, `SELECT count(*) FROM slice_register_totals t
 WHERE t.workspace=x'77' AND (t.total!=(SELECT count(*) FROM slice_metadata m WHERE m.workspace=t.workspace AND m.closed=t.closed)
 OR t.ungrouped!=(SELECT count(*) FROM slice_metadata m WHERE m.workspace=t.workspace AND m.closed=t.closed AND m.group_id=zeroblob(8)))`)
		testing.expect(t, status == sql.OK && mismatches == 0)
	}
	testing.expect_value(t, rollback(&store), sql.OK)
	if !testing.expect_value(t, begin(&store), sql.OK) do return
	if !testing.expect_value(t, execute(&store, "UPDATE slice_metadata SET name=CAST('Äpfel' AS BLOB) WHERE workspace=x'77' AND closed=0"), sql.OK) do return
	if !testing.expect_value(t, execute(&store, #load("slice_name_search.sql", string)), sql.OK) do return
	if !testing.expect_value(t, commit(&store), sql.OK) do return
	search_matches, search_rc := scalar(&store, `SELECT count(*) FROM slice_name_trigrams
 JOIN slice_name_docs d ON d.docid=slice_name_trigrams.rowid
 WHERE slice_name_trigrams MATCH 'äpf' AND d.workspace=x'77' AND d.group_id=x'0000000000000053'`)
	testing.expect(t, search_rc == sql.OK && search_matches == 1)
	if !testing.expect_value(t, begin(&store), sql.OK) do return
	if !testing.expect_value(t, execute(&store, "UPDATE slice_metadata SET name=CAST('Birne' AS BLOB) WHERE workspace=x'77' AND closed=0"), sql.OK) do return
	search_matches, search_rc = scalar(&store, `SELECT (SELECT count(*) FROM slice_name_trigrams WHERE slice_name_trigrams MATCH 'äpf')=0
 AND (SELECT count(*) FROM slice_name_trigrams WHERE slice_name_trigrams MATCH 'bir')=1`)
	testing.expect(t, search_rc == sql.OK && search_matches == 1)
	if !testing.expect_value(t, rollback(&store), sql.OK) do return
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 40)
	if !testing.expect_value(t, begin(&store), sql.OK) do return
	if !testing.expect_value(t, execute(&store, #load("ticket_search_rank.sql", string)), sql.OK) do return
	if !testing.expect_value(t, execute(&store, #load("customer_projects.sql", string)), sql.OK) do return
	if !testing.expect_value(t, execute(&store, #load("project_inspector.sql", string)), sql.OK) do return
	if !testing.expect_value(t, commit(&store), sql.OK) do return
	create_receipts :: #load("operation_receipts.sql", string)
	if !testing.expect_value(t, begin(&store), sql.OK) do return
	if !testing.expect_value(t, execute(&store, create_receipts), sql.OK) do return
	if !testing.expect_value(t, rollback(&store), sql.OK) do return
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == 43)
	rejected, old_schema_rc = open(path, create = true)
	testing.expect(t, old_schema_rc == sql.NOTADB && rejected.db == nil)
	if !testing.expect_value(t, begin(&store), sql.OK) do return
	if !testing.expect_value(t, execute(&store, create_receipts), sql.OK) do return
	if !testing.expect_value(t, commit(&store), sql.OK) do return
	operations, operations_rc := scalar(&store, "SELECT count(*) FROM operation_receipts")
	testing.expect(t, operations_rc == sql.OK && operations == 0)
	version, version_rc = scalar(&store, "PRAGMA user_version")
	testing.expect(t, version_rc == sql.OK && version == SCHEMA_VERSION)
	indexed, indexed_rc = scalar(&store, `SELECT count(*) FROM ticket_metadata INDEXED BY ticket_title_order
 WHERE workspace=x'77' AND asset_id=x'0000000000000031' AND title_key=CAST('äpfel' AS BLOB)`)
	testing.expect(t, indexed_rc == sql.OK && indexed == 1)
	integrity, integrity_rc := scalar(&store, "SELECT count(*) FROM pragma_integrity_check WHERE integrity_check!='ok'")
	testing.expect(t, integrity_rc == sql.OK && integrity == 0)
	testing.expect_value(t, close(&store), sql.OK)
	store, rc = open(path)
	if !testing.expect_value(t, rc, sql.OK) do return
	if !testing.expect_value(t, begin(&store), sql.OK) do return
	insert_operation :: `INSERT INTO operation_receipts SELECT workspace,x'01',zeroblob(16),zeroblob(32),21,id
 FROM tasks WHERE workspace=x'75706772616465' AND id=x'ffffffffffffffff'`
	if !testing.expect_value(t, execute(&store, insert_operation), sql.OK) do return
	testing.expect_value(t, execute(&store, insert_operation), sql.CONSTRAINT)
	for invalid in ([?]string{
		"UPDATE operation_receipts SET operation_id=zeroblob(15)",
		"UPDATE operation_receipts SET fingerprint=zeroblob(33)",
		"UPDATE operation_receipts SET opcode=NULL",
		"UPDATE operation_receipts SET result=zeroblob(7)",
		"UPDATE operation_receipts SET result=zeroblob(2573)",
	}) {
		testing.expect_value(t, execute(&store, invalid), sql.CONSTRAINT)
	}
	testing.expect_value(t, execute(&store, "DELETE FROM tasks WHERE workspace=x'75706772616465' AND id=x'ffffffffffffffff'"), sql.OK)
	operations, operations_rc = scalar(&store, "SELECT count(*) FROM operation_receipts WHERE opcode=21 AND result=x'ffffffffffffffff'")
	testing.expect(t, operations_rc == sql.OK && operations == 1)
	testing.expect_value(t, execute(&store, "UPDATE operation_receipts SET result=zeroblob(2572)"), sql.OK)
	if !testing.expect_value(t, rollback(&store), sql.OK) do return
	// Exercise the projection across both sides of the join, including FK
	// cascade deletion, then verify rollback restores the backfilled counts.
	overview_matches :: `SELECT NOT EXISTS(SELECT * FROM overview_counts EXCEPT SELECT * FROM overview_backfill)
 AND NOT EXISTS(SELECT * FROM overview_backfill EXCEPT SELECT * FROM overview_counts)`
	if !testing.expect_value(t, begin(&store), sql.OK) do return
	for change in ([?]cstring{
		"UPDATE slice_summaries SET work=31,blocked=3,oldest=7200000000001 WHERE workspace=x'77' AND slice_id=x'0000000000000051'",
		"UPDATE slice_summaries SET oldest=7200000000002 WHERE workspace=x'77' AND slice_id=x'0000000000000051'",
		"UPDATE slice_metadata SET closed=1 WHERE workspace=x'77' AND asset_id=x'0000000000000051'",
		"UPDATE slice_metadata SET closed=0 WHERE workspace=x'77' AND asset_id=x'0000000000000051'",
		"DELETE FROM slice_summaries WHERE workspace=x'77' AND slice_id=x'0000000000000051'",
		"INSERT INTO slice_summaries(workspace,slice_id,oldest) VALUES(x'77',x'0000000000000051',3600000000000)",
		"DELETE FROM assets WHERE workspace=x'77' AND id=x'0000000000000051'",
	}) {
		if !testing.expect_value(t, execute(&store, string(change)), sql.OK) do return
		matches, matches_rc := scalar(&store, overview_matches)
		testing.expect(t, matches_rc == sql.OK && matches == 1, string(change))
	}
	if !testing.expect_value(t, rollback(&store), sql.OK) do return
	matches, matches_rc := scalar(&store, overview_matches)
	testing.expect(t, matches_rc == sql.OK && matches == 1)
	revision_rows, revision_rc := scalar(&store, "SELECT count(*) FROM work_order_revision")
	testing.expect(t, revision_rc == sql.OK && revision_rows == 0)
	testing.expect_value(t, execute(&store, "UPDATE tasks SET priority=priority+1 WHERE workspace=x'75706772616465'"), sql.OK)
	revision: i64
	revision, revision_rc = scalar(&store, "SELECT revision FROM work_order_revision WHERE workspace=x'75706772616465'")
	testing.expect(t, revision_rc == sql.OK && revision == 1)
	preserved, preserved_rc := scalar(
		&store,
		"SELECT count(*) FROM tasks WHERE workspace=x'75706772616465' AND id=x'ffffffffffffffff' AND title=x'707265736572766564' AND status=1",
	)
	testing.expect(t, preserved_rc == sql.OK && preserved == 1)
	for query in ([?]cstring{
		"SELECT id=x'ffffffffffffffff' FROM tasks INDEXED BY tasks_priority_asc WHERE workspace=x'75706772616465' AND status BETWEEN 0 AND 3 ORDER BY priority,id LIMIT 1",
		"SELECT id=x'ffffffffffffffff' FROM tasks INDEXED BY tasks_priority_desc WHERE workspace=x'75706772616465' AND status BETWEEN 0 AND 3 ORDER BY priority DESC,id LIMIT 1",
		"SELECT id=x'ffffffffffffffff' FROM tasks INDEXED BY tasks_blocked_page WHERE workspace=x'75706772616465' AND status BETWEEN 0 AND 3 AND blocked_by!=x'0000000000000000' ORDER BY priority DESC,id LIMIT 1",
		"SELECT total FROM workspace_task_counts WHERE workspace=x'75706772616465' AND status=1",
		`SELECT c.total FROM workspace_task_color_counts c JOIN tasks t USING(workspace,color,status)
 WHERE c.workspace=x'75706772616465' AND t.id=x'ffffffffffffffff'`,
	}) {
		value, status := scalar(&store, query)
		testing.expect_value(t, status, sql.OK)
		testing.expect_value(t, value, 1)
	}
	check, check_rc := scalar(&store, "SELECT count(*) FROM pragma_foreign_key_check")
	testing.expect(t, check_rc == sql.OK && check == 0)
	// Match the production answer read: the plan must seek by run and the
	// result must still contain the original payloads in unsigned asset order.
	answers :: `SELECT a.payload FROM review_answers r JOIN assets a ON a.workspace=r.workspace AND a.id=r.asset_id WHERE r.workspace=?1 AND r.run_id=?2 ORDER BY r.asset_id`
	plan: ^sql.Statement
	if !testing.expect_value(t, sql.prepare_v2(store.db, "EXPLAIN QUERY PLAN " + answers, -1, &plan, nil), sql.OK) do return
	defer sql.finalize(plan)
	seeks_run := false
	for sql.step(plan) == sql.ROW {
		detail := string(sql.column_bytes_view(plan, 3))
		seeks_run ||= strings.contains(detail, "review_answers_run_order") && strings.contains(detail, "run_id=?")
		testing.expect(t, !strings.contains(detail, "TEMP B-TREE"), detail)
	}
	testing.expect(t, seeks_run, "answer reads must seek within the run")
	rows: ^sql.Statement
	if !testing.expect_value(t, sql.prepare_v2(store.db, answers, -1, &rows, nil), sql.OK) do return
	defer sql.finalize(rows)
	if !testing.expect_value(t, sql.bind_bytes(rows, 1, transmute([]byte)string("w")), sql.OK) do return
	if !testing.expect_value(t, sql.bind_id(rows, 2, 0x42), sql.OK) do return
	for payload in ([?]string{"A", "B"}) {
		if !testing.expect_value(t, sql.step(rows), sql.ROW) do return
		testing.expect_value(t, string(sql.column_bytes_view(rows, 0)), payload)
	}
	testing.expect_value(t, sql.step(rows), sql.DONE)
}

@(test)
test_open_requires_recognized_schema_and_explicit_creation :: proc(t: ^testing.T) {
	memory, memory_rc := open(":memory:", create = true)
	defer close(&memory)
	testing.expect(t, memory_rc == sql.ERROR && memory.db == nil, "workspace storage requires WAL support")
	dir, path := test_database_path(t)
	if path == nil do return
	defer test_remove_database(dir, path)
	missing, rc := open(path)
	testing.expect(t, rc != sql.OK && missing.db == nil)
	testing.expect(t, !os.exists(string(path)), "open without create must not create a file")
	store, create_rc := open(path, create = true)
	if !testing.expect_value(t, create_rc, sql.OK) do return
	defer close(&store)
	testing.expect_value(t, execute(&store, "PRAGMA user_version=999"), sql.OK)
	testing.expect_value(t, close(&store), sql.OK)
	rejected, rejected_rc := open(path, create = true)
	testing.expect(t, rejected_rc == sql.NOTADB && rejected.db == nil)
	// An unrelated database must not be adopted just because its application ID
	// and user version are zero. Verify the existing data is untouched.
	foreign_db: ^sql.Database
	testing.expect_value(t, sql.open_v2(path, &foreign_db, sql.OPEN_READWRITE, nil), sql.OK)
	defer sql.close(foreign_db)
	testing.expect_value(
		t,
		sql.exec(foreign_db, "PRAGMA application_id=0; PRAGMA user_version=0; CREATE TABLE keep_me(value); INSERT INTO keep_me VALUES (73)", nil, nil, nil),
		sql.OK,
	)
	rejected, rejected_rc = open(path, create = true)
	testing.expect(t, rejected_rc == sql.NOTADB && rejected.db == nil)
	foreign_store := Store {
		db = foreign_db,
	}
	value, value_rc := scalar(&foreign_store, "SELECT value FROM keep_me")
	testing.expect(t, value_rc == sql.OK && value == 73)
}

@(test)
test_corrupt_attachment_returns_no_partial_task :: proc(t: ^testing.T) {
	dir, path := test_database_path(t)
	if path == nil do return
	defer test_remove_database(dir, path)
	store, rc := open(path, create = true)
	if !testing.expect_value(t, rc, sql.OK) do return
	defer close(&store)
	attachments := [2]pr.Attachment {
		{file_id = transmute([]byte)string("first"), filename = transmute([]byte)string("first.txt"), size = 15},
		{file_id = transmute([]byte)string("second"), filename = transmute([]byte)string("second.txt"), size = 27},
	}
	task := pr.Task {
		id          = 5,
		title       = transmute([]byte)string("owned title"),
		attachments = attachments[:],
	}
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, put_task(&store, "w", &task), sql.OK)
	testing.expect_value(t, commit(&store), sql.OK)
	// Simulate malformed persisted input after one attachment has been decoded.
	// The normal writer cannot produce this value. Memory tracking checks cleanup.
	testing.expect_value(t, execute(&store, "PRAGMA ignore_check_constraints=ON; UPDATE task_attachments SET size=x'01' WHERE ordinal=1"), sql.OK)
	got, found, read_rc := get_task(&store, "w", 0, 5)
	defer destroy_task(&got)
	testing.expect(t, read_rc == sql.CORRUPT && !found)
	testing.expect(t, got.id == 0 && len(got.title) == 0 && len(got.attachments) == 0)
	testing.expect_value(t, close(&store), sql.OK)
}

@(test)
test_workspace_schema_membership_and_projection_isolation :: proc(t: ^testing.T) {
	dir, path := test_database_path(t)
	if path == nil do return
	defer test_remove_database(dir, path)
	store, rc := open(path, create = true)
	if !testing.expect_value(t, rc, sql.OK) do return
	defer close(&store)
	// Mixed endpoint types and unsigned IDs exercise canonical pair ordering.
	testing.expect_value(
		t,
		execute(
			&store,
			`
		INSERT INTO edges VALUES (x'61',x'0000000000000001',1,x'ffffffffffffffff',2,x'0000000000000002',7,0,x'');
		INSERT INTO edges VALUES (x'62',x'0000000000000001',2,x'0000000000000002',1,x'ffffffffffffffff',7,0,x'');
		INSERT INTO edges VALUES (x'61',x'0000000000000003',2,x'0000000000000002',1,x'ffffffffffffffff',2,0,x'');
		INSERT INTO edges VALUES (x'61',x'0000000000000004',2,x'0000000000000002',1,x'ffffffffffffffff',2,0,x'');
	`,
		),
		sql.OK,
	)
	testing.expect_value(
		t,
		execute(&store, `INSERT INTO edges VALUES (x'61',x'0000000000000002',2,x'0000000000000002',1,x'ffffffffffffffff',7,0,x'')`),
		sql.CONSTRAINT,
	)
	testing.expect_value(
		t,
		execute(
			&store,
			`
		INSERT INTO assets VALUES (x'61',x'ffffffffffffffff',5,0,zeroblob(8),x'',0,0,0,0,x'00ff',x'00ff');
		INSERT INTO assets SELECT x'62',id,asset_type,parent_type,parent_id,owner,created_at,updated_at,payload_encoding,payload_raw_len,preview,payload FROM assets;
		INSERT INTO note_tags VALUES (x'61',x'ffffffffffffffff',x'746167',3);
		INSERT INTO note_tags VALUES (x'62',x'ffffffffffffffff',x'746167',5);
		INSERT INTO asset_attachments VALUES (x'61',x'ffffffffffffffff',0,x'66',x'6e',x'ffffffffffffffff',x'',-1);
	`,
		),
		sql.OK,
	)
	testing.expect_value(t, begin(&store), sql.OK)
	testing.expect_value(t, execute(&store, "DELETE FROM assets WHERE workspace=x'61'"), sql.OK)
	tags, tags_rc := scalar(&store, "SELECT sum(updated_at) FROM note_tags")
	testing.expect(t, tags_rc == sql.OK && tags == 5)
	files, files_rc := scalar(&store, "SELECT count(*) FROM asset_attachments")
	testing.expect(t, files_rc == sql.OK && files == 0)
	testing.expect_value(t, rollback(&store), sql.OK)
	tags, tags_rc = scalar(&store, "SELECT sum(updated_at) FROM note_tags")
	testing.expect(t, tags_rc == sql.OK && tags == 8)
	// A revoked DM must survive reopen; membership is not inferred from history.
	testing.expect_value(t, execute(&store, "INSERT INTO dm_conversations VALUES(x'61',x'8000000000000007',x'61',x'62',0)"), sql.OK)
	testing.expect_value(t, execute(&store, "INSERT INTO dm_conversations VALUES(x'61',x'8000000000000008',x'62',x'61',3)"), sql.CONSTRAINT)
	testing.expect_value(t, close(&store), sql.OK)
	store, rc = open(path)
	if !testing.expect_value(t, rc, sql.OK) do return
	revoked, revoked_rc := scalar(&store, "SELECT count(*) FROM dm_conversations WHERE members=0")
	testing.expect(t, revoked_rc == sql.OK && revoked == 1)
	check, check_rc := scalar(&store, "SELECT count(*) FROM pragma_foreign_key_check")
	testing.expect(t, check_rc == sql.OK && check == 0)
}
