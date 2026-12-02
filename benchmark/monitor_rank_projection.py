"""Local SQLite prototype; creates only disposable fixtures, not an NRC migration.

Run from anywhere: python3 benchmark/monitor_rank_projection.py
Requires Python with SQLite 3.37+ and JSON support.
"""

import json
import random
import re
import sqlite3
import statistics
import tempfile
import time
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / 'sqlite_monitoring_reads.odin').read_text()


def sql_constant(name):
    return re.search(r'\b' + name + r' :: `(.*?)`', SOURCE, re.S)[1]


CFG, INSTANCE_RANK, SUMMARY = map(sql_constant, (
    'MONITOR_STATUS_CFG', 'MONITOR_INSTANCE_RANK', 'MONITOR_STATUS_SUMMARY',
))
instance_parts = re.search(r'MONITOR_STATUS_INSTANCES :: `(.*?)` \+ MONITOR_INSTANCE_RANK \+ `(.*?)`', SOURCE, re.S)
INSTANCES = instance_parts[1] + INSTANCE_RANK + instance_parts[2]
PAGE = re.search(r'`(SELECT id,rank,name,revision,run_sequence,run_at,n0.*?LIMIT \?6)`', SOURCE, re.S)[1]
REFERENCE = CFG + INSTANCES + SUMMARY + PAGE
COUNTS = CFG + ''' AND a.id IN (%s)), ranked AS MATERIALIZED (
 SELECT c.id, CASE WHEN i.id IS NOT NULL THEN ''' + INSTANCE_RANK + ''' END rank
 FROM cfg c LEFT JOIN monitor_instances i ON i.workspace=?1 AND unlikely(i.monitor_id=c.id)
) SELECT id,''' + ','.join(f'count(CASE WHEN rank={i} THEN 1 END)' for i in range(9)) + ' FROM ranked GROUP BY id'
SCHEMA = (ROOT / 'workspace_db/schema.sql').read_text()
MONITORING = (ROOT / 'workspace_db/monitoring.sql').read_text()
FIXTURE_SCHEMA = (
    SCHEMA[SCHEMA.index('CREATE TABLE assets ('):SCHEMA.index('CREATE TABLE asset_attachments')]
    + MONITORING[MONITORING.index('CREATE TABLE monitor_instances'):MONITORING.index('-- Lifecycle records')]
    + MONITORING[MONITORING.index('CREATE TABLE monitor_runs'):MONITORING.index('-- One latest')]
)

# At most three boundaries: the last live failing instance, the first
# time-dependent no_data instance, and the run's own expiration. Store rank
# intervals, not a current rank that would require a scheduler to stay correct.
PROJECT_SCHEMA = '''
CREATE TABLE ranks(workspace BLOB NOT NULL, rank INTEGER NOT NULL, id BLOB NOT NULL,
 since INTEGER NOT NULL, until INTEGER, PRIMARY KEY(workspace,rank,id,since)) WITHOUT ROWID;
CREATE INDEX ranks_monitor ON ranks(workspace,id);
CREATE INDEX ranks_start ON ranks(workspace,rank,since);
'''
FACTS = CFG + ''' AND a.id=?2)
SELECT c.enabled,c.revision,c.run_revision,c.run_failed,c.run_at,c.stale,
 min(CASE WHEN i.id IS NOT NULL THEN NULLIF(''' + INSTANCE_RANK + ''',1) END),
 min(CASE WHEN i.paused=0 AND i.retired=0 AND i.incident_open=0 AND i.freshness!=0
          AND i.observation NOT IN (3,4) AND i.has_value=1 THEN i.seen_at END),
 max(CASE WHEN i.paused=0 AND i.retired=0 AND i.incident_open=0 AND i.freshness!=0
          AND i.observation=1 AND i.has_value=1 THEN i.seen_at END)
FROM cfg c LEFT JOIN monitor_instances i ON i.workspace=?1 AND unlikely(i.monitor_id=c.id)
GROUP BY c.id'''
WORKSPACE = b'w'
MONITOR = 15
I64_MAX = (1 << 63) - 1


def key(n):
    return n.to_bytes(8, 'big')


