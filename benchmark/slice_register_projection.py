"""Isolate the migration's SQL read/write costs on disposable slice fixtures."""

import re
import sqlite3
import statistics
import tempfile
import time
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
WORKSPACE = b"bench"
OVERFLOW = "max({p}.backlog,{p}.todo,{p}.in_progress,{p}.done,{p}.blocked,{p}.notes,{p}.files,{p}.tickets)>65535"
BASELINE = f"""SELECT coalesce(sum(?2 OR m.closed=0),0),
 coalesce(max({OVERFLOW.format(p='s')}),0),coalesce(max(s.slice_id IS NULL),0)
 FROM slice_metadata m LEFT JOIN slice_summaries s ON s.workspace=m.workspace AND s.slice_id=m.asset_id
 WHERE m.workspace=?1 AND (?3 OR m.closed=0)"""
PROJECTED = re.search(r"count_query = `(SELECT\s+coalesce\(\(SELECT sum\(total\).*?)`",
                      (ROOT / "sqlite_slices.odin").read_text(), re.S)[1]


def sql(source, pattern):
    return re.search(pattern, (ROOT / "workspace_db" / source).read_text(), re.S)[0]


SCHEMA = "\n".join((
    sql("schema.sql", r"CREATE TABLE slice_metadata .*?WITHOUT ROWID;"),
    sql("schema.sql", r"CREATE INDEX slice_owner .*?;"),
    sql("slice_incremental.sql", r"CREATE TABLE slice_summaries .*?WITHOUT ROWID;"),
    sql("slice_pagination.sql", r"ALTER TABLE slice_metadata ADD COLUMN sort_at.*?;"),
    sql("slice_pagination.sql", r"CREATE INDEX slice_page .*?;"),
    sql("slice_groups.sql", r"ALTER TABLE slice_metadata ADD COLUMN group_id.*?;"),
))


def install(db):
    migration = (ROOT / "workspace_db/slice_register_counts.sql").read_text()
    db.executescript("PRAGMA application_id=0x4e524351; PRAGMA user_version=23; BEGIN IMMEDIATE;\n" + migration + "COMMIT;")


def ident(i):
    return i.to_bytes(8, "big")


META = "INSERT INTO slice_metadata VALUES(?,?,x'53',x'',x'',?,0,x'',?,zeroblob(8))"
SUMMARY = "INSERT INTO slice_summaries(workspace,slice_id,todo) VALUES(?,?,?)"
SET_TODO = "UPDATE slice_summaries SET todo=?3 WHERE workspace=?1 AND slice_id=?2"
FLIP = "UPDATE slice_metadata SET closed=1-closed WHERE workspace=?1 AND asset_id=?2"


def check(db, expected, workspace=WORKSPACE):
    for scope, want in zip(((0, 1), (0, 0), (1, 1)), expected, strict=True):
        args = (workspace, *scope)
        assert db.execute(BASELINE, args).fetchone() == want
        assert db.execute(PROJECTED, (workspace, None, None, *scope)).fetchone() == want


def verify(db, n):
    healthy = [(n, 0, 0)] * 3
    check(db, healthy)
    db.execute("BEGIN")
    a, b, c = map(ident, (n + 1, n + 2, n + 3))
    db.execute(SUMMARY, (WORKSPACE, b, 65536))  # Orphan does not count.
    db.execute(SUMMARY, (WORKSPACE, c, 65536))
    db.execute(META, (WORKSPACE, a, 1, n + 1))  # Closed slice is missing its summary.
    db.execute(META, (WORKSPACE, b, 0, n + 2))
    check(db, [(n + 1, 1, 1), (n + 1, 1, 0), (n + 2, 1, 1)])
    check(db, [(0, 0, 0)] * 3, b"other")
    db.execute(SET_TODO, (WORKSPACE, b, 65535))
    db.execute(SUMMARY, (WORKSPACE, a, 0))
    db.execute(FLIP, (WORKSPACE, b))
    check(db, [(n, 0, 0), (n, 0, 0), (n + 2, 0, 0)])
    db.execute(SET_TODO, (WORKSPACE, b, 65536))
    db.execute("DELETE FROM slice_summaries WHERE workspace=? AND slice_id=?", (WORKSPACE, a))
    check(db, [(n, 1, 1), (n, 0, 0), (n + 2, 1, 1)])
    db.execute(FLIP, (WORKSPACE, b))
    db.execute("DELETE FROM slice_metadata WHERE workspace=? AND asset_id=?", (WORKSPACE, a))
    check(db, [(n + 1, 1, 0)] * 3)
    db.rollback()
    check(db, healthy)


def verify_backfill(db):
    db.execute(META, (WORKSPACE, ident(1), 1, 1))
    db.execute(META, (WORKSPACE, ident(2), 0, 2))
    db.execute(SUMMARY, (WORKSPACE, ident(2), 65536))
    install(db)
    check(db, [(1, 1, 1), (1, 1, 0), (2, 1, 1)])


def measure(run, rounds):
    samples = []
    for _ in range(11):
        start = time.perf_counter_ns()
        for _ in range(rounds):
            run()
        samples.append((time.perf_counter_ns() - start) / rounds / 1000)
    return round(statistics.median(samples), 2)


def sample(db, n, variant):
    for case, scope in (("first", (0, 1)), ("cursor", (0, 0))):
        stmt = BASELINE if variant == "baseline" else PROJECTED
        args = (WORKSPACE, *scope) if variant == "baseline" else (WORKSPACE, None, None, *scope)
        assert db.execute(stmt, args).fetchone() == (n, 0, 0)
        us = measure(lambda: db.execute(stmt, args).fetchone(), 1 if variant == "baseline" else 500)
        print(n, variant, case, us, sep=",")
    for case, stmt in (("summary_update", SET_TODO), ("close_reopen", FLIP)):
        args = (WORKSPACE, ident(n // 2), 2) if case == "summary_update" else (WORKSPACE, ident(n // 2))
        toggle = 0

        def write():
            nonlocal toggle
            toggle ^= 1
            db.execute(stmt, (*args[:2], 1 + toggle) if case == "summary_update" else args)

        db.execute("BEGIN")
        us = measure(write, 500)
        db.rollback()
        print(n, variant, case, us, sep=",")


def main():
    print(f"# SQLite {sqlite3.sqlite_version}; warm SQL; writes exclude commit")
    print("slices,variant,case,median_us")
    db = sqlite3.connect(":memory:", isolation_level=None)
    db.executescript(SCHEMA)
    verify_backfill(db)
    db.close()
    with tempfile.TemporaryDirectory(prefix="nrc-slice-register-") as tmp:
        for n in (1000, 10000, 100000):
            db = sqlite3.connect(Path(tmp) / f"{n}.sqlite3", isolation_level=None)
            db.executescript("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA cache_size=-4096;" + SCHEMA)
            db.execute("BEGIN")
            db.executemany(META, ((WORKSPACE, ident(i), 0, i) for i in range(1, n + 1)))
            db.executemany(SUMMARY, ((WORKSPACE, ident(i), 1) for i in range(1, n + 1)))
            db.commit()
            sample(db, n, "baseline")
            start = time.perf_counter_ns()
            install(db)
            print(n, "projected", "backfill", round((time.perf_counter_ns() - start) / 1000, 2), sep=",")
            sample(db, n, "projected")
            verify(db, n)
            db.close()


if __name__ == "__main__":
    main()
