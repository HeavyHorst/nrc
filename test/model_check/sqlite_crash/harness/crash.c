#define _POSIX_C_SOURCE 200809L
#include <sqlite3.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <spawn.h>
#include <sys/wait.h>
#include <errno.h>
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
}

void crash_commit(int status, long long id, int autocommit) {
    if (dprintf(STDERR_FILENO, "NRC_CRASH 3 %d %lld %d\n", status, id, autocommit) < 0) abort();
    crash_cut(3);
    active = 0;
}

void crash_reopen(long long rows, long long history, long long receipts, int retry) {
    if (dprintf(STDERR_FILENO, "NRC_CRASH 6 %lld %lld %lld %d\n", rows, history, receipts, retry) < 0) abort();
}

static void crash_write(sqlite3_file *f, const unsigned char *p, int n, sqlite3_int64 offset) {
    if (!active || offset < 32 || n != 24) return;
    // WAL frame header bytes 4..7 contain the DB size only for a commit frame.
    if (p[4] || p[5] || p[6] || p[7]) commit_frame = 1;
    if (!first++) {
        sqlite3_int64 bytes;
        if (f->pMethods->xFileSize(f, &bytes) != SQLITE_OK) abort();
        crash_event(1, bytes);
    }
}

extern char **environ;
static void crash_sync(void) {
    if (active && commit_frame) {
        // Freeze the exact post-xSync bytes before returning to SQLite. A separate
        // process avoids releasing the writer's POSIX locks on close. No SQLite
        // call or checkpoint on the live files, and no shared-memory copy.
        char *args[] = {"python3", "-I", "-c",
            "import shutil\n"
            "for suffix in ('','-wal'): shutil.copyfile('workspace.db'+suffix,'sync.db'+suffix)", NULL};
        pid_t pid;
        int status;
        if (posix_spawnp(&pid, args[0], NULL, NULL, args, environ)) abort();
        while (waitpid(pid, &status, 0) < 0) if (errno != EINTR) abort();
        if (!WIFEXITED(status) || WEXITSTATUS(status)) abort();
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
