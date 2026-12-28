"""Replay Chromium journal histories before exploring competing NRC tabs."""
import argparse
from contextlib import chdir
import json
from pathlib import Path
import subprocess
import tempfile

from browser_fixture import local_server
from campaign_report import campaign_report
from model_hunts import bfs
from run_browser_recovery import CFG, ROOT, vector
from run_mutation_audit import mutate
import tab_evidence


def check(runner, spec, output, report):
    probe = json.loads((output / 'comments.json').read_text())
    comments = probe['log']
    files = json.loads((output / 'files.json').read_text())
    if len(comments) != 15 or [f['observation'][0] for f in files] != [0, 1]:
        raise ValueError('Missing browser observations')
    report['tab_evidence'] = tab_evidence.match(runner, spec, output)
    trace = spec / 'Trace.tla'
    report['replays'] = {}

    def replay(name, model, log, match, end, reject=False):
        trace.write_text(rf'''---- MODULE Trace ----
EXTENDS {model}
VARIABLE cursor
Log == {log}
Start == Init /\ cursor = 0
Step == /\ Action
        /\ IF s'.event = 0 THEN UNCHANGED cursor
           ELSE /\ cursor < Len(Log) /\ Log[cursor+1] = {match} /\ cursor' = cursor+1
Advance == Step \/ UNCHANGED <<s,cursor>>
Missing == ~(cursor = Len(Log) /\ {end})
====
''')
        (output / (name + '.tla')).write_text(trace.read_text())
        report['replays'][name] = bfs(runner, trace, 'INIT Start\nNEXT Advance\nINVARIANT Missing\n',
                                      output, name, None if reject else 'Missing')

    for name in ['comments', 'lostReplacement', 'missingAck', 'wrongTab']:
        rows = [row.copy() for row in comments]
        if name == 'lostReplacement':
            rows[6][1] = 0
        elif name == 'missingAck':
            rows.pop()
        elif name == 'wrongTab':
            rows[-1][6] = 2
        replay(name, 'Comments', '<<' + ','.join(map(vector, rows)) + '>>', "Observation'", 'Done', name != 'comments')
    contests = [int(text[-1]) + offset for _, winner, loser in probe['contests']
                for text, offset in [(winner, 0), (loser, 10)]]
    replay('contests', 'Contest', vector(contests), "s'.event", 'Done')
    for i, row in enumerate(files):
        replay(f'files{i}', 'Files', vector(row['events']), "s'.event", 'Done /\\ Observation = ' + vector(row['observation']))
    replay('staleCreate', 'Files', vector(files[1]['events'] + [2030, 2186]), "s'.event", 'Done /\\ s.stale = 1', True)
    wrong = files[0]['events'].copy()
    wrong[2] = 2140
    replay('wrongFileTab', 'Files', vector(wrong), "s'.event", 'Done', True)
    report['search'] = {}
    report['mutants'] = {}
    for name, checks, premise in [('Comments', 'Once Pending Retired Isolated Workspace', 'NoLate'),
                                  ('Files', 'Complete Durable NoStale', 'NoRace'), ('Contest', 'Single', None)]:
        model = spec / (name + '.tla')
        report['search'][name] = bfs(runner, model, CFG + 'INVARIANTS ' + checks + '\n', output, name)
        if premise:
            report[premise] = bfs(runner, model, CFG + 'INVARIANT ' + premise + '\n', output, premise, premise)
    for name, inv, old, new in [
        ('Comments', 'Pending', 'IF @ = k THEN 0 ELSE @', '0'),
        ('Comments', 'Retired', '!.event = 4', '!.event = 4, !.slot = s.cached[t]'),
        ('Comments', 'Once', 'IF hit THEN @ ELSE @+1', '@+1'),
        ('Comments', 'Isolated', '<<login,room>>', '<<room>>'),
        ('Comments', 'Workspace', '<<login,room>>', '<<login>>'),
        ('Contest', 'Single', 's.slot = s.expected', 's.round = 1 \\/ s.slot = s.expected'),
        ('Files', 'Complete', 'LET key == 1', 'LET key == t'),
        ('Files', 'NoStale', 'IF s.slot = 1 THEN', 'IF TRUE THEN'),
    ]:
        model = spec / (name + '.tla')
        source = model.read_text()
        model.write_text(mutate(source, dict(name=inv, old=old, new=new)))
        report['mutants'][inv] = bfs(runner, model, CFG + 'INVARIANT ' + inv + '\n', output, inv, inv)
        model.write_text(source)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    with campaign_report(ROOT, 'multi-tab', parser.parse_args()) as (work, output, report), chdir(work):
        suite = work / 'test/model_check/multi_tab'
        runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'], text=True).strip()
        (work / 'node_modules').symlink_to(ROOT / 'node_modules', target_is_directory=True)
        with tempfile.TemporaryDirectory() as tmp, local_server(tmp, output / 'fixture.log') as (_, env):
            env['NRC_CUSTOMERS_TEST_URL'] = 'http://127.0.0.1:' + env['NRC_TEST_HTTP_PORT']
            for name in ['comments', 'files']:
                env['NRC_BROWSER_TRACE'] = str(output / (name + '.json'))
                subprocess.run(['node', suite / (name + '.mjs')], env=env, check=True, timeout=180)
            client = work / 'client/db-retry.js'
            client.write_text(mutate(client.read_text(), dict(name='stale', old='if (prior !== (replaces ?',
                                                            new='if (prior && prior !== (replaces ?')))
            env['NRC_BROWSER_TRACE'] = str(output / 'mutant.json')
            result = subprocess.run(['node', suite / 'comments.mjs'], env=env, capture_output=True, text=True, timeout=120)
            (output / 'stale.log').write_text(result.stdout + result.stderr)
            if result.returncode != 1 or 'AssertionError [ERR_ASSERTION]: stale retry resurrected' not in result.stderr:
                raise RuntimeError('Expected stale retry: see stale.log')
            report['client_mutant'] = 'resurrected comment'
        check(runner, suite / 'spec', output, report)
        report['status'] = 'passed'


if __name__ == '__main__':
    main()
