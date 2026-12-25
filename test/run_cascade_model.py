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
from model_hunts import bfs
from run_browser_recovery import CFG, ROOT, vector
from run_mutation_audit import mutate


def instrument(work):
    path = work / 'sqlite_transactions.odin'
    anchor = 'if rc := sqlite_delete_record(store, &deletion, output, transaction_batch = true); rc != sql.OK do return rc'
    path.write_text(mutate(path.read_text(), dict(name='after cascade', old=anchor, new=anchor + '''
        if request.workspace == "cascade-base-rollback-0" {
            fmt.eprintln("cascade: reject after sqlite_delete_record")
            return sql.CONSTRAINT
        }''')).replace('import "core:c"', 'import "core:c"\nimport "core:fmt"'))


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


def observations(row):
    mode = row['mode']
    tx = {'commit': 1, 'rollback': 2}.get(mode, 0)
    root, control, peer, parent, direct, child, deep, doc = row['ids']
    extra = row.get('extra')
    sent = row.get('sent', [])
    if mode in ('late', 'after', 'split', 'race'):
        if len(set(sent)) != 2 or not all(sent):
            raise ValueError(sent)
    k = sum(h[2] == 'updated' and h[0] == 'asset' for h in row['history']) + int(bool(extra))
    if k not in {'late': [2], 'split': [1], 'race': [0, 1, 2]}.get(mode, [0]) or bool(extra) != (k == 2):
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
    for who, name in enumerate(('a','b'), 1):
        client = row[name]
        events = [[tx, k, who, int(mode == 'late' and who == 1)]]
        for f in client['frames']:
            event = keys.index((f['op'], f['id'])) + 1
            cid = sent[event-1] if who == 1 and event <= 2 else 0
            if who == 2 and event == 10 and not tx:
                cid = row['deleteCid']
            if f['cid'] != cid:
                raise ValueError(f)
            events.append([event, *f['state']])
        if who == 1 and (row['cut'] or tx == 2):
            if len(client['frames']) != row['cut']:
                raise ValueError('unexpected delivery across disconnect')
            events += [[i, *row[key]] for i, key in enumerate(('offline','initial','reloaded'), 11)]
        yield events + [[*client['state'], *db]]


def check(runner, spec, output, rows, report):
    schedules = [('delete', i) for i in [1,2,3,4,5,0]]
    schedules += [(m,0) for m in ('late','after','split','race','commit','rollback')]
    schedules.append(('commit',1))
    if [(r['mode'], r['cut']) for r in rows] != schedules:
        raise ValueError('missing cascade schedule')
    logs = [log for row in rows for log in observations(row)]
    trace = spec / 'CascadeTrace.tla'

    def replay(name, cases, reject=False):
        values = ',\n'.join('<<' + ','.join(map(vector, log)) + '>>' for log in cases)
        trace.write_text(rf'''---- MODULE CascadeTrace ----
EXTENDS Cascade
VARIABLE i,j
Log == <<{values}>>
Select(r,n) == <<r.tx,r.k,r.who,r.late>> = Log[n][1]
Start == Init /\ i=1 /\ j=2 /\ Select(s,i)
Final == s.v \o <<s.db[1],s.db[8],s.db[6]+s.db[2]+s.db[3]+s.db[15]+s.db[17],s.db[4]+s.db[5]>>
Match == Done /\ j=Len(Log[i]) /\ Final=Log[i][j]
Step == \/ Action /\ UNCHANGED i
           /\ IF s'.event=0 THEN UNCHANGED j
              ELSE j<Len(Log[i]) /\ <<s'.event>> \o s'.v = Log[i][j] /\ j'=j+1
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
    report['negative'] = {}
    for name, case, step, col in [('adjacency',0,1,9), ('offline',0,2,15), ('ready',0,3,5),
                                  ('document',0,4,15), ('order',10,3,0), ('late',12,-2,17),
                                  ('commit',20,1,8), ('rollback',22,-1,17), ('peer',23,-1,5)]:
        wrong = [v.copy() for v in logs[case]]
        wrong[step][col] ^= 1
        report['negative'][name] = replay(name, [wrong], True)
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
        with tempfile.TemporaryDirectory() as tmp, local_server(tmp, output / 'fixture.log') as (_, env):
            binary = Path(tmp) / 'nrc'
            subprocess.run(['go','-C','cli','build','-o',binary,'./cmd/nrc'],check=True)
            env.update(NRC_TEST_CLI=str(binary), NRC_BROWSER_TRACE=str(output / 'traces.json'))
            subprocess.run(['node',suite / 'cascade.mjs'],env=env,check=True,timeout=180)
            rows = json.loads((output / 'traces.json').read_text())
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
