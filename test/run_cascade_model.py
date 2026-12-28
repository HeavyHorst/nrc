"""Replay recursive task deletes, interrupted broadcasts and atomic batches."""
import argparse
from contextlib import chdir, closing
import json
from pathlib import Path
import sqlite3
import subprocess
import tempfile

from browser_fixture import local_server
from campaign_report import campaign_report
from interval_replay import check_intervals, recheck_intervals
from model_hunts import bfs
from run_browser_recovery import CFG, ROOT, vector
from run_graph_model import gate_race
from run_mutation_audit import mutate


def instrument(work):
    path = work / 'sqlite_transactions.odin'
    anchor = 'if rc := sqlite_delete_record(store, &deletion, output, transaction_batch = true); rc != sql.OK do return rc'
    path.write_text(mutate(path.read_text(), dict(name='after cascade', old=anchor, new=anchor + '''
        if request.workspace == "cascade-base-rollback-0" {
            fmt.eprintln("cascade: reject after sqlite_delete_record")
            return sql.CONSTRAINT
        }''')).replace('import "core:c"', 'import "core:c"\nimport "core:fmt"'))

    # The two edge frames are staged separately, but SQLite removes both
    # rows in one statement. Observe the growing notification queue rather
    # than claiming a per-edge SQL delete. Only the CLI batches have one
    # transaction spanning the entire modeled plan.
    for file, anchors in {
        'sqlite_transactions.odin': [
            'if rc := sqlite_emit_task_updated(output, n^, 0, unblocked[i] ? .Subscribers : .Other_Subscribers); rc != sql.OK do return rc'],
        'sqlite_asset_delete.odin': [
            'if pr.serializeEdgeDeletedMessage(msg, buf) != len(buf) do return sql.CONSTRAINT',
            'if frame_rc != sql.OK do return frame_rc\n\t\tif pr.serializeAssetDeletedMessage(msg, buf) != len(buf) do return sql.CONSTRAINT',
            'if pr.serializeTaskDeleted(msg, buf) != len(buf) do return sql.CONSTRAINT'],
    }.items():
        path = work/file
        source = path.read_text()
        for anchor in anchors:
            probe = 'db.cascade_stage(store, request.workspace, output)'
            if file == 'sqlite_asset_delete.odin':
                probe = 'if transaction_batch do '+probe
            source = mutate(source, dict(name='stage frame', old=anchor, new=anchor+'\n'+probe))
        path.write_text(source)
    path = work/'workspace_db/executor_linux.odin'
    anchor = 'if rc == sql.OK do rc = commit(store, first.request.shard, count)'
    source = mutate(path.read_text(), dict(name='published batch', old=anchor, new=anchor+'''
    if rc == sql.OK {
        for completed in jobs[:count] {
            if completed.request.opcode == .C_ApplyTransaction && completed.result.status == sql.OK {
                cascade_publish(store, completed.request.workspace, &completed.result.command)
            }
        }
    }'''))
    path.write_text(source.replace('import "core:c"', 'import "core:c"\nimport "core:encoding/endian"\nimport "core:fmt"')+r'''
cascade_stage :: proc(store: ^Store, workspace: string, output: ^Command_Output) {
    frame := output.frames[output.count-1]
    op, _ := endian.get_u16(frame.payload, .Big)
    offset := op == 131 || op == 132 ? 2 : 10
    id, _ := endian.get_u64(frame.payload[offset:], .Big)
    fmt.eprintln("cascade-site", workspace, "stage", sql.get_autocommit(store.db), output.count, op, id, int(frame.audience))
}

cascade_publish :: proc(store: ^Store, workspace: string, output: ^Command_Output) {
    s: ^sql.Statement
    query: cstring = `SELECT (SELECT count(*) FROM tasks WHERE workspace=?1),
      (SELECT count(*) FROM tasks WHERE workspace=?1 AND CAST(title AS TEXT)='Changed'),
      (SELECT count(*) FROM assets WHERE workspace=?1), (SELECT count(*) FROM edges WHERE workspace=?1)`
    rc := sql.prepare_v2(store.db, query, -1, &s, nil); assert(rc == sql.OK)
    defer sql.finalize(s)
    rc = sql.bind_bytes(s, 1, transmute([]byte)workspace); assert(rc == sql.OK)
    rc = sql.step(s); assert(rc == sql.ROW)
    broadcasts := 0
    for frame in output.frames[:output.count] {
        if frame.audience == .Other_Subscribers do broadcasts += 1
    }
    fmt.eprintln("cascade-site", workspace, "publish", sql.get_autocommit(store.db), output.count, broadcasts,
                 sql.column_int64(s,0), sql.column_int64(s,1), sql.column_int64(s,2), sql.column_int64(s,3))
}
''')


