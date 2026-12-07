"""Compare the overview SQL scan with a prototype projection, not the shipped handler."""

import os
import shutil
import sqlite3
import statistics
import subprocess
import sys
import tempfile
import time
from contextlib import closing
from pathlib import Path

from slice_register_projection import META, SCHEMA, ident, install


WS = b"overview"
HOUR = 3_600_000_000_000
DAY = 24 * HOUR
NOW = 20_000 * DAY + HOUR // 2
CUTS = tuple(NOW - days * DAY for days in (8, 31, 91))
JOIN = """FROM slice_metadata m CROSS JOIN slice_summaries s
 ON s.workspace=m.workspace AND s.slice_id=m.asset_id WHERE m.workspace=? AND m.closed=0"""
SOURCE = f"SELECT s.work,s.blocked,s.oldest {JOIN}"
SUMMARY = "INSERT INTO slice_summaries(workspace,slice_id,work,blocked,oldest) VALUES(?,?,?,?,?)"
CHANGE = "UPDATE slice_summaries SET work=?,blocked=?,oldest=? WHERE workspace=? AND slice_id=?"
FLIP = "UPDATE slice_metadata SET closed=1-closed WHERE workspace=? AND asset_id=?"
TABLES = """
CREATE TABLE overview_fixed(workspace BLOB, bucket INTEGER, n INTEGER NOT NULL CHECK(n>=0),
 PRIMARY KEY(workspace,bucket)) STRICT, WITHOUT ROWID;
CREATE TABLE overview_hours(workspace BLOB, hour INTEGER, n INTEGER NOT NULL CHECK(n>=0),
 PRIMARY KEY(workspace,hour)) STRICT, WITHOUT ROWID;
CREATE INDEX overview_oldest ON slice_summaries(workspace,oldest) WHERE oldest>0;
"""


def size(x):
    return f"CASE WHEN {x}=0 THEN 0 WHEN {x}<=5 THEN 1 WHEN {x}<=15 THEN 2 WHEN {x}<=30 THEN 3 ELSE 4 END"


def blocked(x):
    return f"CASE WHEN {x}=0 THEN 5 WHEN {x}<=2 THEN 6 ELSE 7 END"


def hour(x):
    return f"CASE WHEN {x}>0 THEN {x}/{HOUR} ELSE -1 END"


def projection(db):
    db.executescript(TABLES)
    source = JOIN.replace("m.workspace=? AND ", "")
    for fn, col, table, key in [(size, "work", "overview_fixed", "bucket"),
                                 (blocked, "blocked", "overview_fixed", "bucket"),
                                 (hour, "oldest", "overview_hours", "hour")]:
        db.execute(f"INSERT INTO {table} SELECT m.workspace,{fn('s.' + col)},count(*) {source} GROUP BY 1,2")
        for side, sign in [("OLD", -1), ("NEW", 1)]:
            summary_open = f"EXISTS(SELECT 1 FROM slice_metadata WHERE workspace={side}.workspace AND asset_id={side}.slice_id AND closed=0)"
            same = f"{fn('OLD.' + col)}={fn('NEW.' + col)}"
            summary = f"SELECT {side}.workspace,{fn(side + '.' + col)},{sign} WHERE {summary_open}"
            meta = f"SELECT workspace,{fn(col)},{sign} FROM slice_summaries WHERE workspace={side}.workspace AND slice_id={side}.asset_id AND {side}.closed=0"
            for kind, owner, event, select, guard in [
                ("s_life", "slice_summaries", "DELETE" if sign < 0 else "INSERT", summary, ""),
                ("s_change", "slice_summaries", f"UPDATE OF {col}", summary, f"WHEN NOT ({same})"),
                ("m_life", "slice_metadata", "DELETE" if sign < 0 else "INSERT", meta, ""),
                ("m_close", "slice_metadata", "UPDATE OF closed", meta, "WHEN OLD.closed!=NEW.closed"),
            ]:
                # Separate +/- statements keep CHECK(n>=0) meaningful during updates.
                if sign > 0:
                    change = f"INSERT INTO {table} {select} ON CONFLICT(workspace,{key}) DO UPDATE SET n=n+1;"
                else:
                    # A row-value comparison needs only the same workspace and key as INSERT.
                    keys = select.replace(f",{sign} ", " ", 1)
                    change = f"UPDATE {table} SET n=n-1 WHERE (workspace,{key})=({keys});"
                    if key == "hour":
                        change += f" DELETE FROM {table} WHERE (workspace,{key})=({keys}) AND n=0;"
                db.execute(f"CREATE TRIGGER overview_{col}_{kind}_{side} AFTER {event} ON {owner} {guard} BEGIN {change} END")


