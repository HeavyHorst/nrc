"""Race two independent Chromium clients and the Go CLI against disposable SQLite."""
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


def build_cli(work, binary):
    path = work / 'cli/cmd/nrc/root.go'
    source = path.read_text().replace('"fmt"', '"fmt"\n\t"os"', 1)
    anchor = 'resp, err := s.SendWithOperationID(msg, commandOperationID(cmd))'
    path.write_text(mutate(source, dict(name='send barrier', old=anchor, new='''if os.Getenv("NRC_TEST_GATE") == "1" {
        fmt.Fprintln(os.Stderr, "ready")
        var b [1]byte
        if _, err := os.Stdin.Read(b[:]); err != nil || b[0] != 'g' { panic("send gate closed") }
    }
    ''' + anchor)))
    subprocess.run(['go', '-C', 'cli', 'build', '-o', binary, './cmd/nrc'], check=True)


def persisted(tmp, row):
    key = row['workspace'].encode(), row['id'].to_bytes(8, 'big')
    matches = []
    for path in Path(tmp).rglob('workspace.sqlite3'):
        with closing(sqlite3.connect(path.as_uri() + '?mode=ro', uri=True)) as db:
            task = db.execute('SELECT title,updated_at FROM tasks WHERE workspace=? AND id=?', key).fetchone()
            if not task:
                continue
            history = [json.loads(body) for body, in db.execute(
                'SELECT body FROM history WHERE workspace=? AND entity_kind=1 AND entity_id=? ORDER BY id', key)]
            title, stamp = task[0].decode(), str(task[1])
            final = {snap['actor']: snap['state'][:3] for snap in row['snapshots'] if snap['event'] == 18}
            if title != 'Rev8' or row['cli'] != title or final != {actor: [title, stamp, title] for actor in 'AB'}:
                raise ValueError((task, row))
            actors = {1: 'writer1', 2: 'writer2', 5: 'writer1', 7: 'writer1'}
            expected = [(f'Rev{n}', actors.get(n, 'customer-preview')) for _, n, _, _ in row['writes']]
            actual = [(h['entityLabel'], h['actorName']) for h in history if h['action'] == 'updated']
            if actual != expected:
                raise ValueError((history, expected))
            matches.append(dict(title=title, stamp=stamp, updates=actual))
    if len(matches) != 1:
        raise ValueError((row['workspace'], matches))
    return matches[0]


def check(runner, spec, output, rows, report):
    trace = spec / 'Trace.tla'
    report['replays'] = {}

    def replay(name, order, events, reject=False):
        log = '<<' + ','.join(map(vector, events)) + '>>'
        trace.write_text(rf'''---- MODULE Trace ----
EXTENDS Clients
Log == {log}
Step == /\ Action
        /\ IF s'.event = 0 THEN s'.order = SubSeq({vector(order)},1,Len(s'.order))
           ELSE /\ Cardinality(s'.seen) <= Len(Log)
                /\ Observation' = Log[Cardinality(s'.seen)]
Advance == Step \/ UNCHANGED s
Missing == ~(Done /\ Cardinality(s.seen) = Len(Log))
====
''')
        (output / (name + '.tla')).write_text(trace.read_text())
        report['replays'][name] = bfs(runner, trace, 'INIT Init\nNEXT Advance\nINVARIANT Missing\n',
                                      output, name, None if reject else 'Missing')

    schedules = set()
    for i, row in enumerate(rows):
        events = row['events']
        order = [n for _, n, _, _ in row['writes'][:3]]
        schedules.add((events[1][0], events[4][0]))
        replay(f'run{i}', order, events)
    if len(rows) != 4 or len(schedules) != 4:
        raise ValueError(schedules)
    late = rows[0]['events']
    order = [n for _, n, _, _ in rows[0]['writes'][:3]]
    for name, event, column, bad in [('staleRead', 11, 1, order[-1]), ('staleAck', 14, 1, 5),
                                     ('offlineDelivery', 17, 2, 8), ('oldReload', 18, 2, 6)]:
        wrong = [e.copy() for e in late]
        next(e for e in wrong if e[0] == event)[column] = bad
        replay(name, order, wrong, True)
    replay('wrongWinner', order[::-1], late, True)
    replay('truncated', order, late[:-1], True)
    model = spec / 'Clients.tla'
    report['search'] = bfs(runner, model, CFG + 'INVARIANTS FreshRead FreshAck Offline Converged\n', output, 'search')
    report['premise'] = bfs(runner, model, CFG + 'INVARIANT NoBothLate\n', output, 'reach', 'NoBothLate')
    report['mutants'] = {}
    source = model.read_text()
    for name, old, new in [('FreshRead', 'IF s.a > 3 THEN s.a ELSE 3', '3'),
                           ('FreshAck', 'IF s.a > 5 THEN s.a ELSE 5', '5'),
                           ('Offline', 'Mark(17,8,s.b,8)', 'Mark(17,8,8,8)'),
                           ('Converged', 'Mark(18,s.a,s.db,s.db)', 'Mark(18,s.a,6,s.db)')]:
        model.write_text(mutate(source, dict(name=name, old=old, new=new)))
        report['mutants'][name] = bfs(runner, model, CFG + f'INVARIANT {name}\n', output, name, name)
    model.write_text(source)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    with campaign_report(ROOT, 'multi-client', parser.parse_args()) as (work, output, report), chdir(work):
        suite = work / 'test/model_check/multi_client'
        runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'], text=True).strip()
        (work / 'node_modules').symlink_to(ROOT / 'node_modules', target_is_directory=True)
        with tempfile.TemporaryDirectory() as tmp, local_server(tmp, output / 'fixture.log') as (_, env):
            binary = Path(tmp) / 'nrc'
            build_cli(work, binary)
            env.update(NRC_TEST_CLI=str(binary),
                       NRC_BROWSER_TRACE=str(output / 'traces.json'))
            subprocess.run(['node', suite / 'probe.mjs'], env=env, check=True, timeout=180)
            rows = json.loads((output / 'traces.json').read_text())
            report['sqlite'] = [persisted(tmp, row) for row in rows]
            client = work / 'client/tasks.js'
            client.write_text(mutate(client.read_text(), dict(name='late ACK',
                                     old='if (oldTask?.updatedAt > task.updatedAt)', new='if (false)')))
            env.update(NRC_MUTANT='mutant', NRC_BROWSER_TRACE=str(output / 'mutant.json'))
            result = subprocess.run(['node', suite / 'probe.mjs'], env=env, capture_output=True, text=True, timeout=180)
            (output / 'client-mutant.log').write_text(result.stdout + result.stderr)
            if result.returncode != 1 or 'AssertionError [ERR_ASSERTION]: late ACK regressed cache' not in result.stderr:
                raise RuntimeError('Expected stale ACK: see client-mutant.log')
            report['client_mutant'] = 'late ACK regressed cache'
        check(runner, suite / 'spec', output, rows, report)
        report['status'] = 'passed'


if __name__ == '__main__':
    main()
