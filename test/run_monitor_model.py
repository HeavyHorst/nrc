"""Match real monitoring histories before exploring incident and delivery ordering."""
import argparse
import json
import os
from pathlib import Path
import subprocess

from campaign_report import campaign_report, pinned_hegel
from model_hunts import bfs
from run_browser_recovery import CFG, ROOT, vector
from run_mutation_audit import mutate


def observe(work, output, pattern):
    subprocess.run(['go', 'test', '-count=1', '-run', pattern, '-v', '.'],
                   cwd=work / 'test/e2e', check=True,
                   env=dict(os.environ, NRC_MONITOR_TRACE=str(output)))


def check(work, output, report):
    runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'], cwd=work, text=True).strip()
    spec = work / 'test/model_check/monitoring/spec'
    model = spec / 'Monitor.tla'
    trace = spec / 'Trace.tla'
    report.update(replays={}, negative={}, hunts={}, mutants={})

    def replay(name, events, negative=False, module='Monitor'):
        log = '<<' + ','.join(map(vector, events)) + '>>'
        schedule = r'''/\ (Close => IF s.scenario \in {1,3} THEN s.ack=1 /\ s.dispatch="wrong"
                         ELSE s.ack=0 /\ s.settled=1)
            /\ (Wrong => s.pc=(IF s.scenario \in {1,3} THEN "restart" ELSE "race"))''' if module == 'Monitor' else 'TRUE'
        trace.write_text(rf'''---- MODULE Trace ----
EXTENDS {module}
VARIABLE cursor
Log == {log}
Start == Init /\ cursor=0
Schedule == {schedule}
Match == /\ cursor<Len(Log) /\ Action /\ Schedule /\ s'.event=Log[cursor+1] /\ cursor'=cursor+1
Step == Match \/ UNCHANGED <<s,cursor>>
Missing == ~(Done /\ cursor=Len(Log))
====
''')
        (output / f'{name}.tla').write_text(trace.read_text())
        result = bfs(runner, trace, 'INIT Start\nNEXT Step\nINVARIANT Missing\n', output,
                     name, None if negative else 'Missing')
        report['negative' if negative else 'replays'][name] = result

    histories = {}
    for n in range(1, 5):
        events = json.loads((output / f'monitor{n}.json').read_text())
        if events[0] != [0, n] or events.count([7]) != 2:
            raise ValueError(f'incomplete monitor scenario {n}')
        histories[n] = events
        replay(f'monitor{n}', events)

    # Match each concrete execution before exploring alternative orderings.
    stages = {
        'Lease': (2, 'live == at<s.until', 'live == at<=s.until'),
        'Overflow': (1, 'left == IF current THEN 0 ELSE s.lost', 'left == 0'),
        'Race': (4, 'IF exact THEN 2 ELSE 0', 'IF exact THEN 1 ELSE 0'),
        'Commit': (2, 'IF replay=1 THEN s.rows ELSE Applied', 'IF replay=1 THEN <<1,1,1,1,2,1>> ELSE Applied'),
    }
    observed = {}
    for stage, (count, _, _) in stages.items():
        for n in range(1, count+1):
            name = stage.lower() + str(n)
            rows = json.loads((output / f'{name}.json').read_text())
            if stage == 'Lease':
                if [r[:3] for r in rows[3:5]] != ([[1,2,1],[2,1,0]] if n == 1 else [[2,1,0],[1,2,1]]):
                    raise ValueError(f'wrong expiry order: {name}')
            elif stage != 'Overflow' and rows[0] != [0,n]:
                raise ValueError(f'wrong scenario: {name}')
            observed[name] = rows
            replay(name, rows, module='Monitor'+stage)

    for stage, n, before, after in [
        ('Lease', 1, [1,2,1,9,1,1,1], [1,2,1,4,2,0,0]),
        ('Lease', 2, [1,2,2,9,1,2,2], [1,2,2,4,2,0,0]),
        ('Overflow', 1, [2,4,1,34,0,0], [2,4,1,0,0,0]),
        ('Race', 1, [1,2,2], [1,1,2]),
        ('Race', 3, [2,3,5,1,0], [2,3,5,2,1]),
        ('Race', 4, [3,0], [3,1]),
        ('Commit', 1, [1,0,0,0,0,0,0], [1,0,0,0,0,1,0]),
        ('Commit', 2, [1,1,1,1,1,1,1], [1,1,1,1,1,0,1]),
    ]:
        name = stage.lower() + str(n)
        rows = observed[name].copy()
        rows[rows.index(before)] = after
        replay(name+'_bad', rows, True, 'Monitor'+stage)

    for n, name, before, after in [
        (1, 'missing', [2, 2, 3, 0, 1, 0, 0], [2, 2, 4, 0, 0, 0, 0]),
        (2, 'conflict', [1, 5, 0, 1, 0], [1, 5, 0, 1, 2]),
        (1, 'snapshot', [6, 1, 2, 1, 4], [6, 1, 2, 1, 2]),
        (2, 'lease', [6, 2, 9, 0, 0], [6, 2, 4, 2, 0]),
        (3, 'revision', [1, 6, 0, 0, 0], [1, 6, 0, 0, 1]),
        (3, 'human', [4, 0, 1], [4, 2, 1]),
        (1, 'actor', [4, 0, 0], [4, 2, 0]),
        (2, 'value', [1, 5, 5, 1, 0], [1, 5, 5, 1, 2]),
        (4, 'action', [6, 3, 9, 0, 0], [6, 3, 4, 1, 0]),
        (2, 'relabel', [0, 2], [0, 1]),
        (4, 'retire', [5, 1], [5, 0]),
        (3, 'inherited', [3, 2, 1, 0], [3, 2, 1, 1]),
    ]:
        rows = histories[n].copy()
        rows[rows.index(before)] = after
        replay(name, rows, True)
    replay('truncated', histories[3][:-1], True)
    replay('suffix', histories[1] + [[7]], True)

    report['search'] = bfs(runner, model, CFG+'INVARIANTS Accounting FIFO Threshold Removed Lease\n', output, 'search')
    for inv in ('NoEarly', 'NoLate'):
        report['hunts'][inv] = bfs(runner, model, CFG+'INVARIANT '+inv+'\n', output, inv, inv)
    source = model.read_text()
    for name, inv, old, new in [
        ('premature', 'Threshold', 'count=2 /\\ ~Open', 'count=1 /\\ ~Open'),
        ('lost', 'Accounting', 'Append(@,2+2*s.ack)', '@'),
        ('duplicate', 'Accounting', '!.queue=Tail(@)', '!.queue=@'),
        ('wrong_end', 'FIFO', '!.queue=Tail(@)', '!.queue=SubSeq(@,1,Len(@)-1)'),
        ('re_retire', 'Removed', 'Move("active",<<5,1>>)', '[Move("active",<<5,1>>) EXCEPT !.retired=1]'),
    ]:
        model.write_text(mutate(source, dict(name=name, old=old, new=new)))
        report['mutants'][name] = bfs(runner, model, CFG+'INVARIANT '+inv+'\n', output, name, inv)
    model.write_text(source)

    report['stages'] = {}
    for stage, (_, old, new) in stages.items():
        path = spec / f'Monitor{stage}.tla'
        report['stages'][stage] = bfs(runner, path, CFG+'INVARIANT Safety\n', output, stage+'_search')
        report['hunts'][stage] = bfs(runner, path, CFG+'INVARIANT Hunt\n', output, stage+'_hunt', 'Hunt')
        if stage == 'Race':
            report['hunts']['RunFirst'] = bfs(runner, path, CFG+'INVARIANT RunFirst\n', output, 'RunFirst', 'RunFirst')
        source = path.read_text()
        path.write_text(mutate(source, dict(name=stage, old=old, new=new)))
        report['mutants'][stage] = bfs(runner, path, CFG+'INVARIANT Safety\n', output, stage+'_fault', 'Safety')
        path.write_text(source)

    # Recompile the real command handler in the frozen checkout. A successful
    # probe is required: a compiler error or timeout cannot kill this mutant.
    path = work / 'sqlite_monitoring.odin'
    path.write_text(mutate(path.read_text(), dict(name='receipt',
        old='return sqlite_monitor_ack(output, r, true)', new='return sqlite_monitor_ack(output, r, false)')))
    changed = output / 'server'
    changed.mkdir()
    observe(work, changed, '^TestMonitoringModel$/^1$')
    rows = json.loads((changed / 'monitor1.json').read_text())
    expected = histories[1].copy()
    expected[expected.index([1, 5, 1, 1, 2])] = [1, 5, 1, 1, 1]
    if rows != expected:
        raise ValueError('expected only the replay flag to change')
    replay('receipt', rows, True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    with campaign_report(ROOT, 'monitoring', parser.parse_args()) as (work, output, report):
        subprocess.run(['./test/run_odin_tests.sh', '.', '-define:ODIN_TEST_LOG_LEVEL=error',
                        '-define:ODIN_TEST_NAMES=main.test_monitor_lease_boundary,main.test_sqlite_monitor_overflow_and_resync'],
                       cwd=work, check=True, env=dict(os.environ, NRC_MONITOR_TRACE=str(output),
                                                     HEGEL_LIBHEGEL_PATH=pinned_hegel(ROOT, work)))
        observe(work, output, '^TestMonitor(ingModel|Race|Commit)$')
        check(work, output, report)
        report['status'] = 'passed'
