"""Compare the pre-split Chronicle status SQL with today's queries on the current schema."""

import re
import sqlite3
import statistics
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WS = b"service"
NOW = 1_000_000
NO_NOTE = bytes(8)
SOURCE = (ROOT / "sqlite_chronicle_service.odin").read_text()
QUERIES = dict(re.findall(r"(\w+)_query\s*::\s*`([^`]+)`",
                          SOURCE.split("sqlite_chronicle_status ::", 1)[1].split("sqlite_chronicle_note ::", 1)[0]))

# Status SQL immediately before a8955a1 (split counters). Both variants use
# today's schema; this compares read queries, not historical migration costs.
BASE = """WITH classified AS (
 SELECT i.state,
 (i.expires_at<=?2 OR i.epoch<=?3) AS expired,
 CASE WHEN i.state=0 AND i.expires_at>?2 AND i.epoch>?3 THEN EXISTS(
 SELECT 1 FROM chronicle_jobs j INDEXED BY chronicle_active_job JOIN chronicle_job_inputs ji USING(workspace,generation)
 WHERE j.workspace=i.workspace AND ji.source_id=i.source_id AND j.state=0 AND j.epoch=?4 AND j.lease_until>?2
 ) ELSE 0 END AS active,
 (i.attempts>=5 OR i.retry_at=i.expires_at) AS failed
 FROM chronicle_inputs i WHERE i.workspace=?1 AND (?5=zeroblob(8) OR i.note_id=?5)
 ) SELECT coalesce(sum(state=0 AND NOT expired),0),
 coalesce(sum(state=0 AND NOT expired AND active),0),
 coalesce(sum(state=0 AND NOT expired AND NOT active AND failed),0),
 coalesce(sum(state=2),0),coalesce(sum(state=0 AND expired),0)
 FROM classified"""
BASE_GAPS = """SELECT coalesce(sum(input_count),0) FROM chronicle_gaps
 WHERE workspace=?1 AND (?2=zeroblob(8) OR note_id=?2)"""
INSERT_INPUT = """INSERT INTO chronicle_inputs(workspace,source_id,note_id,epoch,captured_at,expires_at,
 actor_id,actor_name,operation,before_present,after_present,before_version,after_version,
 before_bytes,after_bytes,before_hash,after_hash,state,reason,attempts,retry_at)
 VALUES(?,?,?,?,0,?,x'',x'',1,0,1,0,1,0,0,x'',x'',?,x'',?,?)"""


def key(i):
    return i.to_bytes(8, "big")


def schema(db):
    db.create_function("nrc_lower", 1, lambda value: value.lower(), deterministic=True)
    store = (ROOT / "workspace_db/store.odin").read_text().split("SCHEMA ::", 1)[1].split("// create permits", 1)[0]
    db.execute("PRAGMA foreign_keys=OFF")  # The 6→7 migration rebuilds a parent table.
    db.executescript("".join((ROOT / "workspace_db" / name).read_text() for name in re.findall(r'#load\("([^"]+)"', store)))
    db.executescript("PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON; PRAGMA synchronous=FULL;")


def input_row(i, note, *, workspace=WS, epoch=3, expires=NOW + 1, state=0, attempts=0, retry=0):
    return workspace, key(i), key(note), epoch, expires, state, attempts, retry


def job(db, generation, sources, *, workspace=WS, epoch=3, lease=NOW + 1, state=0):
    db.execute("""INSERT INTO chronicle_jobs(workspace,generation,note_id,epoch,owner,consumer,
                  lease_until,state,source_key,created_at,first_at,last_at)
                  VALUES(?,?,?, ?,x'61',x'62',?,?,?,1,1,1)""",
               (workspace, key(generation), key(1), epoch, lease, state, generation.to_bytes(32, "big")))
    db.executemany("INSERT INTO chronicle_job_inputs VALUES(?,?,?,?,x'',x'')",
                   ((workspace, key(generation), ordinal, key(source)) for ordinal, source in enumerate(sources)))


def split_queries(note, now=NOW, disabled=1, epoch=3, workspace=WS):
    extra = " AND note_id=?4" if note != NO_NOTE else ""
    active_extra = " AND i.note_id=?5" if note != NO_NOTE else ""
    note_arg = (note,) if note != NO_NOTE else ()
    return ((QUERIES['pending'] + extra, (workspace, now, disabled, *note_arg)),
            (QUERIES['active'] + active_extra, (workspace, now, disabled, epoch, *note_arg)),
            (QUERIES['ack'] + (" AND note_id=?2" if note_arg else ""), (workspace, *note_arg)))


def split(db, note, now=NOW, disabled=1, epoch=3, workspace=WS):
    pending, active, ack = split_queries(note, now, disabled, epoch, workspace)
    live, parked, expired = db.execute(*pending).fetchone()
    processing, active_parked = db.execute(*active).fetchone()
    acknowledged, = db.execute(*ack).fetchone()
    return live, processing, parked - active_parked, acknowledged, expired


