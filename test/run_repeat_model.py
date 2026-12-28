"""Replay two writers across interrupted and completed reconnects."""
import argparse
from contextlib import chdir
from copy import deepcopy
import json
from pathlib import Path
import subprocess
import tempfile

from browser_fixture import local_server
from campaign_report import campaign_report
from model_hunts import bfs
import peer_evidence
from run_browser_recovery import CFG, ROOT, vector
from run_cascade_model import persisted
from run_mutation_audit import mutate


def observations(row):
    root, doc, peer = row['ids']
    frames = row['other']['frames']
    removed = row['remove']
    if len(frames) != (10 if removed else 6) or bool(row['deletion']) != removed:
        raise ValueError('unexpected peer stream')
    history = [['task', str(root), 'created', 'writer1'], ['asset', str(doc), 'created', 'writer1'],
               ['asset', str(peer), 'created', 'writer1']]
    events, settled, children = [], [], []
    for n, (r, cut) in enumerate(zip(row['rounds'], row['cuts'], strict=True), 1):
        before, offline = r['before'], r['offline']
        sent = r['sent']
        if len(sent) != 2 or len(set(sent)) != 2 or not all(sent) or not r['remote']:
            raise ValueError('invalid request IDs')
        if n == 1:
            if r['start'] != [1,0,0]:
                raise ValueError(r['start'])
        else:
            events.append([5, *r['ready']])
            if cut == 0:
                value, = before['blockedRead']
                events.append([6, int(value), *r['start']])
            else:
                events.append([7, *r['start']])
        partial = cut > 3
        if len(before['frames']) != (7 if partial else 3):
            raise ValueError('unexpected writer stream')
        successes = []
        order = []
        for i, a in enumerate(before['frames'][:3]):
            b = frames[3*(n-1)+i]
            e = {str(2*n): 1, f'reply{n}': 2, str(2*n+1): 3}[a['value']]
            order.append(e)
            if e == 2:
                children.append(a['id'])
            key = (140 if e == 2 else 141, a['id'] if e == 2 else doc, a['value'])
            for f, cid in [(a, sent[e-1] if e != 3 else 0), (b, r['remote'] if e == 3 else 0)]:
                if (f['op'], f['id'], f['value']) != key or f['cid'] != cid:
                    raise ValueError(f)
            if not b['dispatch'] or a['dispatch'] != (i < cut):
                raise ValueError('wrong dispatch cut')
            if a['dispatch'] and e != 3:
                successes.append([n, e-1, a['cid'], 1, a['id'], a['value']])
            history.append(['asset', str(a['id']), 'created' if e == 2 else 'updated', 'writer2' if e == 3 else 'writer1'])
            events.append([e, int(a['dispatch']), *a['state'], *b['state']])
        forced = {'first': [[3,1,2],[1,2,3]], 'last': [[1,2,3],[3,1,2]], 'middle': [[1,3,2]]*2}
        if row['order'] in forced and order != forced[row['order']][n-1]:
            raise ValueError(order)
        if before['replies'] != settled + successes:
            raise ValueError('callback before close')
        prefix = len(before['replies'])
        errors = [[n, i, sent[i], 0, 'Connection closed before the server acknowledged the request']
                  for i in range(len(successes), 2)]
        settled = offline['replies']
        if settled[:prefix] != before['replies'] or sorted(settled[prefix:]) != errors:
            raise ValueError('callback after close')
        close = [4, *offline['state'], *[1 if v[3] else 2 for v in sorted(settled[-2:])]]
        if not partial:
            events.append(close)
        if n == 2 and removed:
            for i, id_ in enumerate([*children, doc, root]):
                b = frames[6+i]
                op = 132 if i == 3 else 142
                if (b['op'], b['id'], b['cid']) != (op, id_, row['deletion'] if i == 3 else 0) or not b['dispatch']:
                    raise ValueError(b)
                history.append(['task' if i == 3 else 'asset', str(id_), 'deleted', 'writer2'])
                dispatch, state = 0, offline['state']
                if partial:
                    a = before['frames'][3+i]
                    if (a['op'], a['id'], a['cid'], a['dispatch']) != (op, id_, 0, i+3 < cut):
                        raise ValueError(a)
                    dispatch, state = int(a['dispatch']), a['state']
                events.append([9+i, dispatch, *state, *b['state']])
        if partial:
            events.append(close)

    final = row['final']
    if final['replies'] != settled or final['frames'] or row['history'] != history or row['edges']:
        raise ValueError(row['workspace'])
    if len(set([doc, peer, *children])) != 4 or row['tasks'] != ([] if removed else [[root,'Root']]):
        raise ValueError(row['ids'])
    assets = [[peer,5,0,0,'{"title":"Peer"}']]
    db = [0,0,0]
    if not removed:
        db = [int(row['assets'][0][4]),1,1]
        assets.insert(0, [doc,2,1,root,str(db[0])])
        assets.extend([child,1,2,doc,f'reply{i}'] for i,child in enumerate(children,1))
    if assets != row['assets'] or assets != row['other']['assets']:
        raise ValueError(row['assets'])
    return events + [[5,*final['ready']], [7,*final['state']], [*final['state'], *row['other']['state'], *db]]


