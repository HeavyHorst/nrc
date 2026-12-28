"""Check delayed graph mutation replies against two Chromium clients and SQLite."""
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
from run_mutation_audit import mutate


def gate_race(work, workspace, first, second):
    # In the disposable graph/cascade servers, require both competing writes
    # to reach admission before either executes. Do not prescribe the winner.
    executor = work/'workspace_db/executor_linux.odin'
    anchor = 'published = true\n\tif rejection != nil do rejection^ = .None'
    condition = f'request.workspace == "{workspace}" && (request.opcode == .{first} || request.opcode == .{second})'
    source = mutate(executor.read_text(), dict(name='race admission', old=anchor, new=anchor+f'''
    if {condition} {{
        marker := request.opcode == .{first} ? "race-one" : "race-two"
        if os.write_entire_file(marker, nil) != nil do panic("race admission")
    }}'''))
    start = 'execute_group :: proc(store: ^Store, port: ^Worker_Lane, first: ^Completion) {'
    executor.write_text(mutate(source, dict(name='race gate', old=start, new=start+f'''
    request := first.request
    if {condition} && !os.exists("both-admitted") {{
        for _ in 0..<8000 {{
            if os.exists("race-one") && os.exists("race-two") do break
            time.sleep(time.Millisecond)
        }}
        if !os.exists("race-one") || !os.exists("race-two") do panic("missing racing writer")
        if os.write_entire_file("both-admitted", nil) != nil do panic("race marker")
    }}''')))


def persisted(tmp, rows):
    workspaces = {r['workspace'].encode(): r for r in rows}
    for path in Path(tmp).rglob('workspace.sqlite3'):
        with closing(sqlite3.connect(path.as_uri() + '?mode=ro', uri=True)) as db:
            for key, in db.execute('SELECT DISTINCT workspace FROM history'):
                row = workspaces.pop(key)
                root, other, child, link = (i.to_bytes(8, 'big') for i in row['ids'])
                history = [json.loads(body) for body, in db.execute(
                    'SELECT body FROM history WHERE workspace=? AND entity_kind=2 AND entity_id=? ORDER BY id', (key, root))]
                actions = [(h['action'], h['actorName']) for h in history]
                if actions != [('created', 'writer1'), ('updated', 'writer1'),
                               ('updated' if row['action'] == 1 else 'deleted', 'writer2')]:
                    raise ValueError(actions)
                if row['action'] == 3:
                    deleted = [h for body, in db.execute(
                        'SELECT body FROM history WHERE workspace=? ORDER BY id', (key,))
                        for h in [json.loads(body)] if h['action'] == 'deleted']
                    if [(h['entityType'], h['entityId']) for h in deleted] != [
                            (kind, str(row['ids'][i])) for kind, i in [('edge', 3), ('asset', 2), ('asset', 0)]]:
                        raise ValueError(deleted)
                    row['edgeActor'] = {'writer1': 1, 'writer2': 2}[deleted[0]['actorName']]
                assets = {i: fields for i, *fields in db.execute(
                    'SELECT id,asset_type,parent_type,parent_id,preview FROM assets WHERE workspace=?', (key,))}
                edges = db.execute('SELECT id,source_type,source_id,target_type,target_id,relation FROM edges WHERE workspace=?', (key,)).fetchall()
                if assets.pop(other) != [5, 0, bytes(8), b'{"title":"Rev9"}']:
                    raise ValueError('unrelated note changed')
                if assets and assets != {root: [5, 0, bytes(8), b'{"title":"Rev3"}'], child: [1, 2, root, b'reply']}:
                    raise ValueError(assets)
                if edges and edges != [(link, 1, root, 1, other, 2)]:
                    raise ValueError(edges)
                row['db'] = [3 if root in assets else 0, int(child in assets), int(child in assets), *([len(edges)] * 3), 1]
                row['history'] = actions
    if workspaces:
        raise ValueError(workspaces.keys())


