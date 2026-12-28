"""Match real monitoring histories before exploring incident and delivery ordering."""
import argparse
import json
import os
from pathlib import Path
import subprocess

import monitor_evidence
from campaign_report import campaign_report, pinned_hegel
from interval_replay import check_intervals, recheck_intervals
from model_hunts import bfs
from run_browser_recovery import CFG, ROOT, vector
from run_mutation_audit import mutate
from storage_evidence import match


def instrument_lanes(work):
    # Only test fixtures in the frozen checkout. Keep their original vectors
    # intact for the existing wire replays and their mutation controls.
    probe = work/'test/model_check/monitoring/probe.odin'
    (work/'monitor_probe_test.odin').write_text(probe.read_text())
    lease = work/'sqlite_monitoring_test.odin'
    overflow = work/'sqlite_monitoring_overflow_test.odin'
    for path, old, new in [
        (lease, 'events: [len(calls)][7]i64', 'samples: [len(calls)]Monitor_Lane_Sample\n\t\tevents: [len(calls)][7]i64'),
        (lease, 'events[i] = {call.subject', 'samples[i] = monitor_lane_sample(&store, "ops")\n\t\t\tevents[i] = {call.subject'),
        (lease, 'data, err := json.marshal(events)', '''lane, lane_err := json.marshal(samples)
            if !testing.expect(t, lane_err == nil) do return
            testing.expect_value(t, os.write_entire_file(fmt.aprintf("%s/lease%d.disk.json", out, order), lane), nil)
            data, err := json.marshal(events)'''),
        (overflow, 'Trace :: [dynamic][6]i64', 'Trace :: struct {events: [dynamic][6]i64, samples: [dynamic]Monitor_Lane_Sample}'),
        (overflow, 'append(trace, [6]i64{0,', 'append(&trace.samples, monitor_lane_sample(store, "ops-v1"))\n\t\tappend(&trace.events, [6]i64{0,'),
        (overflow, 'append(trace, [6]i64{i64(request.action), i64(status)', '''append(&trace.samples, monitor_lane_sample(store, "ops-v1", request))
            append(&trace.events, [6]i64{i64(request.action), i64(status)'''),
        (overflow, 'append(trace, [6]i64{i64(request.action), i64(reply.state)', '''append(&trace.samples, monitor_lane_sample(store, "ops-v1", request, reply.id, reply.sync_version, reply.incident_ids, reply.routes))
        append(&trace.events, [6]i64{i64(request.action), i64(reply.state)'''),
        (overflow, 'body, json_err := json.marshal(trace[:])', '''lane, lane_err := json.marshal(trace.samples[:])
        if !testing.expect(t, lane_err == nil) do return
        testing.expect_value(t, os.write_entire_file(fmt.aprintf("%s/overflow1.disk.json", trace_dir), lane), nil)
        body, json_err := json.marshal(trace.events[:])'''),
    ]:
        path.write_text(mutate(path.read_text(), dict(name=path.name, old=old, new=new)))


def instrument_servers(work):
    race = work/'test/e2e/monitor_race_test.go'
    commit = work/'test/e2e/monitor_commit_test.go'
    restart = 'server = startServerInWorkDirWithEnv(t, dir, map[string]string{"NRC_THREAD_COUNT": "1"})\n\t\t\tc = connect()'
    for path, old, new in [
        (race, 'record := func(row ...int) { rows = append(rows, row) }', '''var samples [][]int64
            var deaths [][]int
            record := func(row ...int) {
                samples = append(samples, monitorRaceDisk(t, dir, server.cmd.Process.Pid))
                rows = append(rows, row)
            }'''),
        (race, 'server.killAndWait(t)', 'deaths = append(deaths, monitorDeath(t, server))'),
        (race, 'data, err := json.Marshal(rows)', '''monitorSave(t, out, fmt.Sprintf("race%d", n), map[string]any{
                "samples": samples, "deaths": deaths, "monitor": id, "instance": instance, "revisions": []int64{original,current}})
            data, err := json.Marshal(rows)'''),
        (commit, 'waitForCommitBoundary(t, reached, phase)\n\t\t\tserver.killAndWait(t)', '''waitForCommitBoundary(t, reached, phase)
            marker, err := os.ReadFile(reached)
            if err != nil { t.Fatal(err) }
            death := monitorDeath(t, server)'''),
        (commit, restart, ''),
        (commit, 'snapshot := func(want int)', 'snapshot := func(path string, want int)'),
        (commit, 'before, original := snapshot(i)', '''crashed, cut := snapshot(monitorCrashCopy(t, path), i)
            '''+restart+'''
            before, original := snapshot(path, i)
            if cut != original { t.Fatal("restart changed crash rows") }'''),
        (commit, 'after, final := snapshot(1)', '''retried, effect := snapshot(path, 1)
            after, final := snapshot(path, 1)
            if effect != final { t.Fatal("retry rows changed before verify") }
            monitorSave(t, out, fmt.Sprintf("commit%d", i+1), map[string]any{
                "marker": string(marker), "death": death, "pid": server.cmd.Process.Pid,
                "request": []uint64{run.MonitorID, run.Sequence, uint64(run.CorrelationID)},
                "ack": []uint64{ack.MonitorID, ack.Sequence, uint64(ack.CorrelationID)},
                "rows": [][]int{crashed, before, retried, after}})'''),
    ]:
        path.write_text(mutate(path.read_text(), dict(name=path.name, old=old, new=new)))


