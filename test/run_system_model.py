"""Observe two independent NRC workers at opposite SQLite commit cuts."""
import argparse
import json
import os
from pathlib import Path
import subprocess

from campaign_report import campaign_report
from model_hunts import bfs
from run_browser_recovery import ROOT, CFG, vector
from run_mutation_audit import mutate


def instrument(work):
    def replace(file, old, new):
        path = work / file
        path.write_text(mutate(path.read_text(), dict(name=file, old=old, new=new)))

    # The normal heartbeat can overtake a queued task frame. These echoes
    # must use the same FIFO as the ACKs and broadcasts they fence.
    replace('message_handlers.odin', 'priority = true, shard_independent = true',
            'priority = false, shard_independent = false')
    executor = 'workspace_db/executor_linux.odin'
    replace(executor, 'import "core:os"', 'import "core:os"\nimport "core:fmt"')
    commit = 'if rc == sql.OK do rc = commit(store, first.request.shard, count)'
    gate = '''if rc == sql.OK && first.request.operation == .Create_Task && first.request.operation_id[15] == 2 {
        buf: [64]byte
        hold := fmt.bprintf(buf[:], "hold-%d-CUT", first.request.shard)
        if os.exists(hold) {
            assert(count == 1 && first.result.status == sql.OK && !first.result.replayed)
            marker: [64]byte
            if os.write_entire_file(fmt.bprintf(marker[:], "gate-%d-CUT", first.request.shard), nil) != nil do panic("gate")
            for _ in 0..<30000 {
                if !os.exists(hold) do break
                time.sleep(time.Millisecond)
            }
            if os.exists(hold) do panic("gate timeout")
        }
    }'''
    replace(executor, commit, '\n'.join([gate.replace('CUT', '0'), commit, gate.replace('CUT', '1')]))
    worker = 'worker_db.odin'
    replace(worker, 'import "core:log"', '''import "core:log"
import "core:os"
import "core:fmt"
@(thread_local) system_handle: Connection_Handle
@(thread_local) system_shard: int
system_mark :: proc(label: string, shard: int) {
    buf: [64]byte
    if os.write_entire_file(fmt.bprintf(buf[:], "%s-%d", label, shard), nil) != nil do panic("marker")
}''')
    anchor = 'state.next_request = id\n\tstate.pending[id] = {'
    replace(worker, anchor, '''if request.operation == .Create_Task {
        if correlation == 2 {system_handle = c.handle; system_shard = request.shard}
        if correlation == 3 do system_mark("queued", request.shard)
    }
    ''' + anchor)
    drain = 'worker_db_drain :: proc() -> (did_work: bool) {'
    replace(worker, drain, drain + '''
    if system_handle != {} && connection_get_by_handle(system_handle) == nil {
        system_mark("gone", system_shard)
        system_handle = {}
    }''')
    callback = 'pending.callback(c, pending.correlation, job)'
    replace(worker, callback, '''if c == nil && pending.correlation == 2 && job.request.operation == .Create_Task do system_mark("stale", job.request.shard)
            ''' + callback)


def observe(work, output, pattern='^TestSystemModel$'):
    subprocess.run(['go', 'test', '-count=1', '-run', pattern, '-v', '.'], cwd=work/'test/e2e',
                   env=dict(os.environ, NRC_SYSTEM_MODEL='1', NRC_OPERATION_TRACE_DIR=str(output)), check=True)