def observations(row):
    events = []
    sent = row.get('sent', [])
    root, _, child, link = row['ids']
    frames = [f for f in row['writer']['frames'][2:] if f[2]]
    if (len(sent) != 3 or not all(sent) or len(set(sent)) != 3 or len(row['steps']) != 3
            or frames != [[141, root, sent[0]], [140, child, sent[1]], [150, link, sent[2]]]
            or [a[0] for a in row['writer']['answers']] != sent):
        raise ValueError('missing or uncorrelated graph RPCs')
    for i, state in enumerate(row['steps']):
        if len(state['start']) != 7 or len(state['end']) != 7 or len(state.get('pending', [])) != 3:
            raise ValueError('incomplete graph cache or pending RPC sample')
        answer = state.get('answer')
        if answer != row['writer']['answers'][i]:
            raise ValueError('missing or different synchronous graph callback')
        if len(answer) == 2:
            if answer[1] != ('Edge' if i == 2 else 'Asset') + ' no longer exists':
                raise ValueError(answer)
            value = 0
        elif i == 0:
            value = int(json.loads(answer[1])['title'][3:])
            if answer[1:] != [f'{{"title":"Rev{value}"}}', 0]:
                raise ValueError(answer)
        else:
            if answer[1:] != (['reply', 0] if i == 1 else ['', link]):
                raise ValueError(answer)
            value = 1
        events.append([row['action'], i+1, value, *state['end'], *state['start'], *state['pending']])
    cut, action = row['cut'], row['action']
    writer, peer = row['remoteSamples']
    cid = row['remoteCid']
    broadcast = [[151, link, 0], [142, child, 0], [142, root, 0]] if action == 2 else [[141, root, 0]]
    response = broadcast[1:-1] + [[*broadcast[-1][:2], cid]]
    if (not cid or [f['frame'] for f in writer] != broadcast or [f['frame'] for f in peer] != response
            or row['writer']['frames'][2:] != frames[:cut]+broadcast+frames[cut:]
            or row['peer']['frames'][2:] != [[op, key, 0] for op, key, _ in frames]+response
            or writer[-1]['end'] != row['before'] or peer[-1]['end'] != row['peer']['immediate']):
        raise ValueError('wrong remote dispatch or correlation')
    db = row['remoteDb']
    revision = {None: 0, '{"title":"Rev3"}': 3}[db['preview']]
    events.insert(cut, [action, 4, 0, *writer[-1]['end'], *peer[-1]['end'], *writer[-1]['dead'], revision, db['child'], db['edge'],
                        *writer[0]['start'], *peer[0]['start']])
    if cut == 1:
        read = row['read']
        cid = read['cid']
        if (not cid or cid in sent or read['frame'] != [143, child, cid] or read['pending'] is not False
                or read['answer'] != [cid, child, 'reply'] or read['start'][1:3] != [0, 0]
                or read['end'] != [read['start'][0], 1, 1, *read['start'][3:]]):
            raise ValueError('wrong child read dispatch')
        events.insert(cut, [action, 5, 0, *read['end'], *read['start']])
    return events + [[row['cut'], *row['writer']['state'], *row['peer']['state'], *row['db']]]


def race_intervals(row):
    spans = row['intervals']
    if (row['action'] != 3 or row['cut'] != 3 or [s[0] for s in spans] != [1,2,1,2]
            or max(s[1] for s in spans[:2]) >= min(s[2] for s in spans[:2])
            or max(s[2] for s in spans[:2]) >= min(s[1] for s in spans[2:])):
        raise ValueError('graph race barriers')
    edge, root = row['replies']
    if (not edge[0] or not root[0] or root[1:] != [row['ids'][0]]
            or edge[1:] not in ([row['ids'][3]], [0, 'Edge not found'])):
        raise ValueError(row['replies'])
    rows = [spans[0]+[1,int(bool(edge[1]))], spans[1]+[2,int(bool(root[1]))]]
    rows.extend(s+[0,*read] for s,read in zip(spans[2:],row['reads'],strict=True))
    model = r'''
Initial == [root |-> 2, child |-> 1, edge |-> 1, actor |-> 0]
View(v) == <<v.root,v.child,v.child,v.edge,v.edge,v.edge,1>>
Apply(v,e) ==
    CASE e[4]=1 -> IF e[5]#v.edge THEN {} ELSE IF v.edge=0 THEN {v}
                   ELSE {[v EXCEPT !.edge=0, !.actor=1]}
      [] e[4]=2 -> IF e[5]#1 \/ v.root=0 THEN {}
                   ELSE {[v EXCEPT !.root=0, !.child=0, !.edge=0, !.actor=IF v.edge=1 THEN 2 ELSE @]}
      [] e[4]=0 -> IF SubSeq(e,5,Len(e)) = <<v.edge>> \o View(v) THEN {v} ELSE {}
''' + rf'''Accept(v) == View(v) = {vector(row['db'])} /\ v.actor={row['edgeActor']}
'''
    bad = {name:[r.copy() for r in rows] for name in ('reply','state','time')}
    bad['reply'][0][-1] ^= 1
    bad['state'][-1][-2] ^= 1  # dangling target adjacency
    winner = 0 if edge[1] else 1
    bad['time'][1-winner][1:3] = [0, rows[winner][1]]
    return rows, model, bad