def reference(db, now, ws=WS):
    fixed, age = [0] * 8, [0] * 5
    for work, waiting, oldest in db.execute(SOURCE, (ws,)):
        fixed[sum(work > x for x in (0, 5, 15, 30))] += 1
        fixed[5 + (waiting > 0) + (waiting > 2)] += 1
        days = (max(now, oldest) - oldest) // DAY
        age[4 if oldest <= 0 else sum(days > x for x in (7, 30, 90))] += 1
    return fixed, age


def projected(db, now, ws=WS):
    fixed = [0] * 8
    for key, n in db.execute("SELECT bucket,n FROM overview_fixed WHERE workspace=?", (ws,)):
        fixed[key] = n
    cutoffs = tuple(max(0, now - d * DAY) for d in (8, 31, 91))
    full = db.execute("""SELECT
      coalesce(sum(n) FILTER (WHERE hour>?2),0),
      coalesce(sum(n) FILTER (WHERE hour>?3),0),
      coalesce(sum(n),0) FROM overview_hours WHERE workspace=?1 AND hour>?4""",
      (ws, *(c // HOUR for c in cutoffs))).fetchone()
    absent, = db.execute("SELECT coalesce((SELECT n FROM overview_hours WHERE workspace=? AND hour=-1),0)", (ws,)).fetchone()
    counts = []
    for cutoff, total in zip(cutoffs, full, strict=True):
        end = (cutoff // HOUR + 1) * HOUR
        # Put the bound first: SQLite 3.54 otherwise seeks from the partial-index
        # predicate (oldest>0) and walks past all preceding hours.
        edge, = db.execute("""SELECT count(*) FROM slice_summaries s INDEXED BY overview_oldest
         CROSS JOIN slice_metadata m ON m.workspace=s.workspace AND m.asset_id=s.slice_id
         WHERE s.workspace=? AND s.oldest>? AND s.oldest>0 AND s.oldest<? AND m.closed=0""", (ws, cutoff, end)).fetchone()
        counts.append(total + edge)
    a, b, c = counts
    return fixed, [a, b-a, c-b, sum(fixed[:5])-absent-c, absent]


def sql_scan(db, now):
    cutoff = tuple(now - d * DAY for d in (8, 31, 91))
    columns = [f"count(*) FILTER (WHERE {size('s.work')}={i})" for i in range(5)]
    columns += [f"count(*) FILTER (WHERE {blocked('s.blocked')}={i})" for i in range(5, 8)]
    columns += ["count(*) FILTER (WHERE s.oldest>0 AND s.oldest>?)"] * 3
    columns += ["count(*) FILTER (WHERE s.oldest<=0)"]
    *fixed, a, b, c, absent = db.execute(f"SELECT {','.join(columns)} {JOIN}", (*cutoff, WS)).fetchone()
    return fixed, [a, b-a, c-b, sum(fixed[:5])-absent-c, absent]


def bench(fn, seconds=0.5):
    fn()
    sample = time.perf_counter_ns()
    rounds, total = 0, 0
    while total < seconds * 1e9:
        fn()
        rounds += 1
        total = time.perf_counter_ns() - sample
    return total / rounds / 1e6


def seed(path, n, dense):
    with closing(sqlite3.connect(path)) as db, db:
        db.executescript("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;" + SCHEMA)
        install(db)
        for i in range(1, n + 1):
            closed = i % 11 == 0
            oldest = 0 if i % 19 == 0 else (CUTS[0] + 2*i - n - 1 if dense else NOW - i * (730 * DAY // n) + 17)
            db.execute(META, (WS, ident(i), closed, i))
            db.execute(SUMMARY, (WS, ident(i), i % 39, i % 6, oldest))


def check(db, n):
    keys = (ident(n + 1), ident(n + 2))
    expected = reference(db, NOW)
    assert projected(db, NOW) == sql_scan(db, NOW) == expected
    assert projected(db, NOW, b"empty") == ([0]*8, [0]*5)
    db.execute("BEGIN")
    # Include an empty workspace, future, no age, exact cutoffs and adjacent ns.
    for i, oldest in enumerate([0, -1, NOW+1, *(c+j for c in CUTS for j in (-1, 0, 1))]):
        key = ident(n + 20 + i)
        db.execute(META, (b"test", key, 0, i))
        db.execute(SUMMARY, (b"test", key, i, i % 4, oldest))
    for now in (NOW, NOW+1, NOW+HOUR, DAY, NOW+730*DAY):
        assert projected(db, now, b"test") == reference(db, now, b"test")
    db.execute(SUMMARY, (WS, keys[0], 3, 1, NOW))  # Orphan: does not count.
    db.execute(META, (WS, keys[0], 0, n+1))
    db.execute(META, (WS, keys[1], 0, n+2))  # Missing summary: does not count.
    db.execute(FLIP, (WS, ident(1)))
    db.execute(CHANGE, (31, 2, NOW+17, WS, ident(2)))
    assert projected(db, NOW) == reference(db, NOW)
    db.execute("DELETE FROM slice_metadata WHERE workspace=? AND asset_id=?", (WS, keys[0]))
    db.execute("DELETE FROM slice_summaries WHERE workspace=? AND slice_id=?", (WS, ident(2)))
    assert projected(db, NOW) == reference(db, NOW)
    db.rollback()
    assert projected(db, NOW) == expected


def worker(root, run):
    for case, n in [("wide", 1000), ("wide", 10000), ("wide", 100000), ("dense", 100000)]:
        for variant in (["base", "projection"] if run % 2 else ["projection", "base"]):
            dbpath = root / f"{case}-{n}-{variant}.db"
            with closing(sqlite3.connect(dbpath)) as db, db:
                query = sql_scan if variant == "base" else projected

                def read():
                    db.execute("BEGIN")
                    result = query(db, NOW)
                    db.commit()
                    return result

                assert read() == reference(db, NOW)
                print(case, n, variant, "read", 1, bench(read), flush=True)
            if case == "dense" or os.environ.get("OVERVIEW_READS_ONLY") == "1":
                continue
            for count in (1, 64):
                for op in ("changed", "unchanged", "close"):
                    # Copy the closed seed before timing; no prior writes or WAL
                    # frames carry over from another case or sample.
                    with tempfile.TemporaryDirectory(dir=root) as directory, closing(
                        sqlite3.connect(shutil.copyfile(dbpath, Path(directory) / "write.db"))
                    ) as db, db:
                        db.executescript("PRAGMA synchronous=FULL; PRAGMA wal_autocheckpoint=1000;")
                        tick = 0
                        keys = [ident(1 + i * 13) for i in range(count)]

                        def write():
                            nonlocal tick
                            tick ^= 1
                            db.execute("BEGIN IMMEDIATE")
                            if op == "close":
                                db.executemany(FLIP, ((WS, k) for k in keys))
                            elif op == "unchanged":
                                db.executemany("UPDATE slice_summaries SET oldest=oldest,last_moved=? WHERE workspace=? AND slice_id=?", ((tick, WS, k) for k in keys))
                            else:
                                db.executemany(CHANGE, ((2+30*tick, 1+2*tick, NOW+2*HOUR*tick, WS, k) for k in keys))
                            db.commit()

                        value = bench(write)
                        if variant == "projection":
                            assert projected(db, NOW) == reference(db, NOW)
                        print(case, n, variant, op, count, value, flush=True)


def main(root):
    print(sqlite3.sqlite_version, flush=True)
    for case, n in [("wide", 1000), ("wide", 10000), ("wide", 100000), ("dense", 100000)]:
        base = root / f"{case}-{n}-base.db"
        trial = root / f"{case}-{n}-projection.db"
        seed(base, n, case == "dense")
        with closing(sqlite3.connect(base)) as db, closing(sqlite3.connect(trial)) as copy:
            db.backup(copy)
            copy.execute("PRAGMA journal_mode=WAL")
            start = time.perf_counter_ns()
            projection(copy)
            copy.commit()
            print("backfill", case, n, (time.perf_counter_ns()-start)/1e6, flush=True)
            check(copy, n)
    data = {}
    for run in range(int(os.environ.get("OVERVIEW_RUNS", "10"))):
        result = subprocess.run([sys.executable, __file__, str(root), str(run)], capture_output=True, text=True)
        if result.returncode:
            sys.stderr.write(result.stderr)
            raise SystemExit(result.returncode)
        for row in result.stdout.splitlines():
            *key, ms = row.split()
            data.setdefault(tuple(key), []).append(float(ms))
        print("finished sample", run+1, flush=True)
    for key, values in sorted(data.items()):
        print(*key, *(f"{f(values):.6f}" for f in (statistics.median, min, max)), flush=True)


if __name__ == "__main__":
    if len(sys.argv) > 1:
        worker(Path(sys.argv[1]), int(sys.argv[2]))
    else:
        with tempfile.TemporaryDirectory(prefix="nrc-overview-") as directory:
            main(Path(directory))
