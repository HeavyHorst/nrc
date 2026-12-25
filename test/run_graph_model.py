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
from model_hunts import bfs
from run_browser_recovery import CFG, ROOT, vector
from run_mutation_audit import mutate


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
                               ('deleted' if row['action'] == 2 else 'updated', 'writer2')]:
                    raise ValueError(actions)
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
    for i, state in enumerate(row['steps']):
        answer = row['writer']['answers'][i]
        value = 0 if len(answer) == 2 else int(json.loads(answer[1])['title'][3:]) if i == 0 else 1
        events.append([row['action'], i+1, value, *state['end'], *state['start']])
    events.insert(row['cut'], [row['action'], 4, 0, *row['before'], *row['peer']['immediate']])
    return events + [[row['cut'], *row['writer']['state'], *row['peer']['state'], *row['db']]]


def check(runner, spec, output, rows, report):
    trace = spec / 'GraphTrace.tla'

    def replay(name, logs, reject=False):
        values = ','.join('<<' + ','.join(map(vector, log)) + '>>' for log in logs)
        trace.write_text(rf'''---- MODULE GraphTrace ----
EXTENDS Graph
VARIABLE i,j
Log == <<{values}>>
Start == Init /\ i = 1 /\ j = 1
Match == Done /\ j = Len(Log[i]) /\ Final = Log[i][j]
Step == \/ Action /\ UNCHANGED i
           /\ IF s'.event = 0 THEN UNCHANGED j /\ (j = 1 \/ Log[i][j][2] = 4 \/ Log[i][j-1][2] = 4)
              ELSE /\ (Observation' \o (IF s'.event = 4 THEN s'.b ELSE s.a)) = Log[i][j]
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
    report['negative'] = {}
    for name, case, step, col, bad in [('root', 0, 1, 3, 2), ('comment', 0, 2, 4, 1), ('edge', 0, 3, 6, 1),
                                       ('peer', 0, 4, 13, 1), ('database', 0, 4, 15, 3), ('stale', 4, 1, 3, 2),
                                       ('callback', 4, 1, 2, 2)]:
        wrong = [v.copy() for v in logs[case]]
        wrong[step][col] = bad
        report['negative'][name] = replay(name, [wrong], True)
    premature = [v.copy() for v in logs[7]]
    premature[0][6:9] = premature[0][13:16] = [0, 0, 0]
    premature[1][13:16] = premature[1][6:9] = [1, 1, 1]
    premature[2][13:16] = [1, 1, 1]
    report['negative']['premature'] = replay('premature', [premature], True)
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
        with tempfile.TemporaryDirectory() as tmp, local_server(tmp, output / 'fixture.log') as (_, env):
            env.update(NRC_BROWSER_TRACE=str(output / 'traces.json'))
            subprocess.run(['node', suite / 'graph.mjs'], env=env, check=True, timeout=180)
            rows = json.loads((output / 'traces.json').read_text())
            persisted(tmp, rows)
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
