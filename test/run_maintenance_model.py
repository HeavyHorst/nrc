"""Exercise timer-driven SQLite maintenance alongside client writes."""
import argparse
from functools import partial
import json
import os
from pathlib import Path
import subprocess

from campaign_report import campaign_report, pinned_hegel
from interval_replay import check_intervals
from maintenance_load import instrument_load, check_load
from maintenance_mix import instrument_mix, check_mix
from model_hunts import bfs
from run_browser_recovery import ROOT, CFG, vector
from run_mutation_audit import mutate


MIXED_INTERVALS = r'''
Initial == [committed |-> FALSE, writers |-> {}, stale |-> 0]
Apply(v,e) ==
    CASE e[1]=4 -> IF SubSeq(e,4,5) = (IF v.committed THEN <<v.stale,Cardinality(v.writers)>> ELSE <<0,0>>)
                   THEN {v} ELSE {}
      [] e[1]=5 -> IF ~v.committed /\ v.stale=64 /\ Cardinality(v.writers)+1=e[4]
                   THEN {[v EXCEPT !.committed=TRUE]} ELSE {}
      [] e[1]=3 -> IF ~v.committed /\ v.stale=0 /\ SubSeq(e,4,5) = <<64,65>>
                   THEN {[v EXCEPT !.stale=64]} ELSE {}
      [] OTHER -> IF ~v.committed /\ e[4]=100+e[1] /\ e[5]=Cardinality(v.writers)+1
                  THEN {[v EXCEPT !.writers=@ \cup {e[1]}]} ELSE {}
Accept(v) == v.committed /\ v.writers={1,2} /\ v.stale=64
'''


def instrument(work):
    def replace(file, old, new):
        path = work / file
        path.write_text(mutate(path.read_text(), dict(name=file, old=old, new=new)))

    worker = 'worker_db.odin'
    replace(worker, 'import "core:log"', 'import "core:log"\nimport "core:os"\nimport "core:fmt"')
    tick = 'worker_db_monitor_maintenance :: proc() {'
    replace(worker, tick, '''@(thread_local) maintenance_tick, maintenance_page: int
    maintenance_mark :: proc(name: string) {
        if os.write_entire_file(name, nil) != nil do panic("maintenance marker")
    }
    ''' + tick + '''
    if !os.exists("active") do return
    if maintenance_tick == 0 {
        // Only the fixture shards are due during this experiment.
        first_idle := os.exists("rotate") ? 3 : 1
        for i in first_idle..<LOGICAL_SHARD_COUNT {
            td.database.monitor_due[i] = time.time_add(nrc_time_now_monotonic(), time.Hour)
        }
    }
    ''')
    budget = 'state.monitor_budget = MONITOR_MAINTENANCE_JOBS_PER_TICK'
    replace(worker, budget, 'maintenance_tick += 1\n    ' + budget)
    submit = 'state.next_request = id\n\tstate.pending[id] = {'
    replace(worker, submit, '''if request.opcode == .C_ApplyTransaction && os.exists("collect") {
        buf: [64]byte
        maintenance_mark(fmt.bprintf(buf[:], "writer-%d", correlation))
    }
    ''' + submit)
    replace(worker, 'timestamp       = nrc_time_unix_nanos(),\n\t\tmonitor_cursor',
            'timestamp       = nrc_time_unix_nanos() + i64(time.Hour),\n\t\tmonitor_cursor')
    replace(worker, 'state.monitor_pending = true', '''state.monitor_pending = true
    if os.exists("collect") do maintenance_mark("admitted")''')
    callback = 'pending.callback(c, pending.correlation, job)'
    replace(worker, callback, '''if job.request.opcode == .C_ApplyTransaction && (os.exists("before") || os.exists("after")) {
                panic("transaction callback while commit gate held")
            }
            ''' + callback)
    anchor = 'state.monitor_pending = false'
    replace(worker, anchor, anchor + '''
    if job.result.status != sql.OK do panic("maintenance failed")
    maintenance_page += 1
    buf: [160]byte
    req, result := job.request, job.result.command
    maintenance_mark(fmt.bprintf(buf[:], "budget-%d-%d-%d", maintenance_page, maintenance_tick, state.monitor_budget))
    maintenance_mark(fmt.bprintf(buf[:], "page-%d-%d-%d-%d-%d-%d", maintenance_page, req.shard,
        req.monitor_cursor, req.monitor_through, result.monitor_cursor, result.monitor_through))''')
    end = 'worker_db_submit_monitor_maintenance()\n}\n\n// Presence batches'
    replace(worker, end, '''worker_db_submit_monitor_maintenance()
    if !state.monitor_pending {
        maintenance_mark(fmt.bprintf(buf[:], "idle-%d-%d", maintenance_page, maintenance_tick))
    }
}

// Presence batches''')
    executor = 'workspace_db/executor_linux.odin'
    replace(executor, 'import "core:os"', 'import "core:os"\nimport "core:fmt"')
    start = 'execute_group :: proc(store: ^Store, port: ^Worker_Lane, first: ^Completion) {'
    replace(executor, start, '''maintenance_hold :: proc(name: string) {
        for _ in 0..<30000 {
            if !os.exists(name) do return
            time.sleep(time.Millisecond)
        }
        panic("maintenance gate timed out")
    }
    ''' + start + '''
    mixed := first.request.opcode == .C_ApplyTransaction && os.exists("mixed")
    if mixed do maintenance_hold("collect")''')
    commit = 'if rc == sql.OK do rc = commit(store, first.request.shard, count)'
    replace(executor, commit, '''if mixed {
        if rc != sql.OK || sql.get_autocommit(store.db) != 0 || count != 3 ||
           jobs[1].request.operation != .Monitor_Maintenance || jobs[1].result.command.monitor_cursor != 64 ||
           jobs[1].result.command.monitor_through != 65 {panic("wrong maintenance group")}
        for member, i in jobs[:count] {
            if member.request.shard != 0 || member.result.status != sql.OK do panic("wrong member")
            if i != 1 && (member.request.opcode != .C_ApplyTransaction || member.result.command.count != 5 ||
                member.request.operation_id[15] != u8(7+i)) {panic("wrong writer")}
        }
        if os.write_entire_file("at-before", nil) != nil do panic("before")
        maintenance_hold("before")
    }
    ''' + commit + '''
    if mixed {
        if rc != sql.OK || sql.get_autocommit(store.db) == 0 do panic("commit")
        if os.write_entire_file("at-after", nil) != nil do panic("after")
        maintenance_hold("after")
    }''')


