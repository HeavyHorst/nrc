"""Observe two independent NRC workers at opposite SQLite commit cuts."""
import argparse
import json
import os
from pathlib import Path
import subprocess

from campaign_report import campaign_report
from interval_replay import check_intervals, recheck_intervals
from model_hunts import bfs
from run_browser_recovery import ROOT, CFG, vector
from run_mutation_audit import mutate


def system_intervals(output, case):
    rows = json.loads((output / f'system{case}-calls.json').read_text())
    if [(owner, shard, key) for owner, _, _, shard, key, _ in rows] != [
            (10*s+k if k else s, s, k) for k in (2, 3, 0, 0) for s in (40, 21)]:
        raise ValueError('unexpected system calls')
    if not (max(r[1] for r in rows[:4]) < rows[4][1] < rows[4][2] <= rows[5][1]
            and rows[5][2] < min(r[2] for r in rows[:4])
            and all(rows[i][2] <= rows[6+i%2][1] for i in range(4))):
        raise ValueError('system calls did not span both held snapshots')
    # A cut after commit makes key 2 durable even without an ACK. The queued
    # peer cannot pass the held writer before a crash. Reads see a prefix.
    model = f'Run == {case}\n' + r'''
Initial == [a |-> 1, b |-> 1]
Apply(v,e) ==
    LET s == e[4]
        k == e[5]
        n == IF s=40 THEN v.a ELSE v.b
        ack == IF Run>=3 \/ (Run=2 /\ k=2) THEN 0 ELSE k
        durable == Run<3 \/ (k=2 /\ s=(IF Run=3 THEN 40 ELSE 21))
    IN IF k=0 THEN (IF e[6]=n THEN {v} ELSE {})
       ELSE IF e[6] # ack THEN {}
       ELSE IF ~durable THEN {v}
       ELSE IF k # n+1 THEN {}
       ELSE IF s=40 THEN {[v EXCEPT !.a=k]} ELSE {[v EXCEPT !.b=k]}
Accept(v) == TRUE
'''
    timing, result, prefix = ([r.copy() for r in rows] for _ in range(3))
    # Move the read of a committed prefix before invocation, or force a
    # successful write to return before the read of the unchanged prefix.
    if case == 1:
        timing[0][2] = rows[4][1]
    else:
        i = int(case == 4)
        timing[4+i][1:3] = [0, rows[i][1]]
    result[0][5] = 2 if not rows[0][5] else 0
    prefix[-1][5] -= 1
    return rows, model, dict(timing=timing, result=result, prefix=prefix)