def check(work, output, report):
    runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'], cwd=work, text=True).strip()
    spec = work / 'test/model_check/system/spec'
    model = spec / 'System.tla'
    trace = spec / 'Trace.tla'
    report.update(replays={}, negative={}, mutants={}, implementation_mutants={})

    def replay(name, rows, group='negative'):
        log = '<<' + ','.join(map(vector, rows)) + '>>'
        trace.write_text(rf'''---- MODULE Trace ----
EXTENDS System
VARIABLE cursor
Log == {log}
Start == Init /\ cursor=0
Match == /\ Action
         /\ IF s'.event= <<>> THEN UNCHANGED cursor
            ELSE /\ cursor<Len(Log) /\ Log[cursor+1]=s'.event /\ cursor'=cursor+1
ReplayStep == Match \/ UNCHANGED <<s,cursor>>
Missing == ~(Done /\ cursor=Len(Log))
====
''')
        (output / f'{name}.tla').write_text(trace.read_text())
        report[group][name] = bfs(runner, trace, 'INIT Start\nNEXT ReplayStep\nINVARIANT Missing\n',
                                  output, name, 'Missing' if group == 'replays' else None)

    for case in range(1, 5):
        rows = json.loads((output / f'system{case}.json').read_text())
        if rows[0] != [0, case]:
            raise ValueError(f'wrong system schedule {case}')
        replay(f'system{case}', rows, 'replays')
        i = rows.index([4, 21, 0, 3])
        replay(f'foreign{case}', rows[:i] + [[4, 40, 0, 3]] + rows[i+1:])
        replay(f'missing{case}', rows[:i] + rows[i+1:])
        if case == 1:
            i = rows.index([9, 40]) + 1
            j = rows.index([3, 40, 2, 2])
            replay('early', rows[:i] + [rows[j]] + rows[i:j] + rows[j+1:])
            replay('suffix', rows + [[4, 21, 0, 3]])
        elif case == 2:
            i = rows.index([13, 40])
            replay('stale', rows[:i] + [[3, 40, 2, 2]] + rows[i+1:])
            changed = json.loads((output / 'mutant/system2.json').read_text())
            expected = [row for row in rows if not (row[0] in (4, 14) and row[2:] == [0, 2])]
            if changed != expected:
                raise ValueError('expected missing broadcasts to both subscribers on each shard')
            replay('suppressed', changed, 'implementation_mutants')
        else:
            i = rows.index([11]) + 1
            for shard, n in ((40, 2 if case == 3 else 1), (21, 1 if case == 3 else 2)):
                j = rows.index([6, shard, n], i)
                replay(f'recovery{case}_{shard}', rows[:j] + [[6, shard, 3-n], [7, shard, 3-n]] + rows[j+2:])
            replay(f'duplicate{case}', rows[:-1] + [[7, 21, 4]])

    report['search'] = bfs(runner, model, CFG+'INVARIANTS Durable Recovery Routing Delivery Replacement\n', output, 'search')
    original = model.read_text()
    for name, inv, old, new in [
        ('misroute', 'Routing', '!.owner=i % s.workers', '!.owner=i % 2'),
        ('lost', 'Recovery', '!.rows=s.lane[i].rows', '!.rows=1'),
        ('phantom', 'Recovery', '!.rows=s.lane[i].rows', '!.rows=2'),
        ('duplicateWrite', 'Durable', 'IF hit THEN @ ELSE @+1', '@+1'),
        ('excluded', 'Replacement', 'THEN x.pending ELSE <<>>', 'THEN <<>> ELSE <<>>'),
        ('rebroadcast', 'Delivery', 'hit /\\ x.round>0', 'FALSE'),
        ('disconnected', 'Delivery', 'hit /\\ x.round>0', '(hit /\\ x.round>0) \\/ x.stale'),
    ]:
        model.write_text(mutate(original, dict(name=name, old=old, new=new)))
        report['mutants'][name] = bfs(runner, model, CFG+'INVARIANT '+inv+'\n', output, name, inv)
    model.write_text(original)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    with campaign_report(ROOT, 'system', parser.parse_args()) as (work, output, report):
        instrument(work)
        observe(work, output)
        handler = work / 'task_handlers.odin'
        anchor = 'if !job.result.replayed do broadcast_task_created('
        handler.write_text(mutate(handler.read_text(), dict(name='suppressed', old=anchor,
            new='if c != nil && !job.result.replayed do broadcast_task_created(')))
        observe(work, output / 'mutant', '^TestSystemModel$/^2$')
        check(work, output, report)
        report['status'] = 'passed'


if __name__ == '__main__':
    main()
