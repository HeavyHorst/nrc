"""Exercise timer-driven SQLite maintenance alongside client writes."""
import argparse
from functools import partial
import json
import os
from pathlib import Path
import subprocess

from admission_replay import replay as replay_admission
from campaign_report import campaign_report
from interval_replay import check_intervals
from maintenance_load import instrument_load, instrument_ledger, check_load
from maintenance_mix import instrument_mix, check_mix
from model_hunts import bfs
from property_sources import contracts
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
    replace(worker, end, '''{
        maintenance_mark(fmt.bprintf(buf[:], "published-%d-%d-%d-%d-%d-%d-%d-%d", maintenance_page,
            req.request_id, req.shard, state.monitor_cursors[req.shard], state.monitor_through[req.shard],
            state.monitor_shard, maintenance_tick, state.monitor_budget))
    }
    worker_db_submit_monitor_maintenance()
    if !state.monitor_pending {
        maintenance_mark(fmt.bprintf(buf[:], "idle-%d-%d", maintenance_page, maintenance_tick))
    }
}

// Presence batches''')
    attach = 'td.database.port = port'
    replace(worker, attach, attach + '''
    if os.exists("at-before") {
        buf: [96]byte
        maintenance_mark(fmt.bprintf(buf[:], "reset-%d-%d-%d-%d-%d", td.database.monitor_cursors[0],
            td.database.monitor_cursors[1], td.database.monitor_cursors[2], td.database.monitor_through[0], port.in_flight))
    }''')
    executor = 'workspace_db/executor_linux.odin'
    replace(executor, 'import "core:os"', 'import "core:os"\nimport "core:fmt"')
    publish = 'published = true\n\tif rejection != nil do rejection^ = .None'
    replace(executor, publish, publish + '''
    if os.exists("collect") && os.exists("mixed") {
        buf: [96]byte
        if os.write_entire_file(fmt.bprintf(buf[:], "queued-%d-%d-%d-%d", port.writer_in_flight,
            request.request_id, request.shard, request.operation_id[15]), nil) != nil {panic("queue marker")}
    }''')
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
    if os.exists("at-before") && !mixed && first.request.operation == .Monitor_Maintenance {
        stale, sr := scalar(store, "SELECT count(*) FROM monitor_instances WHERE freshness=3")
        if rc != sql.OK || sr != sql.OK || count != 1 || sql.get_autocommit(store.db) == 0 do panic("scan commit")
        buf: [96]byte
        if os.write_entire_file(fmt.bprintf(buf[:], "scanned-%d-%d", first.request.request_id, stale), nil) != nil do panic("scan marker")
    }
    if mixed || (os.exists("rotate") && first.request.operation == .Monitor_Maintenance) {
        stale, sr := scalar(store, "SELECT count(*) FROM monitor_instances WHERE freshness=3")
        graphs, gr := scalar(store, "SELECT count(*) FROM edges")
        if rc != sql.OK || sr != sql.OK || gr != sql.OK do panic("maintenance commit reading")
        buf: [128]byte
        if os.write_entire_file(fmt.bprintf(buf[:], "durable-%d-%d-%d-%d-%d-%d-%d", first.request.request_id,
            first.request.shard, count, rc, sql.get_autocommit(store.db), stale, graphs), nil) != nil {panic("commit marker")}
    }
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
    report.update(replays={}, negative={}, mutants={}, implementation_mutants={})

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

    report['search'] = bfs(runner, model, model.with_suffix('.cfg').read_text(), output, 'search')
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


def check_admission(work, output, report):
    runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'], cwd=work, text=True).strip()
    admission = work/'test/model_check/maintenance/spec/Admission.tla'
    common = 'SPECIFICATION Spec\nCHECK_DEADLOCK FALSE\nPROPERTY Progress\nCONSTANTS '
    config = common+'BytePressure = FALSE FrameReserve = FALSE RetryOnRelease = '
    report['stages']['Admission'] = bfs(runner, admission, config+'TRUE\nINVARIANT NoRefill\n', output, 'admission')
    report['saturation'] = bfs(runner, admission, config+'FALSE\n', output, 'saturation', 'Progress')
    config = common+'BytePressure = TRUE RetryOnRelease = TRUE FrameReserve = '
    report['stages']['Bytes'] = bfs(runner, admission, config+'FALSE\nINVARIANT NoRefill\n', output, 'bytes')
    report['byte_saturation'] = bfs(runner, admission, config+'TRUE\n', output, 'byte_saturation', 'Progress')
    for name in ('saturation', 'byte_saturation'):
        actions = json.loads((output/f'{name}.log.trace.json').read_text())['counterexample']['action']
        report[name]['actions'] = [[src[1]['used'], action['name'], dst[1]['used']] for src, action, dst in actions]
    # Sample the synchronous release *before* the retry, not just the combined
    # transition visible to the harness. Restore the fixture before the E2Es.
    worker, fixture = work/'worker_db.odin', work/'worker_db_test.odin'
    original, harness = worker.read_text(), fixture.read_text()
    release = 'db.release_completion(td.database.port, job)'
    mark = 'fmt.printfln("ADMISSION %d %s %d %d %d %d %d"'
    try:
        worker.write_text(mutate(original, dict(name='release_sample', old=release,
            new=release+'\n\tif retry do admission_sample("Release")')))
        fixture.write_text(mutate(harness, dict(name='worker_sample', old=mark,
            new='admission_sample(step.action)\n                '+mark))+'''
admission_sample :: proc(action: string) {
    s := &td.database
    p := s.port
    e := p.executor
    fmt.printfln("CREDIT %s %d %d %d %d %d %d %d %d %d %d %d %d", action, e.read_reserved_bytes,
        e.capacity, e.byte_budget, e.max_result_bytes, p.writer_in_flight, p.writer_charged_bytes,
        len(s.pending), int(s.monitor_retry), int(s.monitor_pending), s.monitor_budget,
        s.next_request, db.metrics_snapshot(p).counters[.Rejected_Worker])
}
''')
        replay_admission(work, output, report)
    finally:
        worker.write_text(original)
        fixture.write_text(harness)

    from maintenance_evidence import admission_rows, admission_wrapper
    matches = report['admission_matches'] = {}
    trace = admission.parent/'AdmissionTrace.tla'
    for stem, rows in admission_rows(output).items():
        for name, events in [(stem, rows), (stem+'_late', rows[:-1]+[rows[1]])]:
            cfg, wrapper = admission_wrapper(stem, events)
            trace.write_text(wrapper)
            (output/f'{name}.tla').write_text(wrapper)
            matches[name] = bfs(runner, trace, cfg, output, name, 'Missing' if name == stem else None)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    with campaign_report(ROOT, 'maintenance', parser.parse_args()) as (work, output, report):
        report['contracts'] = contracts(work, 'maintenance', None)
        report['stages'] = {}
        check_admission(work, output, report)
        instrument(work)
        instrument_load(work)
        instrument_mix(work)
        instrument_ledger(work)
        observe(work, output)
        report['maintenance_readings'] = 1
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