def observe(work, output, pattern='^TestMaintenance', log=None):
    subprocess.run(['go', 'test', '-count=1', '-run', pattern, '-v', '.'], cwd=work/'test/e2e',
                   stdout=log, stderr=subprocess.STDOUT,
                   env=dict(os.environ, NRC_MAINT_MODEL='1', NRC_OPERATION_TRACE_DIR=str(output)), check=True)


def check(work, output, report):
    runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'], cwd=work, text=True).strip()
    spec = work / 'test/model_check/maintenance/spec'
    model = spec / 'Maintenance.tla'
    trace = spec / 'Trace.tla'
    report.update(replays={}, negative={}, mutants={}, implementation_mutants={}, stages={})

    calls = json.loads((output/'mixed-calls.json').read_text())
    if [r[0] for r in calls] != [4,5,4,1,2,3] or not all(
            r[1] < calls[1][1] < calls[1][2] < r[2] for r in calls[3:]):
        raise ValueError('expected two writers and one maintenance page spanning COMMIT')
    late = [r.copy() for r in calls]
    late[1][1:3] = [calls[2][2], calls[2][2]+1]
    partial_view = [r.copy() for r in calls]
    partial_view[2][4] = 1
    wrong_cursor = [r.copy() for r in calls]
    wrong_cursor[-1][3] = 65
    check_intervals(runner, spec, output, report, 'mixed', calls, MIXED_INTERVALS,
                    dict(late=late, partial=partial_view, cursor=wrong_cursor))

    def replay(name, rows, group='negative', module='Maintenance'):
        log = '<<' + ','.join(map(vector, rows)) + '>>'
        trace.write_text(rf'''---- MODULE Trace ----
EXTENDS {module}
VARIABLE cursor
Log == {log}
Start == Init /\ cursor=0
Match == /\ cursor<Len(Log) /\ Step /\ s'.event=Log[cursor+1] /\ cursor'=cursor+1
ReplayStep == Match \/ UNCHANGED <<s,cursor>>
Missing == ~(Done /\ cursor=Len(Log))
====
''')
        (output / f'{name}.tla').write_text(trace.read_text())
        report[group][name] = bfs(runner, trace, 'INIT Start\nNEXT ReplayStep\nINVARIANT Missing\n',
                                  output, name, 'Missing' if group == 'replays' else None)
        if group == 'replays' and report[group][name]['witness_steps'] != len(rows):
            raise ValueError(f'incomplete replay: {name}')

    for case in range(1, 5):
        rows = json.loads((output / f'maintenance{case}.json').read_text())
        if rows[0] != [0, case]:
            raise ValueError(f'wrong maintenance schedule {case}')
        replay(f'maintenance{case}', rows, 'replays')
        replay(f'truncated{case}', rows[:-1])
        replay(f'suffix{case}', rows+[rows[-1]])
        if case < 4:
            i = rows.index([5, 0])+1
            replay(f'early{case}', rows[:i]+[[1, 0, 64, 0]]+rows[i+1:])
            replay(f'duplicate{case}', rows[:-1]+[[1, 0, 65, 3]])
            if case != 1:
                i = rows.index([6])+1
                replay(f'partial{case}', rows[:i]+[[1, 0, 0, 2]]+rows[i+1:])
            continue
        if rows[-3:] != [[1, 0, 321, 0], [1, 1, 257, 0], [1, 2, 193, 0]]:
            raise ValueError('wrong shard sizes')
        # Swap only page identities across the tick boundary, keeping both
        # budgets intact and each shard's own cursor chain in order.
        replay('overtake', rows[:12]+[rows[13][:-2]+rows[12][-2:], rows[12][:-2]+rows[13][-2:]]+rows[14:])
        replay('cursor', rows[:7]+[[2, 0, 0, 0]+rows[7][4:]]+rows[8:])
        changed = json.loads((output/'mutant/maintenance4.json').read_text())
        expected = [row[:-2]+[n//7+1, 6-n%7] for n, row in enumerate(rows[4:-3])]
        if changed != rows[:4]+expected+rows[-3:]:
            raise ValueError('expected only a seven-job tick budget')
        replay('short_tick', changed, 'implementation_mutants')

    report['search'] = bfs(runner, model, CFG+'INVARIANTS Atomic Budget RotationBound Reset Exact\n', output, 'search')
    original = model.read_text()
    for name, inv, old, new in [
        ('lost', 'Atomic', '!.stale[1]=64', '!.stale[1]=0'),
        ('extra', 'Budget', 's.budget=0 THEN 7', 's.budget=0 THEN 8'),
        ('monopoly', 'RotationBound', '!.next=(i%3)+1', '!.next=i'),
        ('tick_reset', 'RotationBound', '!.next=(i%3)+1', '!.next=IF left=0 THEN 1 ELSE (i%3)+1'),
        ('resume', 'Reset', '!.cursor=Zero', '!.cursor= <<64,0,0>>'),
        ('repeat', 'Exact', 'IF s.index>@ THEN @+1 ELSE @', 'IF s.index>@ \\/ s.pc="retry" THEN @+1 ELSE @'),
    ]:
        model.write_text(mutate(original, dict(name=name, old=old, new=new)))
        report['mutants'][name] = bfs(runner, model, CFG+'INVARIANT '+inv+'\n', output, name, inv)
    model.write_text(original)
    check_load(runner, spec, output, report, partial(replay, module='Pressure'))
    check_mix(runner, spec, output, report, replay)
    admission = spec/'Admission.tla'
    common = 'SPECIFICATION Spec\nCHECK_DEADLOCK FALSE\nPROPERTY Progress\nCONSTANTS '
    config = common+'BytePressure = FALSE FrameReserve = FALSE RetryOnRelease = '
    report['stages']['Admission'] = bfs(runner, admission, config+'TRUE\n', output, 'admission')
    report['saturation'] = bfs(runner, admission, config+'FALSE\n', output, 'saturation', 'Progress')
    actions = json.loads((output/'saturation.log.trace.json').read_text())['counterexample']['action']
    cycle = [[src[1]['used'], action['name'], dst[1]['used']] for src, action, dst in actions]
    if cycle != [[48, 'Tick', 48], [48, 'Drain', 16], [16, 'Refill', 48]] or actions[-1][2] != actions[0][0]:
        raise ValueError('expected a full-port cycle with continuing client dispatch')
    report['saturation']['actions'] = cycle
    config = common+'BytePressure = TRUE RetryOnRelease = TRUE FrameReserve = '
    report['stages']['Bytes'] = bfs(runner, admission, config+'FALSE\n', output, 'bytes')
    report['byte_saturation'] = bfs(runner, admission, config+'TRUE\n', output, 'byte_saturation', 'Progress')
    actions = json.loads((output/'byte_saturation.log.trace.json').read_text())['counterexample']['action']
    cycle = [[src[1]['used'], action['name'], dst[1]['used']] for src, action, dst in actions]
    if cycle != [[2, 'Tick', 2], [2, 'Drain', 1], [1, 'Tick', 1], [1, 'Refill', 2]] or actions[-1][2] != actions[0][0]:
        raise ValueError('expected a rejected retry between writer release and refill')
    report['byte_saturation']['actions'] = cycle


def check_byte_retry(work, output, report):
    path = work/'workspace_db/executor_linux.odin'
    source = path.read_text()
    anchor = 'request.operation == .Get_Task || request.operation == .Command) && !take_credit'
    mutant = mutate(source, dict(name='frame_reserve', old=anchor,
                    new=anchor.replace(')', ' || request.operation == .Monitor_Maintenance)')))
    env = dict(os.environ, HEGEL_LIBHEGEL_PATH=pinned_hegel(ROOT, work))
    name = 'test_worker_db_monitor_byte_retry'
    for case, code in [('byte_worker', source), ('frame_reserve', mutant)]:
        path.write_text(code)
        result = output/f'{case}.json'
        log = output/f'{case}.log'
        with log.open('w') as stream:
            run = subprocess.run(['./test/run_odin_tests.sh', '.', '-define:ODIN_TEST_LOG_LEVEL=error',
                                  f'-define:ODIN_TEST_NAMES=main.{name}', f'-define:ODIN_TEST_JSON_REPORT={result}'],
                                 cwd=work, env=env, stdout=stream, stderr=subprocess.STDOUT)
        if not result.exists():
            raise ValueError(f'missing worker test result: {log}')
        test, = json.loads(result.read_text())['packages']['main']
        passed = case == 'byte_worker'
        if (test['name'] != name or test['success'] is not passed or (run.returncode == 0) != passed
                or not passed and 'maintenance missed first byte release' not in log.read_text()):
            raise ValueError(f'unexpected worker result: {log}')
        report[case] = 'admitted' if passed else 'missed first release'
    path.write_text(source)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    with campaign_report(ROOT, 'maintenance', parser.parse_args()) as (work, output, report):
        check_byte_retry(work, output, report)
        instrument(work)
        instrument_load(work)
        instrument_mix(work)
        observe(work, output)
        executor = work/'workspace_db/executor_linux.odin'
        source = executor.read_text()
        guard = 'if lane == 0 && port.streaming != 0 do continue\n\t\t\tjob := take_lane_job(port)'
        executor.write_text(mutate(source, dict(name='stream_exclusion', old=guard, new='job := take_lane_job(port)')))
        log = output/'stream_exclusion.log'
        try:
            with log.open('w') as stream:
                observe(work, output/'overtake', '^TestMaintenanceStream$/^1$', stream)
        except subprocess.CalledProcessError:
            if 'panic: queued group overtook final stream return' not in log.read_text():
                raise
            report['stream_exclusion'] = 'overtook final return'
        else:
            raise ValueError('stream exclusion mutant survived')
        finally:
            executor.write_text(source)
        path = work/'worker_db.odin'
        path.write_text(mutate(path.read_text(), dict(name='short_tick',
            old='MONITOR_MAINTENANCE_JOBS_PER_TICK :: 8', new='MONITOR_MAINTENANCE_JOBS_PER_TICK :: 7')))
        observe(work, output/'mutant', '^TestMaintenanceModel$/^4$')
        check(work, output, report)
        report['status'] = 'passed'


if __name__ == '__main__':
    main()