def batch_samples(output, rows):
    samples = {r['workspace']: [] for r in rows if r['mode'] in ('commit', 'rollback')}
    for line in (output/'fixture.log').read_text().splitlines():
        if line.startswith('cascade-site '):
            _, workspace, site, *values = line.split()
            samples[workspace].append([site, *map(int, values)])
    return samples


def persisted(tmp, rows):
    workspaces = {r['workspace'].encode(): r for r in rows}
    for path in Path(tmp).rglob('workspace.sqlite3'):
        with closing(sqlite3.connect(path.as_uri() + '?mode=ro', uri=True)) as db:
            for key, in db.execute('SELECT DISTINCT workspace FROM history'):
                row = workspaces.pop(key)
                def query(fields, table):
                    return db.execute(f'SELECT {fields} FROM {table} WHERE workspace=? ORDER BY id', (key,))
                row['tasks'] = [[int.from_bytes(i,'big'),title.decode()] for i,title in query('id,title','tasks')]
                row['assets'] = [[int.from_bytes(i,'big'),kind,pt,int.from_bytes(pid,'big'),preview.decode()]
                                 for i,kind,pt,pid,preview in query('id,asset_type,parent_type,parent_id,preview','assets')]
                row['edges'] = [[int.from_bytes(i,'big'),st,int.from_bytes(src,'big'),tt,int.from_bytes(dst,'big'),rel]
                                for i,st,src,tt,dst,rel in query('id,source_type,source_id,target_type,target_id,relation','edges')]
                row['history'] = [[h['entityType'],h['entityId'],h['action'],h['actorName']]
                                  for body, in query('body','history') for h in [json.loads(body)]]
    if workspaces:
        raise ValueError(workspaces.keys())