def recheck(output, intervals):
    raw = json.loads((output/'traces.json').read_text())[-1]
    race = json.loads((output/'observed.json').read_text())[-1]
    if (race != dict(raw, db=race['db'], history=race['history'], edgeActor=race['edgeActor'])
            or raw['workspace'] != 'graph-base-3-3'
            or race['history'] != [['created','writer1'],['updated','writer1'],['deleted','writer2']]):
        raise ValueError('graph race trace or history changed')
    evidence = intervals['graphRace']
    calls, model, bad = race_intervals(race)
    states = [dict(root=2, child=1, edge=1, actor=0)]
    for index in evidence['order']:
        _, _, _, op, *result = calls[index-1]
        state = states[-1].copy()
        if op == 1:
            if result != [state['edge']]:
                raise ValueError('unexpected edge deletion result')
            if state['edge']:
                state.update(edge=0, actor=1)
        elif op == 2:
            if result != [1] or not state['root']:
                raise ValueError('unexpected endpoint deletion result')
            state.update(root=0, child=0, edge=0, actor=state['actor'] or 2)
        elif result != [0,0,0,0,0,0,0,1]:
            raise ValueError('stale graph read after deletion')
        states.append(state)
    if race['db'] != [0,0,0,0,0,0,1] or states[-1]['actor'] != race['edgeActor']:
        raise ValueError('graph storage mismatch')
    recheck_intervals(output, 'multi_client/spec', 'graphRace', calls, model, bad, evidence, states)


def controls(logs):
    for name, case, step, col, bad in [('root', 0, 1, 3, 2), ('comment', 0, 2, 4, 1), ('edge', 0, 3, 6, 1),
                                       ('peer', 0, 4, 13, 1), ('database', 0, 4, 15, 3), ('stale', 4, 1, 3, 2),
                                       ('callback', 4, 1, 2, 2), ('pending', 4, 1, 17, 1),
                                       ('read_child', 1, 1, 4, 0), ('remote_dead', 0, 0, 17, 0),
                                       ('remote_store', 4, 0, 20, 2)]:
        wrong = [v.copy() for v in logs[case]]
        wrong[step][col] = bad
        yield name, wrong
    premature = [v.copy() for v in logs[7]]
    premature[0][6:9] = premature[0][13:16] = [0, 0, 0]
    premature[1][13:16] = premature[1][6:9] = [1, 1, 1]
    premature[2][13:16] = [1, 1, 1]
    yield 'premature', premature