def timetable(enabled, revision, run_revision, error, run_at, stale, base, oldest, last_failure):
    if not enabled:
        return [(7, 0, None)]
    if base == 0:
        return [(0, 0, None)]
    if revision != run_revision:
        return [(4, 0, None)]
    if error:
        return [(2, 0, None)]
    first_stale = oldest + stale if oldest is not None else I64_MAX + 1
    end_failure = last_failure + stale if last_failure is not None else 0
    run_end = run_at + stale if run_at else I64_MAX + 1
    base = 4 if base in (None, 8) else base
    intervals = []
    for at in sorted({0, first_stale, end_failure, run_end}):
        if at > I64_MAX:
            break
        rank = (3 if at >= run_end else 1 if at < end_failure else 2 if base == 2 else
                3 if at >= first_stale else base)
        # A fresh failing instance can mask a simultaneous evaluation error.
        # FACTS also collects that underlying error below when rank 1 wins.
        if intervals and intervals[-1][0] == rank:
            continue
        if intervals:
            old, start, _ = intervals[-1]
            intervals[-1] = (old, start, at)
        intervals.append((rank, at, None))
    return intervals


def refresh(db, mid):
    # Rank 1 expires; retain the best remaining rank separately.
    values = db.execute(FACTS, (WORKSPACE, mid, 0, 0, 0, 0, 0, MONITOR)).fetchone()
    db.execute('DELETE FROM ranks WHERE workspace=? AND id=?', (WORKSPACE, mid))
    if values is not None:
        for rank, start, end in timetable(*values):
            db.execute('INSERT INTO ranks VALUES(?,?,?,?,?)', (WORKSPACE, rank, mid, start, end))


def reference(db, at, cursor=(0, 0), state=0):
    rank, mid = cursor
    return db.execute(REFERENCE, (WORKSPACE, 0, at, key(mid), rank, 17, 0, MONITOR, state, b'', key(0))).fetchall()


def page(db, at, cursor=(0, 0), state=0):
    start_rank, after = cursor
    allowed = (range(8), range(6), (6,), (7,))[state]
    picked = []
    for rank in allowed:
        if rank < start_rank:
            continue
        if not db.execute('SELECT 1 FROM ranks INDEXED BY ranks_start WHERE workspace=? AND rank=? AND since<=? LIMIT 1',
                          (WORKSPACE, rank, at)).fetchone():
            continue
        picked.extend((mid, rank) for mid, in db.execute('''SELECT id FROM ranks
            WHERE workspace=? AND rank=? AND id>? AND since<=? AND (until IS NULL OR until>?) ORDER BY id LIMIT ?''',
            (WORKSPACE, rank, key(after if rank == start_rank else 0), at, at, 17 - len(picked))))
        if len(picked) == 17:
            break
    if not picked:
        return []
    marks = ','.join(f'?{i+9}' for i in range(len(picked)))
    params = (WORKSPACE, 0, at, 0, 0, 0, 0, MONITOR, *(mid for mid, _ in picked))
    counts = {row[0]: row[1:] for row in db.execute(COUNTS % marks, params)}
    headers = {r[0]: r[1:] for r in db.execute(CFG + ' AND a.id IN (' + marks + ')) SELECT id,name,revision,run_sequence,run_at FROM cfg', params)}
    return [(mid, rank, *headers[mid], *counts[mid]) for mid, rank in picked]


