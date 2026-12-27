"""Supplement Streams.tla simulation with a real reader/writer spool history."""
import json
import shutil
import subprocess

from interval_replay import check_intervals, recheck_intervals


CASE = 'sqlite_streams'
CONTROLS = {'swapped_frames', 'cross_stream', 'early_delivery', 'early_credit'}

# Rows: Linux tid, start, stop, request, ordering key. Worker releases add
# sequence, more, outstanding credits, charged flag, then every decoded value.
# Either lane may execute first. The worker holds A until B's terminal return.
MODEL = r'''
Initial == [started |-> {}, released |-> 0]
Accept(s) == s.released = 15
Expected(n) ==
    IF n = 15 THEN <<3,71,2,0,0,0,7>>
    ELSE LET b == n <= 7
             offset == 32 * ((n-1) % 7)
             tail == offset = 192
             count == IF tail THEN 8 ELSE 32
             base == IF b THEN 1000 ELSE 0
             credits == (IF b THEN 3 ELSE 2) - (IF tail THEN 1 ELSE 0)
         IN <<IF b THEN 2 ELSE 1, IF b THEN 93 ELSE 71, 1,
              IF tail THEN 0 ELSE 1, credits, 1>>
            \o [i \in 1..count |-> base + offset + i]
Apply(s,r) ==
    LET fields == SubSeq(r,4,Len(r)) IN
    IF Len(r) = 5 THEN
        IF fields \in {<<1,71>>, <<2,93>>} \land r[4] \notin s.started
        THEN {[s EXCEPT !.started = @ \cup {r[4]}]} ELSE {}
    ELSE IF s.started = {1,2} /\ fields = Expected(s.released+1)
         THEN {[s EXCEPT !.released = @ + 1]} ELSE {}
'''


def overlap(rows):
    if len(rows) != 17 or any(len(r) < 5 or any(type(v) is not int or v < 0 for v in r)
                              or not 0 < r[1] < r[2] or not r[0] for r in rows):
        raise ValueError('invalid stream calls')
    a, b, *worker = rows
    if (len({a[0], b[0], worker[0][0]}) != 3 or any(r[0] != worker[0][0] for r in worker)
            or max(a[2], b[2]) > worker[0][1] or any(x[2] > y[1] for x, y in zip(worker, worker[1:]))):
        raise ValueError('invalid stream owners or worker order')
    duration = min(a[2], b[2]) - max(a[1], b[1])
    if duration <= 0:
        raise ValueError('no strict reader/writer overlap')
    return duration


def validate(evidence):
    """Recheck raw timestamps and payloads independently of TLC's ranked trace."""
    rows = evidence['rows']
    if (overlap(rows) != evidence['overlap_ns'] or evidence['pairs'] != 31 or evidence['overlaps'] != 1
            or evidence['order'] not in ([1, 2, *range(3, 18)], [2, 1, *range(3, 18)])
            or evidence['negative'].keys() != CONTROLS):
        raise ValueError('invalid stream replay evidence')
    for result in evidence['negative'].values():
        if result['exhausted'] is not True or result['distinct'] <= 0 or result['depth'] <= 0:
            raise ValueError('incomplete stream negative replay')
    expected = [[1, 71], [2, 93]]
    credits = 3
    for job, key, base in [(2, 93, 1000), (1, 71, 0)]:
        for start in range(0, 200, 32):
            end = min(start + 32, 200)
            credits -= end == 200
            expected.append([job, key, 1, int(end < 200), credits, 1, *range(base + start + 1, base + end + 1)])
    expected.append([3, 71, 2, 0, 0, 0, 7])
    if [r[3:] for r in rows] != expected:
        raise ValueError('incorrect stream order, contents or credits')


def run(work, output, runner, env):
    """Build in the disposable campaign snapshot. Return one interval evidence dict."""
    spec = work / 'test/model_check/sqlite_streams'
    target = work / 'workspace_db/stream_intervals_test.odin'
    trace = output / 'stream_calls.json'
    if target.exists() or trace.exists():
        raise ValueError('stream probe needs a clean snapshot and fresh trace')
    shutil.copyfile(spec / 'harness/intervals.odin', target)
    try:
        subprocess.run(['./test/run_odin_tests.sh', 'workspace_db',
                        '-define:ODIN_TEST_NAMES=workspace_db.test_stream_intervals'],
                       cwd=work, env=dict(env, NRC_STREAM_INTERVALS=str(trace)), check=True, timeout=300)
    finally:
        target.unlink()
    rows, duration, bad = observations(trace)
    report = {}
    check_intervals(runner, spec, output, report, CASE, rows, MODEL, bad)
    evidence = report['intervals'][CASE]
    evidence['overlap_ns'] = duration
    validate(evidence)
    return evidence


def observations(trace):
    rows = []
    for i, event in enumerate(json.loads(trace.read_text())):
        row = [event[k] for k in ('owner', 'start', 'stop', 'job', 'key')]
        if i >= 2:
            if type(event['more']) is not bool or type(event['charged']) is not bool:
                raise ValueError('invalid stream flags')
            row.extend([event['sequence'], int(event['more']), event['credits'], int(event['charged']), *event['values']])
        rows.append(row)
    duration = overlap(rows)
    # Preserve every clock and owner. Change only observed outcomes.
    bad = {key: [r.copy() for r in rows] for key in CONTROLS}
    chunk = bad['swapped_frames'][2]
    chunk[9], chunk[10] = chunk[10], chunk[9]
    bad['cross_stream'][9][9] = rows[2][9]
    early = bad['early_delivery']
    # Only release order is observed, not when the follow-up read ran.
    # Both terminal releases return one credit. Keep that accounting correct.
    for fields in (slice(3, 7), slice(9, None)):
        early[-1][fields], early[-2][fields] = rows[-2][fields], rows[-1][fields]
    bad['early_credit'][2][7] -= 1
    return rows, duration, bad


def recheck(output, evidence):
    validate(evidence)
    rows, duration, bad = observations(output/'stream_calls.json')
    if duration != evidence['overlap_ns']:
        raise ValueError('stream overlap differs from raw trace')
    states = [dict(started=[], released=0), dict(started=evidence['order'][:1], released=0)]
    states.extend(dict(started=[1, 2], released=n) for n in range(16))
    recheck_intervals(output, CASE, CASE, rows, MODEL, bad, evidence, states)