def observations(row, samples=None):
    mode = row['mode']
    tx = {'commit': 1, 'rollback': 2}.get(mode, 0)
    root, control, peer, parent, direct, child, deep, doc = row['ids']
    extra = row.get('extra')
    sent = row.get('sent', [])
    if mode in ('late', 'after', 'split', 'race', 'pipeline'):
        if len(set(sent)) != 2 or not all(sent):
            raise ValueError(sent)
    k = sum(h[2] == 'updated' and h[0] == 'asset' for h in row['history']) + int(bool(extra))
    allowed = {'late': [2], 'split': [1], 'race': [0, 1, 2], 'pipeline': [0, 1, 2]}
    if k not in allowed.get(mode, [0]) or bool(extra) != (k == 2):
        raise ValueError((mode, k, extra))
    expected = []
    for i, cid in enumerate(sent):
        reason = ('Asset not found', 'Asset parent not found')[i]
        if mode == 'late':
            reason = 'Asset no longer exists'
        expected.append([cid, 1] if i < k and mode != 'late' else [cid, 0, reason])
    if row['replies'] != expected or (mode == 'late' and row['late'] != [[c, 0, 0, 0] for c in sent]):
        raise ValueError((row['replies'], expected))
    if not tx and not row['deleteCid']:
        raise ValueError('missing delete acknowledgment')

    seed = ['task','task','asset','asset','edge','asset','edge','asset']
    history = [[kind, str(i), 'created', 'writer1'] for kind, i in zip(seed, row['ids'], strict=True)]
    history += [['asset', str(parent), 'updated', 'writer1'], ['asset', str(extra), 'created', 'writer1']][:k]
    actor = 'customer-preview' if tx else 'writer2'
    if tx == 1:
        history.append(['task', str(control), 'updated', actor])
    if tx != 2:
        history += [['edge', str(i), 'deleted', actor] for i in (direct, deep)]
        history += [['asset', str(i), 'deleted', actor] for i in (extra, doc, child, parent) if i]
        history.append(['task', str(root), 'deleted', actor])
    if history != row['history']:
        raise ValueError((row['history'], history))
    tasks = [[control, 'Changed' if tx == 1 else 'Original']]
    assets = [[peer, 5, 0, 0, '{"title":"Peer"}']]
    edges = []
    if tx == 2:
        tasks.insert(0, [root, 'Root'])
        assets += [[parent,1,1,root,'Parent'], [child,1,2,parent,'Child'], [doc,2,2,child,'Document']]
        edges = [[direct,2,root,1,peer,2], [deep,1,peer,1,child,2]]
    if (tasks, assets, edges) != (row['tasks'], row['assets'], row['edges']):
        raise ValueError(row['workspace'])
    db = [len(row['tasks'])-1, int(row['tasks'][-1][1] == 'Changed'), len(row['assets']), len(row['edges'])]
    keys = [(141,parent), (140,extra), (131,control), (151,direct), (151,deep),
            (142,extra), (142,doc), (142,child), (142,parent), (132,root)]
    batch = []
    if tx:
        *stages, publish = samples[row['workspace']]
        for index, (site, autocommit, count, op, key, audience) in enumerate(stages, 1):
            if (site, autocommit, count, audience) != ('stage', 0, index, 2):
                raise ValueError('wrong cascade stage or audience')
            batch.append([14, keys.index((op, key))+1, count])
        site, autocommit, count, broadcasts, tasks, changed, assets, edges = publish
        if ((site, autocommit, count) != ('publish', 1, broadcasts+1)
                or row['batch']['committed'] is not (tx == 1)):
            raise ValueError('wrong cascade publication')
        batch.append([15, broadcasts, tasks-1, changed, assets, edges])
    for who, name in enumerate(('a','b'), 1):
        client = row[name]
        events = [[tx, k, who, int(mode == 'late' and who == 1)], *batch]
        for f in client['frames']:
            event = keys.index((f['op'], f['id'])) + 1
            cid = sent[event-1] if who == 1 and event <= 2 else 0
            if who == 2 and event == 10 and not tx:
                cid = row['deleteCid']
            if f['cid'] != cid:
                raise ValueError(f)
            events.append([event, *f['state'], *f['before']])
        if who == 1 and (row['cut'] or tx == 2):
            if len(client['frames']) != row['cut'] or row['socket'] != [3, False]:
                raise ValueError('unexpected delivery across disconnect')
            events += [[11, *row['offline'], *row['closing']], [12, *row['initial']], [13, *row['reloaded']]]
        yield events + [[*client['state'], *db]]


def race_intervals(row):
    spans = row['intervals']
    if ([s[0] for s in spans] != [1,2,1,1,2]
            or max(s[1] for s in spans[:2]) >= min(s[2] for s in spans[:2])
            or max(s[2] for s in spans[:3]) >= min(s[1] for s in spans[3:])):
        raise ValueError('cascade race barriers')
    edit, create = row['replies']
    rows = [spans[0]+[1,edit[1]], spans[1]+[2,int(bool(row['deleteCid']))], spans[2]+[3,create[1]]]
    rows.extend(s+[0,*read] for s,read in zip(spans[3:],row['reads'],strict=True))
    # Seed: task, control, peer, comment, two links, child and document.
    # Deleting the task removes six records plus any newly added grandchild.
    db = [len(row[k]) for k in ('tasks','assets','edges','history')]
    model = r'''
Initial == [live |-> 1, edited |-> 0, extra |-> 0, history |-> 8]
View(v) == LET x == v.live IN <<x,x,x,x,x,1,1,0,x,x,x,x,x,x,x,v.edited,v.extra>>
Apply(v,e) ==
    CASE e[4]=0 -> IF SubSeq(e,5,Len(e))=View(v) THEN {v} ELSE {}
      [] e[4]=2 -> IF e[5]#1 \/ v.live=0 THEN {}
                   ELSE {[live |-> 0, edited |-> 0, extra |-> 0, history |-> v.history+6+v.extra]}
      [] e[4] \in {1,3} -> IF e[5]#v.live THEN {} ELSE IF v.live=0 THEN {v}
                           ELSE IF e[4]=1 THEN {[v EXCEPT !.edited=1, !.history=@+1]}
                           ELSE {[v EXCEPT !.extra=1, !.history=@+1]}
''' + rf'''Accept(v) == <<1+v.live,1+3*v.live+v.extra,2*v.live,v.history>> = {vector(db)}
'''
    bad = {name:[r.copy() for r in rows] for name in ('reply','state','time')}
    bad['reply'][2][-1] ^= 1
    bad['state'][-1][4+14] ^= 1  # stale nested document
    winner = 0 if edit[1] else 1
    bad['time'][1-winner][1:3] = [0, rows[winner][1]]
    return rows, model, bad


