"""Match real monitoring histories before exploring incident and delivery ordering."""
import argparse
import json
import os
from pathlib import Path
import subprocess

from campaign_report import campaign_report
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

    def replay(name, events, negative=False):
        log = '<<' + ','.join(map(vector, events)) + '>>'
        trace.write_text(rf'''---- MODULE Trace ----
EXTENDS Monitor
VARIABLE cursor
Log == {log}
Start == Init /\ cursor=0
Schedule == /\ (Close => IF s.scenario \in {{1,3}} THEN s.ack=1 /\ s.dispatch="wrong"
                         ELSE s.ack=0 /\ s.settled=1)
            /\ (Wrong => s.pc=(IF s.scenario \in {{1,3}} THEN "restart" ELSE "race"))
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
        observe(work, output, '^TestMonitoringModel$')
        check(work, output, report)
        report['status'] = 'passed'
