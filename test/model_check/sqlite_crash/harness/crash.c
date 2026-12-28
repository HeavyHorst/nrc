#define _POSIX_C_SOURCE 200809L
#include <sqlite3.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

// Write each observation before killing the process. No atexit or SQLite close.
static int cut;
static _Thread_local int active, first, commit_frame;

static void crash_cut(int point) {
    if (point == cut) {
        kill(getpid(), SIGKILL);
        abort();
    }
}

void crash_receive(long long id, int empty) {
    if (dprintf(STDERR_FILENO, "NRC_CRASH 5 %lld %d\n", id, empty) < 0) abort();
    crash_cut(5);
}

void crash_event(int point, long long value) {
    if (dprintf(STDERR_FILENO, "NRC_CRASH %d %lld\n", point, value) < 0) abort();
    crash_cut(point);
    if (point == 0 || point == 7) active = 1;
    if (point == 3) active = 0;
}

static void crash_write(const unsigned char *p, int n, sqlite3_int64 offset) {
    if (!active || offset < 32 || n != 24) return;
    // WAL frame header bytes 4..7 contain the DB size only for a commit frame.
    if (p[4] || p[5] || p[6] || p[7]) commit_frame = 1;
    if (!first++) crash_event(1, n);
}

static void crash_sync(void) {
    if (active && commit_frame) {
        crash_event(2, commit_frame);
        commit_frame = 0;
    }
}

#define NRC_CRASH
#include "../../sqlite_rollback/harness/fault.c"

int crash_init(void) {
    cut = atoi(getenv("NRC_CRASH_CUT"));
    return fault_install();
}
