"""Run browser campaigns against a disposable local NRC server."""
import argparse
from contextlib import chdir
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile

from browser_fixture import local_server, stop
from campaign_report import campaign_report

ROOT = Path(__file__).resolve().parents[1]
HOSTS = {
    'task-reconnect': 'reconnect',
    'task-page-live-update': 'reconnect',
    'project-change-during-query': 'membership',
    'delete-between-id-batches': 'membership',
    'task-multi-client': 'multi-client',
    'note-revisions': 'records',
    'slice-membership': 'records',
    'workspace-authorization': 'authorization',
    'dm-privacy': 'authorization',
}
MUTATIONS = {
    'task-reconnect': ('stale-cache', 'readReader matches committed task', ['/matchesCommit']),
    'project-change-during-query': ('stale-project', 'reader membership at completion', ['/titles']),
    'delete-between-id-batches': ('resurrect-task', 'final reader cache by ID', ['/1']),
    'note-revisions': ('deleted-preview', 'note cache, list and open preview', ['/detail']),
    'slice-membership': ('reversed-member', 'membership by slice ID', ['/links/0', '/links/1']),
}


def classify(name, phase, code, report, token):
    bug, assertion, paths = MUTATIONS[name]
    control = phase == 'control'
    if (report['testId'] != name or report['masked'] is not False or
            report['bug'] != (None if control else bug) or report['totalSteps'] < 1):
        return 'invalid-report'
    if phase == 'search':
        if report['operation'] != 'test':
            return 'invalid-report'
        if code == 0 and report['status'] == 'pass' and not report['failure']:
            return 'survived'
    elif (report['operation'] != 'replay' or report['token'] != token or report['replays'] != 2 or
          report['staleToken'] is not False or report['identical'] is not True or
          report['reproducedFailure'] is not (not control)):
        return 'invalid-replay'
    if control:
        if code == 0 and report['status'] == report['verdict'] == 'pass' and report['failure'] is None:
            return 'detected'
        return 'failed-control'
    failure = report['failure']
    if code != 1 or report['status'] != 'fail' or report['verdict'] != 'fail' or not failure:
        return 'unexpected-failure'
    origin = failure['origin']
    if (failure['kind']['kind'] != 'assert' or failure['kind']['phase'] != 'reply' or
            origin['property'] != name or origin['verdict'] != 'assert' or
            origin['operator'] not in [f'assert:{assertion}@{path}' for path in paths] or
            not failure['replayToken']):
        return 'unexpected-failure'
    return 'matched'


def audit(args, out, run):
    results = {}
    for name in [args.test] if args.test else MUTATIONS:
        result = results[name] = {'bug': MUTATIONS[name][0]}
        variant = argparse.Namespace(**vars(args))
        variant.runs = args.runs or 15
        for phase in ('search', 'replay', 'control'):
            directory = out / phase
            directory.mkdir(exist_ok=True)
            variant.plant_bug = phase != 'control'
            variant.fixed = phase == 'control'
            variant.twice = phase != 'search'
            variant.replay = result.get('token')
            try:
                code = run(name, variant, directory)
                report = json.loads((directory / f'{name}.json').read_text())
                status = classify(name, phase, code, report, variant.replay)
                if status == 'matched':
                    failure = report['failure']
                    if phase == 'search':
                        result.update(token=failure['replayToken'], origin=failure['origin'], runs=report['runs'])
                    elif failure['origin'] != result['origin']:
                        status = 'different-failure'
            except subprocess.TimeoutExpired:
                status = 'timeout'
            except (OSError, json.JSONDecodeError, KeyError, TypeError) as error:
                status = 'invalid-report'
                result['error'] = str(error)
            result.update(phase=phase, status=status)
            print(f'{name} {phase}: {status}', flush=True)
            (out / 'audit.json').write_text(json.dumps(results, indent=2) + '\n')
            if status != 'matched':
                break
    return int(any(result['status'] != 'detected' for result in results.values()))


def passing_report(name, args, report, runs):
    if (report['testId'] != name or report['masked'] is not False or
            report['bug'] != (MUTATIONS[name][0] if args.plant_bug else None) or
            report['status'] != 'pass' or report['verdict'] != 'pass' or report['failure'] is not None or
            type(report['totalSteps']) is not int or report['totalSteps'] < 1):
        return False
    if args.replay:
        return (report['operation'] == 'replay' and report['token'] == args.replay and
                report['replays'] == (2 if args.twice else 1) and report['staleToken'] is False and
                report['reproducedFailure'] is False and (not args.twice or report['identical'] is True))
    completed = report['runs']
    return (not args.shrink and report['operation'] == 'test' and type(completed) is int and
            0 < completed <= runs and report['passed'] == completed and report['failedRuns'] == 0 and
            (completed == runs or (args.seconds is not None and report['timeBudgetReached'] is True)))