def monitor_trace(data):
    return rf'''---- MODULE MonitorTrace ----
EXTENDS Monitor
VARIABLE cursor
Log == <<{data}>>
Start == Init /\ cursor=0
Disk == <<s.seq,s.obs,s.failures,s.missing,s.episode,s.retired,s.first,s.ack,
          IF s.leased THEN 1 ELSE 0,s.settled,Len(s.queue)>> \o s.queue
Step == \/ /\ cursor<Len(Log) /\ Action /\ cursor'=cursor+1
           /\ s'.event=Log[cursor+1][1] /\ Disk'=Log[cursor+1][2]
        \/ UNCHANGED <<s,cursor>>
Missing == ~(Done /\ cursor=Len(Log))
====
'''


INCIDENT = r'''
\* Sequence, measurement, failure streak, incident open, last applied revision.
Apply(v,e) ==
    IF e[4]=16 THEN IF SubSeq(e,5,Len(e))=SubSeq(v,1,4) THEN {v} ELSE {}
    ELSE LET seq == e[5]
             rev == e[6]
             value == e[7]
             fresh == rev=2 /\ seq=v[1]+1
             duplicate == rev=2 /\ seq=v[1] /\ value=v[2] /\ rev=v[5]
             count == IF rev=v[5] THEN v[3]+1 ELSE 1
             result == IF fresh THEN 1 ELSE IF duplicate THEN 2 ELSE 0
         IN IF result#e[8] THEN {}
            ELSE IF fresh THEN {<<seq,value,count,IF count>=2 THEN 1 ELSE v[4],rev>>}
            ELSE {v}
Accept(v) == v[1]=3 /\ v[5]=2
'''


def incident_inputs(output):
    # Ordered setup: in 3 the old evaluator committed sequence 2 before
    # the edit. In 4 the edit won, leaving either sequence-1 measurement.
    for n in (3, 4):
        name = f'incident{n}'
        rows = json.loads((output / f'{name}.json').read_text())
        setup = json.loads((output / f'race{n}.json').read_text())
        initial = [2, 3, 2, 0, 1] if n == 3 else [1, setup[2][2], 1, 0, 1]
        if (initial[1] not in ({3} if n == 3 else {1, 4}) or setup[-5] != [2, *initial[:4]]
                or [len(r) for r in rows] != [8]*5 or [r[0] for r in rows] != [1, 2, 1, 2, 3]
                or [r[3:7] for r in rows[:4]] != [[11, 2, 1, 3], [12, 2, 2, 4], [14, 3, 2, 5], [15, 3, 2, 5]]
                or rows[4][3] != 16 or setup[-1] != [2, *rows[4][4:]]
                or any(setup[i] != [1, rows[j][7], rows[j+1][7]] for i, j in ((-4, 0), (-2, 2)))
                or any(max(a[1], b[1]) >= min(a[2], b[2]) for a, b in (rows[:2], rows[2:4]))
                or min(r[1] for r in rows[2:4]) < max(r[2] for r in rows[:2])
                or rows[4][1] < max(r[2] for r in rows[:4])):
            raise ValueError(f'{name}: inconsistent incident requests or observations')
        bad = {k: [r.copy() for r in rows] for k in ('response', 'final', 'timing')}
        bad['response'][0][7] = 2  # stale revision replayed
        bad['final'][4][7] ^= 1
        # Make the replay finish before the first application starts.
        winner = 2 if rows[2][7] == 1 else 3
        bad['timing'][winner][1:3] = [rows[5-winner][2], rows[4][1]]
        yield name, rows, 'Initial == '+vector(initial)+'\n'+INCIDENT, bad, initial


