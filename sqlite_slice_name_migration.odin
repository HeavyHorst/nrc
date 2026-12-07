package main

import "core:fmt"
import "core:c"
import "core:strings"
import sql "sqlite"

sqlite_migrate_slice_name_search :: proc(dir: string) -> bool {
	if !storage_layout_is_real_directory(dir) do return false
	lock, locked := acquire_data_directory_lock(dir)
	if !locked {
		fmt.eprintln("Cannot lock the NRC data directory; stop all NRC writers before migrating")
		return false
	}
	defer release_data_directory_lock(&lock)
	m, found, valid := load_storage_layout_manifest(dir)
	if !found || !valid || m.mode != .SQLite_V1 || !sqlite_generation_valid(dir, m.generation) {
		fmt.eprintln("Invalid NRC manifest or incomplete active SQLite generation:", dir)
		return false
	}
	versions: [LOGICAL_SHARD_COUNT]i64
	for &version, shard in versions {
		path := sqlite_shard_path(dir, m.generation, shard); defer delete(path)
		version = sqlite_slice_name_migration_shard(path, preflight = true)
		if version == 0 do return false
	}
	for version, shard in versions {
		path := sqlite_shard_path(dir, m.generation, shard); defer delete(path)
		if sqlite_slice_name_migration_shard(path, upgrade = version == 39) == 0 do return false
	}
	fmt.println("Verified schema 40 on all NRC shards")
	return true
}

// Returns the schema version on success, or zero on error.
sqlite_slice_name_migration_shard :: proc(path: string, preflight := false, upgrade := false) -> i64 {
	name := strings.clone_to_cstring(path); defer delete(name)
	database: ^sql.Database
	defer if database != nil do sql.close(database)
	rc := sql.open_v2(name, &database, upgrade ? sql.OPEN_READWRITE : sql.OPEN_READONLY, nil)
	if rc == sql.OK {
		if preflight {
			version, status := sqlite_slice_name_migration_scalar(database, `SELECT user_version FROM pragma_user_version, pragma_application_id, pragma_journal_mode
 WHERE application_id=0x4e524351 AND journal_mode='wal' AND user_version IN (39,40)`)
			if status != sql.OK || version == 0 {
				fmt.eprintln("Expected an NRC WAL shard at schema 39 or 40:", path)
				return 0
			}
			if version == 40 {
				complete, schema_status := sqlite_slice_name_migration_scalar(database, `SELECT count(*)=9 FROM sqlite_schema
 WHERE (type='table' AND name IN ('slice_name_docs','slice_name_trigrams'))
 OR (type='index' AND tbl_name='slice_name_docs' AND name IN ('slice_docs_workspace','slice_docs_owner','slice_docs_group'))
 OR (type='trigger' AND tbl_name='slice_metadata' AND name IN ('slice_name_insert','slice_name_delete','slice_name_rename','slice_name_scope'))`)
				if schema_status != sql.OK || complete != 1 {
					fmt.eprintln("Schema-40 shard is missing Slice search objects:", path)
					return 0
				}
			}
			return version
		}
		rc = sql.register_lower(database)
		if rc == sql.OK do rc = sql.register_ticket_link_title(database)
		if rc == sql.OK && upgrade {
			rc = sql.exec(database, "PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON; BEGIN IMMEDIATE", nil, nil, nil)
			if rc == sql.OK do rc = sql.exec(database, #load("workspace_db/slice_name_search.sql", cstring), nil, nil, nil)
		}
		if rc == sql.OK {
			verified, status := sqlite_slice_name_migration_scalar(database, `SELECT user_version=40
 AND (SELECT integrity_check FROM pragma_integrity_check)='ok'
 AND NOT EXISTS(SELECT 1 FROM pragma_foreign_key_check) FROM pragma_user_version`)
			rc = status
			if rc == sql.OK && verified != 1 {
				fmt.eprintln("Schema or integrity verification failed:", path)
				return 0
			}
		}
		if rc == sql.OK && upgrade do rc = sql.exec(database, "COMMIT", nil, nil, nil)
	}
	if rc != sql.OK {
		fmt.eprintf("%s: migration failed (SQLite %d: %s)\n", path, rc, sql.errmsg(database))
		return 0 // Closing rolls back any unfinished shard migration.
	}
	if upgrade do fmt.println(path, "upgraded to schema 40")
	return 40
}

sqlite_slice_name_migration_scalar :: proc(database: ^sql.Database, query: cstring) -> (i64, c.int) {
	statement: ^sql.Statement
	rc := sql.prepare_v2(database, query, -1, &statement, nil)
	if rc != sql.OK do return 0, rc
	defer sql.finalize(statement)
	rc = sql.step(statement)
	if rc != sql.ROW do return 0, rc
	return sql.column_int64(statement, 0), sql.OK
}