def recheck(output, intervals):
    raw, = (r for r in json.loads((output/'traces.json').read_text()) if r['mode'] == 'race')
    race, = (r for r in json.loads((output/'observed.json').read_text()) if r['mode'] == 'race')
    if (race != dict(raw, **{k:race[k] for k in ('tasks','assets','edges','history')})
            or raw['workspace'] != 'cascade-base-race-0'):
        raise ValueError('cascade race trace changed')
    list(observations(race))  # Revalidate IDs, callbacks and the full SQLite event sequence.
    evidence = intervals['cascadeRace']
    calls, model, bad = race_intervals(race)
    states = [dict(live=1, edited=0, extra=0, history=8)]
    for index in evidence['order']:
        _, _, _, op, *result = calls[index-1]
        state = states[-1].copy()
        if op == 0:
            if result != [0,0,0,0,0,1,1,0,0,0,0,0,0,0,0,0,0]:
                raise ValueError('stale cascade read after deletion')
        elif result != [state['live']]:
            raise ValueError('unexpected cascade reply')
        elif op == 2:
            state['history'] += 6 + state['extra']
            state.update(live=0, edited=0, extra=0)
        elif state['live']:
            state['edited' if op == 1 else 'extra'] = 1
            state['history'] += 1
        states.append(state)
    if len(race['history']) != states[-1]['history']:
        raise ValueError('cascade storage mismatch')
    recheck_intervals(output, 'multi_client/spec', 'cascadeRace', calls, model, bad, evidence, states)


def controls(logs):
    for name, case, step, col in [('adjacency',0,1,9), ('offline',0,2,15), ('ready',0,3,5),
                                  ('document',0,4,15), ('order',10,3,0), ('late',12,-2,17),
                                  ('commit',20,9,8), ('rollback',22,-1,17), ('peer',23,-1,5),
                                  ('stage_queue',20,2,2), ('publish_queue',22,8,1),
                                  ('deliver_before',0,1,21), ('close_before',0,2,18)]:
        wrong = [v.copy() for v in logs[case]]
        wrong[step][col] ^= 1
        yield name, wrong


