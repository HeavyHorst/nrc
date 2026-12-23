package main

import "core:c"
import "core:fmt"
import "core:strings"
import sql "sqlite"

sqlite_migrate_slice_name_search :: proc(dir: string, target: i64 = 40) -> bool {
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
		version = sqlite_slice_name_migration_shard(path, preflight = true, target = target)
		if version == 0 do return false
	}
	for version, shard in versions {
		path := sqlite_shard_path(dir, m.generation, shard); defer delete(path)
		if sqlite_slice_name_migration_shard(path, upgrade = version < target, target = target) == 0 do return false
	}
	fmt.printf("Verified schema %d on all NRC shards\n", target)
	return true
}

// Returns the schema version on success, or zero on error.
sqlite_slice_name_migration_shard :: proc(path: string, preflight := false, upgrade := false, target: i64 = 40) -> i64 {
	name := strings.clone_to_cstring(path); defer delete(name)
	database: ^sql.Database
	defer if database != nil do sql.close(database)
	rc := sql.open_v2(name, &database, upgrade ? sql.OPEN_READWRITE : sql.OPEN_READONLY, nil)
	if rc == sql.OK {
		if preflight {
			version, status := sqlite_slice_name_migration_scalar(
				database,
				`SELECT user_version FROM pragma_user_version, pragma_application_id, pragma_journal_mode
 WHERE application_id=0x4e524351 AND journal_mode='wal'`,
			)
			if status != sql.OK || (version != target - 1 && version != target) {
				fmt.eprintf("Expected an NRC WAL shard at schema %d or %d: %s\n", target - 1, target, path)
				return 0
			}
			if version == target || target >= 43 {
				check: cstring = `SELECT count(*)=9 FROM sqlite_schema
 WHERE (type='table' AND name IN ('slice_name_docs','slice_name_trigrams'))
 OR (type='index' AND tbl_name='slice_name_docs' AND name IN ('slice_docs_workspace','slice_docs_owner','slice_docs_group'))
 OR (type='trigger' AND tbl_name='slice_metadata' AND name IN ('slice_name_insert','slice_name_delete','slice_name_rename','slice_name_scope'))`
				if target == 41 do check = `SELECT count(*)=13 FROM sqlite_schema
 WHERE (type='table' AND name IN ('ticket_search_rank','ticket_rank_trigrams','ticket_search_overflow','ticket_rank_pending','ticket_rank_workspaces'))
 OR (type='index' AND name IN ('ticket_search_docs_family','ticket_search_rank_order'))
 OR (type='view' AND name='ticket_rank_documents')
 OR (type='trigger' AND name IN ('ticket_rank_doc_insert','ticket_rank_doc_delete','ticket_rank_activity_delete','ticket_rank_activity_update','ticket_rank_refresh'))`
				PROJECT_CHECK :: `SELECT count(*)=19 AND (SELECT count(*) FROM pragma_table_info('customer_project_comments') WHERE name IN ('staff_subject','previous_other'))=2 FROM sqlite_schema
 WHERE (type='table' AND name IN ('customer_projects','customer_project_members','customer_project_tasks','customer_project_comments','customer_project_files','customer_project_links','customer_project_people','customer_project_staff'))
 OR (type='index' AND name IN ('customer_project_members_account','customer_project_member_key','customer_projects_company','customer_project_urgent','customer_project_ticket_target','customer_project_assigned','customer_project_deadlines'))
 OR (type='view' AND name='customer_project_choices') OR (type='trigger' AND name IN ('customer_project_staff_removed','customer_project_member_removed','customer_project_account_changed'))`
				if version >= 42 do check = PROJECT_CHECK
				INSPECTOR_CHECK ::
					`SELECT (` +
					PROJECT_CHECK +
					`) AND count(*)=15 AND EXISTS(SELECT 1 FROM pragma_table_info('customer_project_tasks') WHERE name='group_id') FROM sqlite_schema
 WHERE (type='table' AND name IN ('customer_project_counts','customer_project_targets','customer_project_groups')) OR
 (type='index' AND name IN ('project_target_ticket_delete','project_group_page','project_group_tasks','project_group_urgent')) OR
 (type='trigger' AND name IN ('project_count_add','project_count_remove','project_count_change','project_target_add','project_target_remove','project_group_count_add','project_group_count_remove','project_group_count_change'))`
				if version == 43 do check = INSPECTOR_CHECK
				if target == 44 && version == 43 do check = `SELECT (` + INSPECTOR_CHECK + `) AND NOT EXISTS(SELECT 1 FROM sqlite_schema WHERE name='operation_receipts')`
				if version == 44 do check = `SELECT (` + INSPECTOR_CHECK + `)
 AND EXISTS(SELECT 1 FROM pragma_table_list WHERE schema='main' AND name='operation_receipts' AND strict AND wr AND ncol=6)
 AND NOT EXISTS(SELECT 1 FROM pragma_foreign_key_list('operation_receipts'))
 AND (SELECT count(*) FROM pragma_table_info('operation_receipts') WHERE "notnull" AND (name,type,pk) IN (
 ('workspace','BLOB',1),('principal','BLOB',2),('operation_id','BLOB',3),('fingerprint','BLOB',0),
 ('opcode','INTEGER',0),('result','BLOB',0)))=6`
				complete, schema_status := sqlite_slice_name_migration_scalar(database, check)
				if schema_status != sql.OK || complete != 1 {
					fmt.eprintf("Unexpected schema-%d shard objects: %s\n", version, path)
					return 0
				}
			}
			return version
		}
		rc = sql.register_lower(database)
		if rc == sql.OK do rc = sql.register_ticket_link_title(database)
		if rc == sql.OK && upgrade {
			rc = sql.exec(database, "PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON; BEGIN IMMEDIATE", nil, nil, nil)
			migration := #load("workspace_db/ticket_search_rank.sql", cstring) if target == 41 else #load("workspace_db/slice_name_search.sql", cstring)
			if target == 42 do migration = #load("workspace_db/customer_projects.sql", cstring)
			if target == 43 do migration = #load("workspace_db/project_inspector.sql", cstring)
			if target == 44 do migration = #load("workspace_db/operation_receipts.sql", cstring)
			if rc == sql.OK do rc = sql.exec(database, migration, nil, nil, nil)
		}
		if rc == sql.OK {
			verified, status := sqlite_slice_name_migration_scalar(
				database,
				`SELECT user_version FROM pragma_user_version
 WHERE (SELECT integrity_check FROM pragma_integrity_check)='ok'
 AND NOT EXISTS(SELECT 1 FROM pragma_foreign_key_check)`,
			)
			rc = status
			if rc == sql.OK && verified != target {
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
	if upgrade do fmt.printf("%s upgraded to schema %d\n", path, target)
	return target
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