def recheck(output, intervals):
    for name, rows, model, bad, initial in incident_inputs(output):
        evidence = intervals[name]
        states = [initial]
        for index in evidence['order']:
            row = rows[index-1]
            state = states[-1]
            if row[3] == 16:
                if row[4:] != state[:4]:
                    raise ValueError(f'{name}: wrong final incident status')
            else:
                seq, rev, value, reply = row[4:]
                if rev == 2 and seq == state[0]+1:
                    count = state[2]+1 if state[4] == rev else 1
                    state = [seq, value, count, int(count >= 2 or state[3]), rev]
                    expected = 1
                else:
                    expected = 2 if rev == 2 == state[4] and state[:2] == [seq, value] else 0
                if reply != expected:
                    raise ValueError(f'{name}: wrong run result')
            states.append(state)
        recheck_intervals(output, 'monitoring/spec', name, rows, model, bad, evidence, states)


def observe(work, output, pattern):
    subprocess.run(['go', 'test', '-count=1', '-run', pattern, '-v', '.'],
                   cwd=work / 'test/e2e', check=True,
                   env=dict(os.environ, NRC_MONITOR_TRACE=str(output)))


STAGES = {
    'Lease': (2, 'live == at<s.until', 'live == at<=s.until'),
    'Overflow': (1, 'left == IF current THEN 0 ELSE s.lost', 'left == 0'),
    'Race': (4, 'IF exact THEN 2 ELSE 0', 'IF exact THEN 1 ELSE 0'),
    'Commit': (2, 'IF replay=1 THEN s.rows ELSE Applied', 'IF replay=1 THEN <<1,1,1,1,2,1>> ELSE Applied'),
}


def wire_trace(events, module='Monitor'):
    log = '<<' + ','.join(map(vector, events)) + '>>'
    schedule = r'''/\ (Close => IF s.scenario \in {1,3} THEN s.ack=1 /\ s.dispatch="wrong"
                         ELSE s.ack=0 /\ s.settled=1)
            /\ (Wrong => s.pc=(IF s.scenario \in {1,3} THEN "restart" ELSE "race"))''' if module == 'Monitor' else 'TRUE'
    return rf'''---- MODULE Trace ----
EXTENDS {module}
VARIABLE cursor
Log == {log}
Start == Init /\ cursor=0
Schedule == {schedule}
Match == /\ cursor<Len(Log) /\ Action /\ Schedule /\ s'.event=Log[cursor+1] /\ cursor'=cursor+1
Step == Match \/ UNCHANGED <<s,cursor>>
Missing == ~(Done /\ cursor=Len(Log))
====
'''


def wire_cases(output):
    histories = {}
    for n in range(1, 5):
        events = json.loads((output / f'monitor{n}.json').read_text())
        if events[0] != [0, n] or events.count([7]) != 2:
            raise ValueError(f'incomplete monitor scenario {n}')
        histories[n] = events
        yield 'replays', f'monitor{n}', wire_trace(events)

    # Match each concrete execution before exploring alternative orderings.
    observed = {}
    for stage, (count, _, _) in STAGES.items():
        for n in range(1, count+1):
            name = stage.lower() + str(n)
            rows = json.loads((output / f'{name}.json').read_text())
            if stage == 'Lease':
                if [r[:3] for r in rows[3:5]] != ([[1,2,1],[2,1,0]] if n == 1 else [[2,1,0],[1,2,1]]):
                    raise ValueError(f'wrong expiry order: {name}')
            elif stage != 'Overflow' and rows[0] != [0,n]:
                raise ValueError(f'wrong scenario: {name}')
            observed[name] = rows
            yield 'replays', name, wire_trace(rows, 'Monitor'+stage)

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
        yield 'negative', name+'_bad', wire_trace(rows, 'Monitor'+stage)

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
        yield 'negative', name, wire_trace(rows)
    yield 'negative', 'truncated', wire_trace(histories[3][:-1])
    yield 'negative', 'suffix', wire_trace(histories[1] + [[7]])


def receipt_trace(output):
    expected = json.loads((output / 'monitor1.json').read_text())
    expected[expected.index([1, 5, 1, 1, 2])] = [1, 5, 1, 1, 1]
    rows = json.loads((output / 'server/monitor1.json').read_text())
    if rows != expected:
        raise ValueError('expected only the replay flag to change')
    return wire_trace(rows)


def model_edits(source):
    for name, inv, old, new in [
        ('premature', 'Threshold', 'count=2 /\\ ~Open', 'count=1 /\\ ~Open'),
        ('lost', 'Accounting', 'Append(@,2+2*s.ack)', '@'),
        ('duplicate', 'Accounting', '!.queue=Tail(@)', '!.queue=@'),
        ('wrong_end', 'FIFO', '!.queue=Tail(@)', '!.queue=SubSeq(@,1,Len(@)-1)'),
        ('re_retire', 'Removed', 'Move("active",<<5,1>>)', '[Move("active",<<5,1>>) EXCEPT !.retired=1]'),
    ]:
        yield name, inv, mutate(source, dict(name=name, old=old, new=new))