def seed(path, n):
    db = sqlite3.connect(path, cached_statements=0)
    db.execute('PRAGMA journal_mode=WAL')
    db.execute('PRAGMA synchronous=FULL')
    db.executescript(FIXTURE_SCHEMA)
    for g in range(n // 40 + 1):
        mid = key(g * 41 + 1)
        preview = json.dumps(dict(name=f'Monitor {g}', enabled=True, interval_ns=100, timeout_ns=10)).encode()
        db.execute('INSERT INTO assets VALUES(?,?,?,?,?,?,?,?,?,?,?,?)', (WORKSPACE, mid, MONITOR, 0, key(0), b'', 100, 100, 0, 0, preview, b''))
        if g == n // 40:
            break
        db.execute('INSERT INTO monitor_runs VALUES(?,?,?,?,?,?)', (WORKSPACE, mid, key(1), 100, 1000, bytes(27)))
        db.executemany('INSERT INTO monitor_instances VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)', (
            (WORKSPACE, key(40*g+j+1), mid, f'host-{j}'.encode(), key(1), 1000, 1000, key(42), 1, 0, 1, 0, 0, 0, 0, 0, key(1), 0, bytes(45), 0)
            for j in range(40)))
    db.commit()
    return db


def measure(fn, expected=None):
    fn()
    start = time.perf_counter_ns()
    elapsed = rounds = 0
    while elapsed < 500_000_000:
        actual = fn()
        rounds += 1
        elapsed = time.perf_counter_ns() - start
    assert actual == expected
    return elapsed / rounds / 1e6


def apply(db, g, stamp, projected):
    mid = key(g * 41 + 1)
    with db:
        db.execute('UPDATE monitor_instances SET sequence=?,evaluated_at=?,seen_at=? WHERE workspace=? AND unlikely(monitor_id=?)',
                   (key(stamp), stamp, stamp, WORKSPACE, mid))
        db.execute('UPDATE monitor_runs SET sequence=?,evaluated_at=? WHERE workspace=? AND monitor_id=?', (key(stamp), stamp, WORKSPACE, mid))
        if projected:
            refresh(db, mid)


def run(n, directory):
    baseline = seed(directory / f'{n}-base.db', n)
    path = directory / f'{n}-projection.db'
    projected = sqlite3.connect(path, cached_statements=0)
    baseline.backup(projected)
    projected.execute('PRAGMA journal_mode=WAL')
    projected.execute('PRAGMA synchronous=FULL')
    projected.executescript(PROJECT_SCHEMA)
    with projected:
        for g in range(n // 40 + 1):
            refresh(projected, key(g * 41 + 1))

    for at in (1309, 1310):
        expected = reference(projected, at)
        assert page(projected, at) == expected
        last, rank, *_ = expected[15]
        cursor = (rank, int.from_bytes(last, 'big'))
        for state in range(4):
            assert page(projected, at, cursor, state) == reference(projected, at, cursor, state)
        samples = [measure(lambda: page(projected, at), expected) for _ in range(10)]
        before = measure(lambda: reference(projected, at), expected)
        print(n, 'fresh' if at == 1309 else 'expired', 'original/projection ms',
              round(before, 3), tuple(round(x, 3) for x in (statistics.median(samples), min(samples), max(samples))), flush=True)

    durations = {False: [], True: []}
    rng = random.Random(n)
    for j in range(200):
        g = j % (n // 40)
        for use_projection in rng.sample([False, True], 2):
            db = projected if use_projection else baseline
            start = time.perf_counter_ns()
            apply(db, g, 2000+j, use_projection)
            durations[use_projection].append((time.perf_counter_ns()-start)/1e3)
    for at in (2000, 2320, 3000):
        assert page(projected, at) == reference(baseline, at)
    print(n, '40-instance SQL update + FULL commit, µs before/after',
          *(round(statistics.median(durations[k]), 1) for k in (False, True)), flush=True)
    baseline.close()
    projected.close()


def verify(directory):
    db = seed(directory / 'parity.db', 1000)
    db.executescript(PROJECT_SCHEMA)
    with db:
        # A failing instance expires before its run, revealing a separate
        # evaluation error; at run expiry no_data takes precedence.
        db.execute('UPDATE monitor_instances SET seen_at=900,observation=1 WHERE id=?', (key(1),))
        db.execute('UPDATE monitor_instances SET observation=4 WHERE id=?', (key(2),))
        db.execute('UPDATE monitor_instances SET retired=1,incident_open=1 WHERE monitor_id=?', (key(42),))
        db.execute('UPDATE monitor_instances SET paused=1,incident_open=1 WHERE monitor_id=?', (key(83),))
        db.execute('UPDATE monitor_instances SET incident_open=1 WHERE id=?', (key(121),))
        for g in range(26):
            refresh(db, key(g * 41 + 1))
    assert db.execute('SELECT rank,since,until FROM ranks WHERE id=? ORDER BY since', (key(1),)).fetchall() == [
        (1, 0, 1210), (2, 1210, 1310), (3, 1310, None),
    ]
    for at in (1209, 1210, 1309, 1310):
        for state in range(4):
            expected = reference(db, at, state=state)
            assert page(db, at, state=state) == expected
            if len(expected) == 17:
                last, rank, *_ = expected[15]
                cursor = (rank, int.from_bytes(last, 'big'))
                assert page(db, at, cursor, state) == reference(db, at, cursor, state)
    before = page(db, 1310)
    db.execute('BEGIN')
    db.execute('UPDATE monitor_instances SET incident_open=1 WHERE id=?', (key(1),))
    refresh(db, key(1))
    assert page(db, 1310) != before
    db.rollback()
    assert page(db, 1310) == before
    db.close()
    print('Rank transitions, pagination, counts and rollback: OK', flush=True)


if __name__ == '__main__':
    print('SQLite', sqlite3.sqlite_version, flush=True)
    with tempfile.TemporaryDirectory(prefix='nrc-rank-projection-') as temp:
        verify(Path(temp))
        for size in (1000, 10000, 100000):
            run(size, Path(temp))