def check(runner, spec, output, rows, report):
    schedules = [('delete', i) for i in [1,2,3,4,5,0]]
    schedules += [(m,0) for m in ('late','after','split','race','commit','rollback')]
    schedules += [('commit',1), ('pipeline',0)]
    if [(r['mode'], r['cut']) for r in rows] != schedules:
        raise ValueError('missing cascade schedule')
    samples = batch_samples(output, rows)
    logs = [log for row in rows for log in observations(row, samples)]
    race, = (row for row in rows if row['mode'] == 'race')
    check_intervals(runner, spec, output, report, 'cascadeRace', *race_intervals(race))
    trace = spec / 'CascadeTrace.tla'

    def replay(name, cases, reject=False):
        values = ',\n'.join('<<' + ','.join(map(vector, log)) + '>>' for log in cases)
        trace.write_text(rf'''---- MODULE CascadeTrace ----
EXTENDS Cascade
VARIABLE i,j
Log == <<{values}>>
Select(r,n) == <<r.tx,r.k,r.who,r.late>> = Log[n][1]
Start == Init /\ i=1 /\ j=2 /\ Select(s,i)
Final == s.v \o Counts
Match == Done /\ j=Len(Log[i]) /\ Final=Log[i][j]
Step == \/ Action /\ UNCHANGED i
           /\ IF s.phase=0 /\ s.tx=0 THEN UNCHANGED j
              ELSE j<Len(Log[i]) /\ Sample = Log[i][j] /\ j'=j+1
        \/ Match /\ i<Len(Log) /\ s' \in Initials /\ i'=i+1 /\ j'=2 /\ Select(s',i')
        \/ UNCHANGED <<s,i,j>>
Missing == ~(i=Len(Log) /\ Match)
====
''')
        (output / (name + '.tla')).write_text(trace.read_text())
        return bfs(runner, trace, 'INIT Start\nNEXT Step\nINVARIANT Missing\n', output, name, None if reject else 'Missing')

    report['histories'] = len(rows)
    report['projections'] = len(logs)
    report['replay'] = replay('cascade', logs)
    report['negative'] = {name: replay(name, [wrong], True) for name, wrong in controls(logs)}
    model = spec / 'Cascade.tla'
    report['search'] = bfs(runner, model, CFG + 'INVARIANTS Atomic Rollback Indexes Fresh Converged\n', output, 'search')
    for inv in ('NoLate','NoSplit','NoRollback','NoCut'):
        report[inv] = bfs(runner, model, CFG + f'INVARIANT {inv}\n', output, inv, inv)
    source = model.read_text()
    report['mutants'] = {}
    for inv, old, new in [('Atomic','THEN s.db ELSE s.staged','THEN s.staged ELSE s.staged'),
                          ('Rollback','s.tx=2 THEN <<>>','FALSE THEN <<>>'), ('Indexes','![12]=0','![12]=1'),
                          ('Fresh','![14]=0, ![15]=0','![14]=0, ![15]=@'),
                          ('Converged','IF v[15]=0','IF FALSE')]:
        model.write_text(mutate(source, dict(name=inv, old=old, new=new)))
        report['mutants'][inv] = bfs(runner, model, CFG + f'INVARIANT {inv}\n', output, inv, inv)
    model.write_text(source)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    with campaign_report(ROOT, 'cascade', parser.parse_args()) as (work, output, report), chdir(work):
        suite = work / 'test/model_check/multi_client'
        runner = subprocess.check_output(['bash','test/fetch_specular_lite.sh'], text=True).strip()
        (work / 'node_modules').symlink_to(ROOT / 'node_modules', target_is_directory=True)
        instrument(work)
        gate_race(work, 'cascade-base-race-0', 'C_UpdateAsset', 'C_DeleteTask')
        with tempfile.TemporaryDirectory() as tmp, local_server(tmp, output / 'fixture.log') as (_, env):
            binary = Path(tmp) / 'nrc'
            subprocess.run(['go','-C','cli','build','-o',binary,'./cmd/nrc'],check=True)
            env.update(NRC_TEST_CLI=str(binary), NRC_BROWSER_TRACE=str(output / 'traces.json'))
            subprocess.run(['node',suite / 'cascade.mjs'],env=env,check=True,timeout=180)
            rows = json.loads((output / 'traces.json').read_text())
            if len(list(Path(tmp).rglob('both-admitted'))) != 1:
                raise ValueError('cascade race did not reach admission')
            persisted(tmp, rows)
            (output / 'observed.json').write_text(json.dumps(rows,indent=2))
            env.update(NRC_BROWSER_TRACE=str(output / 'survivor.json'))
            subprocess.run(['node',suite / 'cascade.mjs','survivor'],env=env,check=True,timeout=60)
            report['inspector'] = json.loads((output / 'survivor.json').read_text())
            client = work / 'client/assets.js'
            source = client.read_text()
            client.write_text(mutate(source, dict(name='child cache', old='if (asset.parentType === ParentType.None) continue;',
                                                  new='if (asset.parentType === ParentType.None || asset.assetType === AssetType.Document) continue;')))
            env.update(NRC_MUTANT='stale', NRC_BROWSER_TRACE=str(output / 'mutant.json'))
            result = subprocess.run(['node',suite / 'cascade.mjs'],env=env,capture_output=True,text=True,timeout=180)
            client.write_text(source)
            (output / 'mutant.log').write_text(result.stdout + result.stderr)
            if result.returncode != 1 or 'AssertionError [ERR_ASSERTION]: delete/1: reconnect retained deleted document' not in result.stderr:
                raise RuntimeError('Expected stale descendant: see mutant.log')
            report['client_mutant'] = 'stale descendant detected'
        if (output / 'fixture.log').read_text().count('cascade: reject after sqlite_delete_record') != 1:
            raise ValueError('Missing late rollback')
        check(runner, suite / 'spec', output, rows, report)
        report['status'] = 'passed'


if __name__ == '__main__':
    main()