def stage_edit(stage, source):
    _, old, new = STAGES[stage]
    return mutate(source, dict(name=stage, old=old, new=new))


def audit_controls(child, dest):
    """Check the inputs to each run independently of the archived TLC receipts."""
    def exact(filename, expected):
        path = dest/filename
        if not path.is_file() or path.read_bytes() != expected.encode():
            raise ValueError(f'{filename}: missing or different monitoring source')

    names = dict(replays=set(), negative={'receipt'})
    for group, name, text in wire_cases(dest):
        names[group].add(name)
        exact(name+'.tla', text)
    exact('receipt.tla', receipt_trace(dest))
    if any(child[group].keys() != expected for group, expected in names.items()):
        raise ValueError('wrong monitoring wire inventory')

    spec = ROOT/'test/model_check/monitoring/spec'
    source = (spec/'Monitor.tla').read_text()
    for stem in ('search', 'NoEarly', 'NoLate'):
        exact(stem+'.checked.tla', source)
    for name, _, edited in model_edits(source):
        exact(name+'.checked.tla', edited)
    for stage in STAGES:
        source = (spec/f'Monitor{stage}.tla').read_text()
        exact(stage+'_search.checked.tla', source)
        exact(stage+'_hunt.checked.tla', source)
        if stage == 'Race':
            exact('RunFirst.checked.tla', source)
        exact(stage+'_fault.checked.tla', stage_edit(stage, source))


def check(work, output, report):
    runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'], cwd=work, text=True).strip()
    spec = work / 'test/model_check/monitoring/spec'
    model = spec / 'Monitor.tla'
    trace = spec / 'Trace.tla'
    report.update(replays={}, negative={}, hunts={}, mutants={})
    for name, rows, reference, bad, _ in incident_inputs(output):
        check_intervals(runner, spec, output, report, name, rows, reference, bad)

    def replay(group, name, text):
        trace.write_text(text)
        (output / f'{name}.tla').write_text(text)
        report[group][name] = bfs(runner, trace, 'INIT Start\nNEXT Step\nINVARIANT Missing\n', output,
                                  name, 'Missing' if group == 'replays' else None)

    for case in wire_cases(output):
        replay(*case)
    match('monitoring', runner, spec, output, report, monitor_trace)
    monitor_evidence.match(runner, spec, output, report)
    monitor_evidence.readings(report, output)

    report['search'] = bfs(runner, model, CFG+'INVARIANTS Accounting FIFO Threshold Removed Lease\n', output, 'search')
    for inv in ('NoEarly', 'NoLate'):
        report['hunts'][inv] = bfs(runner, model, CFG+'INVARIANT '+inv+'\n', output, inv, inv)
    source = model.read_text()
    for name, inv, edited in model_edits(source):
        model.write_text(edited)
        report['mutants'][name] = bfs(runner, model, CFG+'INVARIANT '+inv+'\n', output, name, inv)
    model.write_text(source)

    report['stages'] = {}
    for stage in STAGES:
        path = spec / f'Monitor{stage}.tla'
        report['stages'][stage] = bfs(runner, path, CFG+'INVARIANT Safety\n', output, stage+'_search')
        report['hunts'][stage] = bfs(runner, path, CFG+'INVARIANT Hunt\n', output, stage+'_hunt', 'Hunt')
        if stage == 'Race':
            report['hunts']['RunFirst'] = bfs(runner, path, CFG+'INVARIANT RunFirst\n', output, 'RunFirst', 'RunFirst')
        source = path.read_text()
        path.write_text(stage_edit(stage, source))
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
    replay('negative', 'receipt', receipt_trace(output))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    with campaign_report(ROOT, 'monitoring', parser.parse_args()) as (work, output, report):
        instrument_lanes(work)
        subprocess.run(['./test/run_odin_tests.sh', '.', '-define:ODIN_TEST_LOG_LEVEL=error',
                        '-define:ODIN_TEST_NAMES=main.test_monitor_lease_boundary,main.test_sqlite_monitor_overflow_and_resync'],
                       cwd=work, check=True, env=dict(os.environ, NRC_MONITOR_TRACE=str(output),
                                                     HEGEL_LIBHEGEL_PATH=pinned_hegel(ROOT, work)))
        instrument_servers(work)
        observe(work, output, '^TestMonitor(ingModel|Race|Commit)$')
        check(work, output, report)
        report['status'] = 'passed'