def campaign(args, tmp, out):
    tear = Path('test/tear/node_modules/.bin/tear')
    if not tear.exists():
        subprocess.run(['npm', 'ci', '--prefix', 'test/tear'], check=True)
    with local_server(tmp, out / 'fixture.log', args.server, tear=True) as (fixture, env):
        def run(name, args, directory):
            cmd = [str(tear), 'test', '--host', f'node test/tear/{HOSTS[name]}.mjs',
                   '--test', name, '--jobs', '1', '--host-stderr', '--out', str(directory / f'{name}.json')]
            # Tear 0.3 still stops at 50 trials with --time alone.
            runs = args.runs or (1_000_000 if args.seconds else 5)
            if args.replay or args.shrink:
                cmd.extend(['--replay' if args.replay else '--shrink', args.replay or args.shrink])
            else:
                cmd.extend(['--seed', str(args.seed), '--runs', str(runs)])
                if args.seconds:
                    cmd.extend(['--time', f'{max(1, args.seconds // (1 if args.test else len(HOSTS)))}s'])
            for flag in ('plant_bug', 'fixed', 'twice'):
                if getattr(args, flag):
                    cmd.append('--' + flag.replace('_', '-'))
            print(name, flush=True)
            with (directory / f'{name}.log').open('w') as log:
                proc = subprocess.Popen(cmd, env=env, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
                try:
                    code = proc.wait(timeout=180) if args.audit else proc.wait()
                finally:
                    stop(proc)
            if not args.audit:
                print((directory / f'{name}.log').read_text()[-4000:], flush=True)
                if code == 0:
                    try:
                        report = json.loads((directory / f'{name}.json').read_text())
                        if not passing_report(name, args, report, runs):
                            raise ValueError('incomplete or inconsistent result')
                    except (OSError, ValueError, KeyError, TypeError) as error:
                        print(f'{name}: invalid Tear report: {error}', flush=True)
                        return 1
            if fixture.poll() is not None:
                raise RuntimeError('Fixture exited during campaign')
            return code

        if args.audit:
            return audit(args, out, run)
        for name in [args.test] if args.test else HOSTS:
            code = run(name, args, out)
            if code:
                return code
        return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--test', choices=HOSTS)
    parser.add_argument('--output', type=Path, help='new directory for logs and reproduction data')
    parser.add_argument('--server', type=Path, help='reuse a local Odin build')
    parser.add_argument('--seed', type=int, default=12345)
    parser.add_argument('--seconds', type=int, help='trial budget shared equally across tests')
    parser.add_argument('--runs', type=int, help='trial limit per test')
    parser.add_argument('--twice', action='store_true')
    parser.add_argument('--audit', action='store_true', help='check planted faults and replay controls')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--replay')
    mode.add_argument('--shrink')
    variant = parser.add_mutually_exclusive_group()
    variant.add_argument('--plant-bug', action='store_true')
    variant.add_argument('--fixed', action='store_true')
    args = parser.parse_args()
    if (args.replay or args.shrink or args.plant_bug) and not args.test:
        parser.error('select --test for replay, shrinking or bug injection')
    if (args.plant_bug or args.audit) and args.test and args.test not in MUTATIONS:
        parser.error('no planted bug for this test')
    if args.audit and (args.replay or args.shrink or args.plant_bug or args.fixed or args.twice or args.seconds):
        parser.error('--audit controls the variants, replays and time limit')
    if any(n is not None and n < 1 for n in (args.seconds, args.runs)):
        parser.error('budgets must be positive')
    if args.server:
        args.server = args.server.resolve(strict=True)
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    with campaign_report(ROOT, 'tear-campaign', args) as (work, out, report):
        report.update(seed=args.seed, node=subprocess.check_output(['node', '--version'], text=True).strip())
        if args.server:
            args.server = Path(shutil.copy2(args.server, work.parent / 'server'))
            report['server_sha256'] = hashlib.sha256(args.server.read_bytes()).hexdigest()
        else:
            report['odin'] = subprocess.check_output([os.getenv('ODIN_BIN', 'odin'), 'version'], text=True).strip()
        (work / 'node_modules').symlink_to(ROOT / 'node_modules')
        deps = ROOT / 'test/tear/node_modules'
        if all((deps / package).exists() for package in ('.bin/tear', 'marked', 'dompurify')):
            (work / 'test/tear/node_modules').symlink_to(deps)
        with chdir(work), tempfile.TemporaryDirectory(prefix='nrc-tear-') as tmp:
            code = campaign(args, tmp, out)
        report.update(status='failed' if code else 'passed', exit_code=code)
        return code


if __name__ == '__main__':
    raise SystemExit(main())
