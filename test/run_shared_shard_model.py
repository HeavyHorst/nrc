"""Replay live cross-workspace groups, partial rejections and crashes on one SQLite shard."""
import argparse
from functools import partial
import json
import os
from pathlib import Path
import subprocess

from campaign_report import campaign_report
from interval_replay import check_intervals
from model_hunts import bfs
from run_browser_recovery import ROOT, CFG, vector
from run_mutation_audit import mutate
from shared_load import instrument_load, check_load


SHARED_INTERVALS = r'''
Initial == [ids |-> <<0,0,0>>, original |-> <<0,0,0>>]
Apply(v,e) ==
    IF e[1]=4 THEN
        IF SubSeq(e,4,Len(e)) = (v.ids \o v.original) THEN {v} ELSE {}
    ELSE
        LET w == e[1]
            cid == e[4]
            fresh == v.ids[w]=0
            n == IF fresh THEN 1+Cardinality({i \in 1..3: v.ids[i]#0}) ELSE v.ids[w]
            reply == SubSeq(e,6,Len(e))
        IN IF e[5]=1 THEN
               IF fresh /\ reply = <<cid,1,3>> THEN {v} ELSE {}
           ELSE IF reply = <<cid,0,65535,1,2*n-1,1,2*n,3,n,5,n>> THEN
               IF fresh THEN {[v EXCEPT !.ids[w]=n, !.original[w]=cid]} ELSE {v}
           ELSE {}
Accept(v) == \A w \in 1..3: v.ids[w]>0 /\ v.original[w]>0
'''