def check(runner, spec, output, rows, report):
    schedules = [(remove, cuts, order) for remove in (False,True) for cuts,order in (
        ([0,0],'first'), ([1,2],'last'), ([2,1],'first'), ([3,3],'last'), ([1,0],'race'),
        ([0,2],'race'), ([2,4 if remove else 2],'middle'))]
    if [(r['remove'],r['cuts'],r['order']) for r in rows] != schedules:
        raise ValueError('missing schedule')
    logs = list(map(observations, rows))
    for row in rows:
        if row['final']['assets'] != row['assets']:
            raise ValueError((row['workspace'], row['final']['assets'], row['assets']))
    trace = spec / 'RepeatTrace.tla'

    def replay(name, cases, reject=False):
        values = ',\n'.join('<<' + ','.join(map(vector, log)) + '>>' for log in cases)
        trace.write_text(rf'''---- MODULE RepeatTrace ----
EXTENDS Repeat
VARIABLE i,j
Log == <<{values}>>
Start == Init /\ i=1 /\ j=1
Match == Done /\ j=Len(Log[i]) /\ Final=Log[i][j]
Step == \/ Action /\ UNCHANGED i /\ j<Len(Log[i]) /\ Observation'=Log[i][j] /\ j'=j+1
        \/ Match /\ i<Len(Log) /\ s'=Initial /\ i'=i+1 /\ j'=1
        \/ UNCHANGED <<s,i,j>>
Missing == ~(i=Len(Log) /\ Match)
====
''')
        (output / (name+'.tla')).write_text(trace.read_text())
        return bfs(runner, trace, 'INIT Start\nNEXT Step\nINVARIANT Missing\n', output, name, None if reject else 'Missing')

    report['histories'] = len(logs)
    report['replay'] = replay('repeat', logs)
    swapped = deepcopy(rows[0])
    for record in [swapped['rounds'][0]['offline'], swapped['rounds'][1]['before'],
                   swapped['rounds'][1]['offline'], swapped['final']]:
        for reply in record['replies'][:2]:
            reply[1] = 1 - reply[1]
    try:
        observations(swapped)
    except ValueError as error:
        if str(error) != 'callback after close':
            raise
        report['swapped_callbacks'] = 'rejected'
    else:
        raise ValueError('swapped disconnect handlers accepted')
    bad, = json.loads((output / 'forget-observed.json').read_text())
    mutant = observations(bad)
    if mutant[:-2] != logs[0][:-2] or bad['final']['assets'] != rows[0]['assets'][1:] or bad['assets'] != rows[0]['assets']:
        raise ValueError('expected only the interrupted document read to be lost')
    report['client_mutant'] = replay('forget', [mutant], True)
    report['negative'] = {}
    for name, case, step, col in [('ack',0,3,4), ('read',0,5,1), ('dispatch',1,0,1), ('socket',1,4,1),
                                  ('writer',2,0,5), ('retry',0,-2,1), ('sqlite',3,-1,6), ('cascade',13,9,3)]:
        wrong = [v.copy() for v in logs[case]]
        wrong[step][col] ^= 1
        report['negative'][name] = replay(name, [wrong], True)
    model = spec / 'Repeat.tla'
    report['search'] = bfs(runner, model, CFG+'INVARIANTS Settled Recovered Peer Unique Fresh\n', output, 'search')
    for inv in ('NoRetry','NoLostPair','NoPartial'):
        report[inv] = bfs(runner, model, CFG+f'INVARIANT {inv}\n', output, inv, inv)
    source = model.read_text()
    report['mutants'] = {}
    for inv, old, new in [('Recovered',r'!.retry=drop /\ s.retry','!.retry=FALSE'),
                          ('Peer','!.b=Erase(@,e)','!.b=@'), ('Settled','THEN 2 ELSE s.reply','THEN 0 ELSE s.reply'),
                          ('Unique','!.db=Write(@,e)','!.db=Write(Write(@,e),e)'), ('Fresh','!.a=Empty','!.a=@')]:
        model.write_text(mutate(source, dict(name=inv, old=old, new=new)))
        report['mutants'][inv] = bfs(runner, model, CFG+f'INVARIANT {inv}\n', output, inv, inv)
    model.write_text(source)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    with campaign_report(ROOT, 'repeat', parser.parse_args()) as (work, output, report), chdir(work):
        suite = work / 'test/model_check/multi_client'
        runner = subprocess.check_output(['bash','test/fetch_specular_lite.sh'], text=True).strip()
        (work / 'node_modules').symlink_to(ROOT / 'node_modules', target_is_directory=True)
        with tempfile.TemporaryDirectory() as tmp, local_server(tmp, output / 'fixture.log') as (_, env):
            command = ['node',suite / 'cascade.mjs','repeat']
            env.update(NRC_BROWSER_TRACE=str(output / 'traces.json'))
            subprocess.run(command, env=env, check=True, timeout=180)
            rows = json.loads((output / 'traces.json').read_text())
            client = work / 'client/assets.js'
            source = client.read_text()
            client.write_text(mutate(source, dict(name='forget interrupted read', old='const ids = [...childRefreshIds];',
                                                   new='const ids = [...childRefreshIds]; childRefreshIds.clear();')))
            env.update(NRC_MUTANT='forget', NRC_BROWSER_TRACE=str(output / 'forget.json'))
            subprocess.run(command, env=env, check=True, timeout=60)
            client.write_text(source)
            bad, = json.loads((output / 'forget.json').read_text())
            persisted(tmp, [*rows, bad])
            (output / 'observed.json').write_text(json.dumps(rows,indent=2))
            (output / 'forget-observed.json').write_text(json.dumps([bad],indent=2))
            env.pop('NRC_MUTANT')
            env.update(NRC_BROWSER_TRACE=str(output / 'large.json'))
            subprocess.run(['node',suite / 'cascade.mjs','large'],env=env,check=True,timeout=60)
            report['comments'] = json.loads((output / 'large.json').read_text())
        check(runner, suite / 'spec', output, rows, report)
        report['peer_evidence'] = peer_evidence.match('repeat', runner, suite / 'spec', output)
        report['status'] = 'passed'


if __name__ == '__main__':
    main()