def check(runner, spec, output, rows, report):
    rows, race = rows[:-1], rows[-1]
    check_intervals(runner, spec, output, report, 'graphRace', *race_intervals(race))
    trace = spec / 'GraphTrace.tla'

    def replay(name, logs, reject=False):
        values = ','.join('<<' + ','.join(map(vector, log)) + '>>' for log in logs)
        trace.write_text(rf'''---- MODULE GraphTrace ----
EXTENDS Graph
VARIABLE i,j
Log == <<{values}>>
Pending == [k \in 1..3 |-> IF k \in s.pending THEN 1 ELSE 0]
Start == Init /\ i = 1 /\ j = 1
Match == Done /\ j = Len(Log[i]) /\ Final = Log[i][j]
Step == \/ Action /\ UNCHANGED i /\ j < Len(Log[i])
           /\ \/ s'.event = 5 /\ UNCHANGED j /\ (j = 1 \/ Log[i][j][2] = 4 \/ Log[i][j-1][2] = 4)
              \/ /\ (s'.event = 5 => s'.a = [s.a EXCEPT ![2]=1, ![3]=1])
                 /\ (Observation' \o (CASE s'.event = 4 -> RemoteSample' \o s.a \o s.b
                                       [] s'.event = 5 -> s.a
                                       [] OTHER -> s.a \o Pending')) = Log[i][j]
                 /\ j' = j+1
        \/ Match /\ i < Len(Log) /\ s' \in Initials /\ i' = i+1 /\ j' = 1
        \/ UNCHANGED <<s,i,j>>
Missing == ~(i = Len(Log) /\ Match)
====
''')
        (output / (name + '.tla')).write_text(trace.read_text())
        return bfs(runner, trace, 'INIT Start\nNEXT Step\nINVARIANT Missing\n', output, name, None if reject else 'Missing')

    if [(r['action'], r['cut']) for r in rows] != [(a, c) for a in (2, 1) for c in range(4)]:
        raise ValueError('missing graph schedule')
    logs = list(map(observations, rows))
    report['histories'] = len(logs)
    report['replay'] = replay('graph', logs)
    report['negative'] = {name: replay(name, [wrong], True) for name, wrong in controls(logs)}
    model = spec / 'Graph.tla'
    report['search'] = bfs(runner, model, CFG + 'INVARIANTS Deleted Fresh Peer Callback Converged\n', output, 'search')
    for inv in ('NoLateDelete', 'NoLateEdit'):
        report[inv] = bfs(runner, model, CFG + f'INVARIANT {inv}\n', output, inv, inv)
    source = model.read_text()
    report['mutants'] = {}
    for inv, old, new in [('Deleted', r'skip == i \in s.dead', 'skip == FALSE'),
                          ('Fresh', 's.a[1] > 2', 'FALSE'), ('Peer', 'peer == IF del THEN View(0,0,0)', 'peer == IF del THEN View(0,0,1)'),
                          ('Callback', 'THEN cache[1]', 'THEN 2'), ('Converged', '![6] = 1', '![6] = 0')]:
        model.write_text(mutate(source, dict(name=inv, old=old, new=new)))
        report['mutants'][inv] = bfs(runner, model, CFG + f'INVARIANT {inv}\n', output, inv, inv)
    model.write_text(source)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    with campaign_report(ROOT, 'graph', parser.parse_args()) as (work, output, report), chdir(work):
        suite = work / 'test/model_check/multi_client'
        runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'], text=True).strip()
        (work / 'node_modules').symlink_to(ROOT / 'node_modules', target_is_directory=True)
        gate_race(work, 'graph-base-3-3', 'C_DeleteEdge', 'C_DeleteAsset')
        with tempfile.TemporaryDirectory() as tmp, local_server(tmp, output / 'fixture.log') as (_, env):
            env.update(NRC_BROWSER_TRACE=str(output / 'traces.json'))
            subprocess.run(['node', suite / 'graph.mjs'], env=env, check=True, timeout=180)
            rows = json.loads((output / 'traces.json').read_text())
            if len(list(Path(tmp).rglob('both-admitted'))) != 1:
                raise ValueError('graph race did not reach admission')
            persisted(tmp, rows)
            (output / 'observed.json').write_text(json.dumps(rows,indent=2))
            report['sqlite'] = {r['workspace']: [r['db'], r['history']] for r in rows}
            report['client_mutants'] = {}
            for name, old, new, failure in [
                ('assets', 'if (last?.deleted) {', 'if (false) {', 'late graph ACK restored deleted records'),
                ('edges', 'removeFromAdjacency(convId, edge.targetType, edge.targetId, edgeId);', '', 'peer retained stale graph state'),
            ]:
                client = work / f'client/{name}.js'
                original = client.read_text()
                client.write_text(mutate(original, dict(name=name, old=old, new=new)))
                env.update(NRC_MUTANT=name, NRC_BROWSER_TRACE=str(output / f'{name}.json'))
                result = subprocess.run(['node', suite / 'graph.mjs'], env=env, capture_output=True, text=True, timeout=180)
                (output / f'{name}-mutant.log').write_text(result.stdout + result.stderr)
                if result.returncode != 1 or f'AssertionError [ERR_ASSERTION]: {failure}' not in result.stderr:
                    raise RuntimeError(f'Expected {failure}: see {name}-mutant.log')
                report['client_mutants'][name] = failure
                client.write_text(original)
        check(runner, suite / 'spec', output, rows, report)
        report['status'] = 'passed'


if __name__ == '__main__':
    main()