def instrument(work):
    def replace(file, old, new):
        path = work / file
        path.write_text(mutate(path.read_text(), dict(name=file, old=old, new=new)))

    replace('message_handlers.odin', 'priority = true, shard_independent = true',
            'priority = false, shard_independent = false')
    replace('worker_db.odin', 'import "core:log"', 'import "core:log"\nimport "core:fmt"\nimport "core:os"')
    replace('worker_db.odin', 'owned_request.request_id = id',
            'owned_request.request_id = id\n    owned_request.probe_cid = correlation')
    submit = 'state.next_request = id\n\tstate.pending[id] = {'
    replace('worker_db.odin', submit, '''if request.opcode == .C_ApplyTransaction && os.exists("collect") {
        buf: [64]byte
        if os.write_entire_file(fmt.bprintf(buf[:], "queued-%d-%d-%d-%d", correlation, id, request.shard, state.port.writer_in_flight), nil) != nil do panic("queue")
        if os.write_entire_file(fmt.bprintf(buf[:], "admitted-%d", correlation), nil) != nil do panic("admit")
    }
    ''' + submit)
    executor = 'workspace_db/executor_linux.odin'
    replace(executor, 'import "core:os"', 'import "core:os"\nimport "core:fmt"')
    replace(executor, 'Request :: struct {', 'Request :: struct {\n    probe_cid: u32,')
    start = 'execute_group :: proc(store: ^Store, port: ^Worker_Lane, first: ^Completion) {'
    replace(executor, start, '''bundle_sample :: proc(store: ^Store, job: ^Completion, label: string) {
        r := job.request
        s, rc := prepare(store, `SELECT
            (SELECT count(*) FROM tasks WHERE workspace=?1),
            (SELECT count(*) FROM edges WHERE workspace=?1),
            (SELECT count(*) FROM history WHERE workspace=?1),
            (SELECT id FROM assets WHERE workspace=?1),
            (SELECT result FROM operation_receipts WHERE workspace=?1)`)
        if rc != sql.OK do panic("sample prepare")
        defer sql.finalize(s)
        if sql.bind_bytes(s, 1, transmute([]byte)r.workspace) != sql.OK || sql.step(s) != sql.ROW do panic("sample")
        rank, original: int
        asset, receipt := sql.column_bytes_view(s, 3), sql.column_bytes_view(s, 4)
        if len(asset) != 0 || len(receipt) != 0 {
            if len(asset) != 8 || len(receipt) != 52 || string(asset) != string(receipt[34:42]) do panic("receipt")
            rank = int(asset[7])
            original = int(receipt[6])*256 + int(receipt[7])
        }
        buf: [128]byte
        name := fmt.bprintf(buf[:], "%s-%d-%d-%d-%d-%d-%d-%d-%d-%d", label, r.probe_cid, r.request_id,
            job.result.command.count, sql.get_autocommit(store.db), sql.column_int64(s, 0), sql.column_int64(s, 1),
            sql.column_int64(s, 2), rank, original)
        if os.write_entire_file(name, nil) != nil do panic("sample marker")
    }
    bundle_hold :: proc(name: string) {
        for _ in 0..<30000 {
            if !os.exists(name) do return
            time.sleep(time.Millisecond)
        }
        panic("shared shard gate timed out")
    }
    ''' + start + '''
    bundle := first.request.opcode == .C_ApplyTransaction && first.request.operation_id[15] == 7
    if bundle do bundle_hold("collect")''')
    stage = 'execute_job(store, job, e.max_result_bytes, e.command_handler, grouped = true, execution_started = count == 1 ? started : 0)'
    replace(executor, stage, stage + '\n        if bundle do bundle_sample(store, job, "staged")')
    commit = 'if rc == sql.OK do rc = commit(store, first.request.shard, count)'
    replace(executor, commit, '''if bundle {
        if count != 3 || rc != sql.OK || sql.get_autocommit(store.db) != 0 do panic("split group")
        for member, i in jobs[:count] {
            if member.request.shard != 40 || member.request.opcode != .C_ApplyTransaction || member.result.status != sql.OK do panic("wrong group")
            name, data: [128]byte
            row := fmt.bprintf(data[:], "%s %d", member.request.workspace, member.result.command.count)
            if os.write_entire_file(fmt.bprintf(name[:], "member-%d", i), transmute([]byte)row) != nil do panic("member")
        }
        if os.exists("before") {
            if os.write_entire_file("at-before", nil) != nil do panic("before")
            bundle_hold("before")
        }
    }
    ''' + commit + '''
    if bundle && rc == sql.OK {
        for member in jobs[:count] do bundle_sample(store, member, "durable")
    }
    if bundle && os.exists("after") {
        if rc != sql.OK || sql.get_autocommit(store.db) == 0 do panic("commit")
        if os.write_entire_file("at-after", nil) != nil do panic("after")
        bundle_hold("after")
    }''')
    instrument_load(work)
    admit = 'if shared_load_active(request) do shared_load_mark("admit", request, port.writer_in_flight)'
    replace(executor, admit, '''if shared_load_active(request) {
        buf: [96]byte
        if os.write_entire_file(fmt.bprintf(buf[:], "charged-%d-%d-%d", request.operation_id[14],
            request.request_id, port.writer_in_flight), nil) != nil {panic("admit")}
    }
    ''' + admit)
    # Match each decoded ACK to the actual worker credit return, not the
    # order in which the harness happens to read different sockets.
    release = 'port.writer_in_flight -= 1'
    replace(executor, release, release + '''
            if shared_load_active(job.request) {
                buf: [96]byte
                if os.write_entire_file(fmt.bprintf(buf[:], "returned-%d-%d-%d", job.request.operation_id[14],
                    job.request.request_id, port.writer_in_flight), nil) != nil {panic("release")}
            }''')


def observe(work, output, pattern='^TestShared(Shard|Load)$'):
    subprocess.run(['go', 'test', '-count=1', '-run', pattern, '-v', '.'], cwd=work/'test/e2e',
                   env=dict(os.environ, NRC_SHARED_MODEL='1', NRC_OPERATION_TRACE_DIR=str(output)), check=True)


