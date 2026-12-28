// Loaded only for the isolated keyed asset crash and its retry. Sample the
// executor's receipt cursor, then the allocated floor on that same connection.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <sqlite3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int sqlite3_step(sqlite3_stmt *s) {
    int (*step)(sqlite3_stmt *) = dlsym(RTLD_NEXT, "sqlite3_step");
    int rc = step(s);
    const char *sql = sqlite3_sql(s);
    static _Thread_local sqlite3 *miss;
    sqlite3 *db = sqlite3_db_handle(s);
    sqlite3_stmt *floor = NULL;
    const unsigned char *id;
    if (sql && strstr(sql, "SELECT opcode,fingerprint,result FROM operation_receipts") == sql) {
        if (rc == SQLITE_DONE) {
            miss = db;
            return rc;
        }
        if (rc != SQLITE_ROW || sqlite3_column_bytes(s, 2) != 8) _exit(92);
        id = sqlite3_column_blob(s, 2);
    } else if (miss == db && sql && !strcmp(sql,
               "UPDATE sequences SET high_water = max(high_water, ?1) WHERE domain = 'asset'")) {
        if (rc != SQLITE_DONE || sqlite3_prepare_v2(db,
                "SELECT high_water FROM sequences WHERE domain = 'asset'", -1, &floor, NULL) != SQLITE_OK ||
                step(floor) != SQLITE_ROW || sqlite3_column_bytes(floor, 0) != 8) _exit(93);
        id = sqlite3_column_blob(floor, 0);
        miss = NULL;
    } else return rc;
    FILE *out = fopen(getenv("NRC_LOOKUP_TRACE"), "a");
    if (!out || !id) _exit(94);
    unsigned long long value = 0;
    for (int i = 0; i < 8; i++) value = value * 256 + id[i];
    fprintf(out, "[%d,%llu]\n", floor == NULL, value);
    if (fclose(out)) _exit(95);
    sqlite3_finalize(floor);
    return rc;
}
