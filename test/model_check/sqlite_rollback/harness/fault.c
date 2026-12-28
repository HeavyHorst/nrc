// Linked only into the isolated executor test. Keep the native file layout:
// SQLite's unix VFS still owns locking, shared memory and file destruction.
#include <sqlite3.h>
#include <spawn.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
#include <errno.h>

static sqlite3_vfs wrapper, *native;
static _Thread_local int armed, hit, wrote;
typedef struct {
    sqlite3_io_methods methods;
    const sqlite3_io_methods *original;
} Wal;

static int write_wal(sqlite3_file *f, const void *p, int n, sqlite3_int64 offset) {
    Wal *wal = (Wal *)f->pMethods;
    if (armed == SQLITE_IOERR_WRITE && offset >= 32) {
        armed = 0;
        return hit = SQLITE_IOERR_WRITE;
    }
    int rc = wal->original->xWrite(f, p, n, offset);
#ifdef NRC_CRASH
    if (rc == SQLITE_OK) crash_write(f, p, n, offset);
#endif
    if (rc == SQLITE_OK && offset >= 32) wrote = 1;
    return rc;
}

static int sync_wal(sqlite3_file *f, int flags) {
    Wal *wal = (Wal *)f->pMethods;
    // Do not mistake a WAL header sync for the transaction sync.
    if (armed == SQLITE_IOERR_FSYNC && wrote) {
        armed = 0;
        return hit = SQLITE_IOERR_FSYNC;
    }
    int rc = wal->original->xSync(f, flags);
#ifdef NRC_CRASH
    if (rc == SQLITE_OK) crash_sync();
#endif
    return rc;
}

static int open_file(sqlite3_vfs *v, const char *path, sqlite3_file *f, int flags, int *out) {
    int rc = native->xOpen(native, path, f, flags, out);
    if (rc == SQLITE_OK && (flags & SQLITE_OPEN_WAL)) {
        Wal *wal = (Wal *)((char *)f + v->szOsFile - sizeof(Wal));
        wal->original = f->pMethods;
        wal->methods = *f->pMethods;
        wal->methods.xWrite = write_wal;
        wal->methods.xSync = sync_wal;
        f->pMethods = &wal->methods;
    }
    return rc;
}

int fault_install(void) {
    native = sqlite3_vfs_find(NULL);
    wrapper = *native;
    wrapper.zName = "nrc-test-wal";
    wrapper.szOsFile = (native->szOsFile + 7) / 8 * 8 + sizeof(Wal);
    wrapper.xOpen = open_file;
    return sqlite3_vfs_register(&wrapper, 1);
}

static int authorize(void *arg, int action, const char *op, const char *b, const char *c, const char *d) {
    if (action == SQLITE_TRANSACTION && !strcmp(op, "ROLLBACK") && armed == SQLITE_AUTH) {
        armed = 0;
        hit = SQLITE_AUTH;
        return SQLITE_DENY;
    }
    return SQLITE_OK;
}

int fault_arm(sqlite3 *db, int code) {
    hit = wrote = 0;
    armed = code;
    return code == SQLITE_AUTH ? sqlite3_set_authorizer(db, authorize, NULL) : SQLITE_OK;
}

int fault_take(void) {
    int code = hit;
    hit = armed = 0;
    return code;
}

extern char **environ;
int fault_restart(const char *path, unsigned char *sample) {
    int fd[2];
    if (pipe(fd)) return -1;
    char channel[32];
    snprintf(channel, sizeof channel, "%d", fd[1]);
    char *args[] = {"python3", "-I", "-c",
        "import os,pathlib,sqlite3,sys\n"
        "db=sqlite3.connect(pathlib.Path(sys.argv[1]).resolve().as_uri()+'?mode=ro',uri=True)\n"
        "rows=db.execute('SELECT hex(workspace),hex(id) FROM tasks').fetchall()\n"
        "mask=sum({('77','0000000000000001'):1,('77','0000000000000002'):2}.get(row,4) for row in rows)\n"
        "children=db.execute('SELECT count(*) FROM fault_child').fetchone()[0]\n"
        "os.write(int(sys.argv[2]),bytes([mask,children]))", (char *)path, channel, NULL};
    pid_t pid;
    int status;
    int rc = posix_spawnp(&pid, args[0], NULL, NULL, args, environ);
    close(fd[1]);
    if (rc) { close(fd[0]); return -1; }
    ssize_t n;
    do n = read(fd[0], sample, 2); while (n < 0 && errno == EINTR);
    close(fd[0]);
    while (waitpid(pid, &status, 0) < 0) if (errno != EINTR) return -1;
    return n == 2 && WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}