def check(work, output, report):
    runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'], cwd=work, text=True).strip()
    spec = work / 'test/model_check/shared_shard/spec'
    model = spec / 'Shared.tla'
    trace = spec / 'Trace.tla'
    report.update(replays={}, negative={}, mutants={}, implementation_mutants={}, stages={}, system_readings=1)

    def replay(name, rows, group='negative', module='Shared'):
        log = '<<' + ','.join(map(vector, rows)) + '>>'
        trace.write_text(rf'''---- MODULE Trace ----
EXTENDS {module}
VARIABLE cursor
Log == {log}
Start == Init /\ cursor=0
Match == /\ cursor<Len(Log) /\ {'Action' if module == 'Shared' else 'Step'}
         /\ s'.event=Log[cursor+1] /\ cursor'=cursor+1
ReplayStep == Match \/ UNCHANGED <<s,cursor>>
Missing == ~(Done /\ cursor=Len(Log))
====
''')
        (output / f'{name}.tla').write_text(trace.read_text())
        report[group][name] = bfs(runner, trace, 'INIT Start\nNEXT ReplayStep\nINVARIANT Missing\n',
                                  output, name, 'Missing' if group == 'replays' else None)
        if group == 'replays' and report[group][name]['witness_steps'] != len(rows):
            raise ValueError(f'incomplete replay: {name}')

    for case in range(1, 6):
        rows = json.loads((output / f'bundle{case}.json').read_text())
        if rows[0] != [0, case] or [r[1] for r in rows if r[0] == 1] != [101,102,103,203,202,201,302,301,303]:
            raise ValueError(f'wrong shared schedule {case}')
        replay(f'bundle{case}', rows, 'replays')
        if case <= 2:
            name = f'shared{case}'
            history = json.loads((output / f'{name}.json').read_text())
            # Each round logs the held snapshot, three replies and the released snapshot.
            if [r[0] for r in history] != [4, 1, 2, 3, 4] * 3 or [
                r[3:5] for r in history if r[0] != 4
            ] != [[100*k+w, int(case == 2 and k == 1 and w == 2)]
                  for k in range(1, 4) for w in range(1, 4)]:
                raise ValueError(f'wrong interval requests: {name}')
            # Only move A's invocation/return: C must now allocate before A.
            timing = [r.copy() for r in history]
            timing[1][1:3] = [history[3][2]+1, history[4][2]-1]
            retry = [r.copy() for r in history]
            retry[6][8:] = history[8][8:]  # A receives C's IDs on retry.
            receipt = [r.copy() for r in history]
            receipt[-1][6] = 301  # SQLite overwrote A's original correlation.
            check_intervals(runner, spec, output, report, name, history, SHARED_INTERVALS,
                            dict(timing=timing, retry=retry, receipt=receipt))
        i = rows.index([9, 1])
        replay(f'early{case}', rows[:i] + [[8, 1, 1, 1]] + rows[i:])
        replay(f'truncated{case}', rows[:-1])
        if case == 1:
            i = rows.index([8, 3, 3, 3])
            replay('foreign', rows[:i] + [[8, 2, 3, 3]] + rows[i+1:])
            replay('suffix', rows + [rows[i]])
            changed = json.loads((output / 'mutant/bundle1.json').read_text())
            if changed != rows[:i] + rows[i+1:]:
                raise ValueError('expected exactly one missing edge broadcast')
            replay('suppressed', changed, 'implementation_mutants')
        elif case == 2:
            i = rows.index([4, 1, 0, 2])
            replay('leaked', rows[:i] + [[4, 1, 2, 3]] + rows[i+1:])
        else:
            i = rows.index([5]) + 1
            replay(f'partial{case}', rows[:i] + [[4, 1, 0, 0]] + rows[i+1:])

    report['search'] = bfs(runner, model, CFG+'INVARIANTS Isolation Rollback Atomic Stable Once\n', output, 'search')
    original = model.read_text()
    for name, inv, old, new in [
        ('alias', 'Isolation', 'Rank(s.staged)', '1'),
        ('retain', 'Rollback', '~Reject(w) /\\ s.db[w]=0', 's.db[w]=0'),
        ('premature', 'Atomic', 'IF After THEN Commit(held) ELSE held', 'Commit(held)'),
        ('changed', 'Stable', 'ELSE Success(s.db[w])',
         'ELSE Success(IF w \\in s.fresh THEN s.db[w] ELSE s.db[w]+1)'),
        ('rebroadcast', 'Once', '!.fresh=IF write', '!.fresh=IF ~Reject(w)'),
    ]:
        model.write_text(mutate(original, dict(name=name, old=old, new=new)))
        report['mutants'][name] = bfs(runner, model, CFG+'INVARIANT '+inv+'\n', output, name, inv)
    model.write_text(original)
    check_load(runner, spec, output, report, partial(replay, module='Load'))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    with campaign_report(ROOT, 'shared-shard', parser.parse_args()) as (work, output, report):
        instrument(work)
        observe(work, output)
        handler = work / 'sqlite_task_commands.odin'
        anchor = 'conv := get_conversation(get_workspace(job.request.workspace), frame.scope)'
        handler.write_text(mutate(handler.read_text(), dict(name='suppressed', old=anchor,
            new='if correlation == 103 && pr.get_opcode(frame.payload) == .S_EdgeCreated do continue\n            ' + anchor)))
        observe(work, output / 'mutant', '^TestSharedShard$/^1$')
        check(work, output, report)
        report['status'] = 'passed'


if __name__ == '__main__':
    main()
