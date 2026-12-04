package main

import sql "../../sqlite"
import "core:fmt"
import "core:os"
import "core:strings"

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("Usage: migrate-ticket-title <schema-28-shard.sqlite3> ...")
		os.exit(2)
	}
	for path in os.args[1:] {
		if !migrate(path) do os.exit(1)
		fmt.println(path, "upgraded to schema 29")
	}
}

migrate :: proc(path: string) -> bool {
	name := strings.clone_to_cstring(path); defer delete(name)
	database: ^sql.Database
	rc := sql.open_v2(name, &database, sql.OPEN_READWRITE, nil)
	defer if database != nil do sql.close(database)
	if rc == sql.OK do rc = sql.register_lower(database)
	if rc == sql.OK do rc = sql.exec(database, "PRAGMA synchronous=FULL; BEGIN IMMEDIATE", nil, nil, nil)
	if rc == sql.OK {
		migration := strings.clone_to_cstring(#load("../ticket_title_page.sql", string)); defer delete(migration)
		rc = sql.exec(database, migration, nil, nil, nil)
	}
	if rc == sql.OK do rc = sql.exec(database, "COMMIT", nil, nil, nil)
	if rc != sql.OK {
		fmt.eprintf("%s: migration failed (SQLite %d: %s)\n", path, rc, sql.errmsg(database))
		// Closing the connection rolls back an uncommitted migration.
		return false
	}
	return true
}