def verify_edges(db):
    foreign = b"foreign"
    for workspace in (WS, foreign):
        db.execute("INSERT INTO chronicle_workspaces(workspace,enabled,epoch) VALUES(?,1,3)", (workspace,))
    db.executemany(INSERT_INPUT, [input_row(1, 1, attempts=5), input_row(2, 1, retry=NOW+1),
        input_row(3, 1, expires=NOW), input_row(4, 2, epoch=1), input_row(5, 2, attempts=5),
        input_row(6, 2, state=2), input_row(7, 1, state=2, expires=NOW), input_row(8, 1),
        input_row(9, 1, attempts=5), input_row(9, 1, workspace=foreign)])
    job(db, 10, [1, 3, 4, 6, 99])  # Excludes expired, disabled, terminal and missing sources.
    job(db, 11, [1, 8])             # Same active source must not count twice.
    job(db, 12, [2], lease=NOW)     # Lease expires at the exact boundary.
    job(db, 13, [5], epoch=2)
    job(db, 14, [9], state=1)
    job(db, 10, [9], workspace=foreign)
    assert split(db, NO_NOTE) == (5, 2, 3, 2, 2)
    for now in (NOW-1, NOW, NOW+1):
        for note in (NO_NOTE, key(1), key(2), key(3)):
            args = (WS, now, 1, 3, note)
            assert split(db, note, now) == db.execute(BASE, args).fetchone()
    db.rollback()


def seed(db, n, pending):
    with db:
        db.execute("INSERT INTO chronicle_workspaces(workspace,enabled,epoch) VALUES(?,1,3)", (WS,))
        db.executemany(INSERT_INPUT, (input_row(i, 1 if i % 2 else 2, state=2 if i % 256 == 0 else 1)
                                     for i in range(1, n+1)))
        db.executemany(INSERT_INPUT, (input_row(n+i, 1) for i in range(1, pending+1)))
        if pending:
            job(db, n+1, [n+1])
        db.executemany("INSERT INTO chronicle_gaps VALUES(?,?,?,?,x'74746c',1,1,1)",
                      ((WS, key(i), key(i), key(1 if i % 2 else 2)) for i in range(n+pending+1, n+pending+n//10+1)))


def measure(fn, expected):
    assert fn() == expected
    start = time.perf_counter_ns()
    rounds = 0
    while True:
        fn()
        rounds += 1
        elapsed = time.perf_counter_ns() - start
        if elapsed >= 80_000_000:
            return elapsed / rounds / 1e6


def run(path, n, pending):
    db = sqlite3.connect(path)
    schema(db)
    verify_edges(db)
    seed(db, n, pending)
    db.close()
    for note in (NO_NOTE, key(1)):
        counts = (pending, int(pending > 0), 0, n // 256 if note == NO_NOTE else 0, 0)
        gaps = n // (10 if note == NO_NOTE else 20)
        measurements = {label: [] for label in ('pre_split', 'current', 'pending', 'active', 'ack', 'gaps')}
        for sample in range(10):
            db = sqlite3.connect(path, cached_statements=0)
            db.executescript("PRAGMA cache_size=-4096; PRAGMA mmap_size=0; BEGIN;")
            old = lambda: db.execute(BASE, (WS, NOW, 1, 3, note)).fetchone()
            gap_query = QUERIES['gap'] + (" AND (?2=zeroblob(8) OR note_id=?2)" if note != NO_NOTE else "")
            gap_args = (WS, note) if note != NO_NOTE else (WS,)
            gap = lambda: db.execute(gap_query, gap_args).fetchone()
            cases = {
                'pre_split': (lambda: old() + db.execute(BASE_GAPS, (WS, note)).fetchone(), counts + (gaps,)),
                'current': (lambda: split(db, note) + gap(), counts + (gaps,)),
                'gaps': (gap, (gaps,)),
            }
            for name, query, expected in zip(('pending', 'active', 'ack'), split_queries(note),
                                            ((pending, 0, 0), (int(pending > 0), 0), (counts[3],)), strict=True):
                cases[name] = (lambda query=query: db.execute(*query).fetchone(), expected)
                if n == 100000 and pending and sample == 0:
                    print('plan', int.from_bytes(note), name,
                          [row[3] for row in db.execute('EXPLAIN QUERY PLAN '+query[0], query[1])], flush=True)
            for name, (fn, expected) in (cases.items() if sample % 2 == 0 else reversed(cases.items())):
                measurements[name].append(measure(fn, expected))
            db.close()
        for name, times in measurements.items():
            print(n, pending, int.from_bytes(note), name, *(f'{f(times):.5f}' for f in (statistics.median, min, max)), flush=True)


if __name__ == '__main__':
    print('SQLite', sqlite3.sqlite_version, flush=True)
    with tempfile.TemporaryDirectory(prefix='nrc-chronicle-status-') as temp:
        for n in (1000, 10000, 100000):
            for pending in (0, min(n//10, 4096)):
                run(Path(temp) / f'{n}-{pending}.db', n, pending)