def recheck(output, intervals):
    for case in range(1, 5):
        name = f'system{case}'
        evidence = intervals[name]
        calls, model, bad = system_intervals(output, case)
        states = [dict(a=1, b=1)]
        for index in evidence['order']:
            _, _, _, shard, key, observed = calls[index-1]
            lane = 'a' if shard == 40 else 'b'
            state = states[-1].copy()
            if key:
                replied = case == 1 or (case == 2 and key == 3)
                if observed != (key if replied else 0):
                    raise ValueError(f'{name}: wrong completion')
                if case <= 2 or (key == 2 and (case, shard) in ((3, 40), (4, 21))):
                    state[lane] += 1
                    if key != state[lane]:
                        raise ValueError(f'{name}: non-prefix write')
            elif observed != state[lane]:
                raise ValueError(f'{name}: inconsistent snapshot')
            states.append(state)
        recheck_intervals(output, 'system/spec', name, calls, model, bad, evidence, states)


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
    replace(executor, 'Request :: struct {', 'Request :: struct {\n    probe_cid: u32,')
    start = 'execute_group :: proc(store: ^Store, port: ^Worker_Lane, first: ^Completion) {'
    replace(executor, start, '''system_sample :: proc(store: ^Store, job: ^Completion, label: string) {
        r := job.request
        rows, tr := scalar(store, "SELECT count(*) FROM tasks")
        history, hr := scalar(store, "SELECT count(*) FROM history")
        receipts, rr := scalar(store, "SELECT count(*) FROM operation_receipts")
        if tr != sql.OK || hr != sql.OK || rr != sql.OK || rows != history || rows != receipts || job.result.status != sql.OK do panic("system prefix")
        buf: [128]byte
        name := fmt.bprintf(buf[:], "%s-%d-%d-%d-%d-%d-%d", label, r.shard, r.probe_cid,
            r.operation_id[15], rows, int(job.result.replayed), sql.get_autocommit(store.db))
        if os.write_entire_file(name, nil) != nil do panic("prefix sample")
    }
    ''' + start)
    commit = 'if rc == sql.OK do rc = commit(store, first.request.shard, count)'
    gate = '''if rc == sql.OK && first.request.operation == .Create_Task && first.request.operation_id[15] == 2 {
        buf: [64]byte
        hold := fmt.bprintf(buf[:], "hold-%d-CUT", first.request.shard)
        if os.exists(hold) {
            assert(count == 1 && first.result.status == sql.OK && !first.result.replayed)
            SAMPLE
            marker: [64]byte
            if os.write_entire_file(fmt.bprintf(marker[:], "gate-%d-CUT", first.request.shard), nil) != nil do panic("gate")
            for _ in 0..<30000 {
                if !os.exists(hold) do break
                time.sleep(time.Millisecond)
            }
            if os.exists(hold) do panic("gate timeout")
        }
    }'''
    durable = '''if rc == sql.OK {
        for member in jobs[:count] {
            if member.request.operation == .Create_Task do system_sample(store, member, "durable")
        }
    }'''
    # After COMMIT the gate consumes the durable marker itself. A held
    # pre-commit transaction needs a separate reading of the writer view.
    before = gate.replace('CUT', '0').replace('SAMPLE', 'system_sample(store, first, "held")')
    after = gate.replace('CUT', '1').replace('SAMPLE', '')
    replace(executor, commit, '\n'.join([before, commit, durable, after]))
    worker = 'worker_db.odin'
    replace(worker, 'owned_request.request_id = id',
            'owned_request.request_id = id\n    owned_request.probe_cid = correlation')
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
    report.update(replays={}, negative={}, mutants={}, implementation_mutants={}, system_readings=1)

    def replay(name, rows, group='negative'):
        log = '<<' + ','.join(map(vector, rows)) + '>>'
        trace.write_text(rf'''---- MODULE Trace ----
EXTENDS System
VARIABLE cursor
Log == {log}
Start == Init /\ cursor=[i \in Shards |-> 0]
Match == Action /\ Consume(Log,cursor,cursor',s'.event)
ReplayStep == Match \/ UNCHANGED <<s,cursor>>
Missing == ~(Done /\ (\A i \in Shards: cursor[i]=Len(LaneLog(Log,i))))
====
''')
        (output / f'{name}.tla').write_text(trace.read_text())
        report[group][name] = bfs(runner, trace, 'INIT Start\nNEXT ReplayStep\nINVARIANT Missing\n',
                                  output, name, 'Missing' if group == 'replays' else None)
        if group == 'replays' and report[group][name]['witness_steps'] != len(rows):
            raise ValueError(f'incomplete replay: {name}')

    for case in range(1, 5):
        rows = json.loads((output / f'system{case}.json').read_text())
        if rows[0] != [0, case]:
            raise ValueError(f'wrong system schedule {case}')
        replay(f'system{case}', rows, 'replays')
        check_intervals(runner, spec, output, report, f'system{case}', *system_intervals(output, case))
        i = rows.index([4, 21, 0, 3])
        replay(f'foreign{case}', rows[:i] + [[4, 40, 0, 3]] + rows[i+1:])
        replay(f'missing{case}', rows[:i] + rows[i+1:])
        if case == 1:
            i = rows.index([9, 40]) + 1
            j = rows.index([15, 40, 2, 2, 2, 0, 1])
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
            i = rows.index([11, 3]) + 1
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
