"""Replay closed Chromium profiles and observed NRC frames before checking retry safety."""
import argparse
from contextlib import chdir
import json
from pathlib import Path
import subprocess
import tempfile

from browser_fixture import local_server
from campaign_report import campaign_report
import client_evidence
from model_hunts import bfs
from run_mutation_audit import mutate

ROOT = Path(__file__).resolve().parents[1]
CFG = 'INIT Init\nNEXT Next\n'


def vector(values):
    if not values or any(type(x) is not int or x < 0 for x in values):
        raise ValueError(values)
    return '<<' + ','.join(map(str, values)) + '>>'


def check(runner, spec, output, report):
    rows = json.loads((output / 'traces.json').read_text())
    if [row['observation'][0] for row in rows] != list(range(6)):
        raise ValueError('Missing browser cut')
    report['client_evidence'] = client_evidence.match('browser_recovery', runner, spec, output)
    report['replays'] = {}
    trace = spec / 'Trace.tla'
    for i, row in enumerate(rows):
        name = f'cut{i}'
        trace.write_text(rf'''---- MODULE Trace ----
EXTENDS MC
VARIABLE cursor
Log == {vector(row['events'])}
Start == Init /\ cursor = 0
Step == /\ Next
        /\ IF s'.event = 0 THEN UNCHANGED cursor
           ELSE /\ cursor < Len(Log) /\ Log[cursor+1] = s'.event /\ cursor' = cursor+1
Advance == Step \/ UNCHANGED <<s,cursor>>
Missing == ~(s.pc = "done" /\ cursor = Len(Log) /\ Observation = {vector(row['observation'])})
====
''')
        (output / (name + '.tla')).write_text(trace.read_text())
        result = bfs(runner, trace, 'INIT Start\nNEXT Advance\nINVARIANT Missing\n', output, name, 'Missing')
        if result['witness_steps'] < len(row['events']):
            raise RuntimeError(name)
        report['replays'][name] = result
    # The last edge response must be a receipt replay, not another insert.
    events = rows[-1]['events']
    if events[-1] != 186:
        raise ValueError('Missing edge replay')
    trace.write_text(mutate(trace.read_text(), dict(name='wrongReply', old='Log == ' + vector(events),
                                                    new='Log == ' + vector(events[:-1] + [150]))))
    report['rejected_trace'] = bfs(runner, trace, 'INIT Start\nNEXT Advance\nINVARIANT Missing\n', output, 'wrongReply')
    model = spec / 'MC.tla'
    report['search'] = bfs(runner, model, CFG + 'INVARIANTS Once Pending Complete\n', output, 'search')
    report['premise'] = bfs(runner, model, CFG + 'INVARIANT NoSecondLoss\n', output, 'reach', 'NoSecondLoss')
    report['edge_replay'] = bfs(runner, model, CFG + 'INVARIANT NoEdgeReplay\n', output, 'edge', 'NoEdgeReplay')
    original = model.read_text()
    report['mutants'] = {}
    for inv, old, new in [('Once', 'THEN s.saved ELSE', 'THEN s.restarts+1 ELSE'),
                          ('OneEdge', 'LinkKey == 10+s.key', 'LinkKey == 10+s.key+s.restarts'),
                          ('Pending', '!.before = s.journal', '!.before = s.journal, !.journal = 0'),
                          ('Complete', 'IF s.edges > 0 THEN', 'IF s.edges = 0 THEN')]:
        model.write_text(mutate(original, dict(name=inv, old=old, new=new)))
        report['mutants'][inv] = bfs(runner, model, CFG + f'INVARIANT {inv}\n', output, inv, inv)
    model.write_text(original)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    with campaign_report(ROOT, 'browser-recovery', parser.parse_args()) as (work, output, report), chdir(work):
        spec = work / 'test/model_check/browser_recovery/spec'
        runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'], text=True).strip()
        (work / 'node_modules').symlink_to(ROOT / 'node_modules', target_is_directory=True)
        subprocess.run(['go', '-C', 'services/auth/tailscale-proxy', 'test', '-race', '-count=1',
                        '-run', '^TestHandleUploadRetry$', '.'], check=True)
        with tempfile.TemporaryDirectory() as tmp, local_server(tmp, output / 'fixture.log') as (_, env):
            env.update(NRC_CUSTOMERS_TEST_URL='http://127.0.0.1:' + env['NRC_TEST_HTTP_PORT'],
                       NRC_BROWSER_TRACE=str(output / 'traces.json'), NRC_BROWSER_SCREEN=str(output / 'resume.png'))
            probe = ['node', str(spec.parent / 'probe.mjs')]
            subprocess.run(probe, env=env, check=True, timeout=300)
            check(runner, spec, output, report)
            client = work / 'client/files.js'
            client.write_text(mutate(client.read_text(), dict(name='freshLink', old='new Uint8Array(pending.link)',
                                                            new='crypto.getRandomValues(new Uint8Array(16))')))
            env['NRC_BROWSER_TRACE'] = str(output / 'mutant.json')
            result = subprocess.run(probe + ['--edge-only'], env=env, capture_output=True, text=True, timeout=120)
            (output / 'freshLink.log').write_text(result.stdout + result.stderr)
            if result.returncode != 1 or 'cut 5: 2 persisted edges' not in result.stderr:
                raise RuntimeError('Expected a duplicate link with fresh keys: see freshLink.log')
            report['client_mutant'] = '2 persisted edges'
        report['status'] = 'passed'


if __name__ == '__main__':
    main()
