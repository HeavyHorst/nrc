"""Plan or run the NRC Specular campaigns serially on Linux."""
import argparse
from datetime import datetime, timezone
import fcntl
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

from campaign_report import snapshot_index
from model_hunts import FAULTS, HUNTS
from run_executor_model import CASES, CONTENTION, SERIAL, TRANSACTIONS, contention_summary, validate_rolling
from model_coverage import rolling_summary
from run_model_check import MODELS

ROOT = Path(__file__).resolve().parents[1]
SIM = set(MODELS)
LINUX = set(CASES)
CLIENT = {'multi_client', 'graph', 'cascade', 'repeat', 'boundary', 'optimistic',
          'guarded', 'envelope', 'unversioned'}
STORAGE = {'browser_storage', 'proxy_gc', 'cli_recovery', 'backup'}
WEB = {'browser_recovery', 'browser_storage', 'multi_tab'} | CLIENT
APP = WEB | STORAGE | {'asset_recovery', 'monitoring', 'retained', 'system', 'shared_shard', 'maintenance'}
ALL = SIM | LINUX | APP

# Application timeboxes supplement the scenario replays, not every internal step.
INTERVAL_CASES = {
    'maintenance': ({'mixed': 6}, {'late', 'partial', 'cursor'}),
    'shared_shard': ({'shared1': 15, 'shared2': 15}, {'timing', 'retry', 'receipt'}),
    'optimistic': ({'optimisticRace': 8}, {'guard', 'receipt', 'state', 'time'}),
    'browser_storage': ({f'BrowserStorageC{c}P{p}': size for c, sizes in enumerate(
        ((7, 8, 8), (7, 8, 8), (4, 5)), 1) for p, size in enumerate(sizes, 1)}, {'Replay', 'Result', 'Time'}),
}

# Classify the replay contract, independently of whether a run passed or overlapped.
EVIDENCE = {
    **dict.fromkeys(LINUX - SERIAL, 'interval-linearization'),
    **dict.fromkeys(SIM | SERIAL, 'serial-observation'),
    **dict.fromkeys(APP - INTERVAL_CASES.keys(), 'projected-scenario'),
    **dict.fromkeys(INTERVAL_CASES, 'scenario-with-intervals'),
}

# A directory can serve multiple campaigns. Keep the inventory independent of
# discovery: adding a file must not silently claim that a runner exercises it.
MODULES = {
    'lifecycle': 'Lifecycle', 'sqlite_completion': 'Completion', 'sqlite_streams': 'Streams',
    'asset_recovery': 'MC Writes', 'backup': 'BackupPublish BackupRestore RestoreGate',
    'browser_recovery': 'BrowserStorage MC', 'multi_tab': 'Comments Contest Files',
    'cli_recovery': 'Assets Combined DurableUpload GCCrashes MultiFile ProxyGC Records Recovery Retries Staging StorageRetry Tickets',
    'multi_client': 'Boundary Cascade Clients Envelope Graph Guarded Mutations Optimistic Repeat Unversioned',
    'monitoring': 'Monitor MonitorCommit MonitorLease MonitorOverflow MonitorRace', 'retained': 'Retained',
    'system': 'System', 'shared_shard': 'Shared Load',
    'maintenance': 'Maintenance Pressure Admission Blend Flow',
    **{name: 'MC Match base' for name in LINUX},
    'sqlite_executor': 'MC Match Trace base', 'sqlite_transactions': 'MC Match Trace base',
    'close_reuse': 'MC Match', 'event_loop': 'MC Match', 'starvation': 'MC Match Scheduler',
    'duplex': 'MC Match Duplex', 'recovery': 'MC Match Recovery',
}


def command(name, weekly=False):
    if name in SIM:
        return ['test/run_model_check.py', '--model', name] + (['--mutations'] if weekly else [])
    if name in LINUX:
        return ['test/run_executor_model.py', '--model', name]
    script = 'monitor' if name == 'monitoring' else name
    if name not in {'multi_tab', 'multi_client', 'proxy_gc', 'browser_storage'} and not name.endswith('_recovery'):
        script += '_model'
    return [f'test/run_{script}.py']


def inventory(root):
    folder = root / 'test/model_check'
    expected = {folder / area / ('' if area in SIM else 'spec') / (module + '.tla')
                for area, modules in MODULES.items() for module in modules.split()}
    mismatch = expected ^ set(folder.rglob('*.tla'))
    for name in ALL:
        runner = root / command(name)[0]
        if not runner.is_file():
            mismatch.add(runner)
    if mismatch:
        raise ValueError('Review Specular inventory: ' + ', '.join(str(p.relative_to(root)) for p in sorted(mismatch)))
    return len(expected)


def affected(path):
    if path.startswith('test/model_check/'):
        area = path.split('/')[2]
        # Executor trace templates are also copied into other Linux models.
        shared = {'sqlite_transactions': {'sqlite_executor'}, 'sqlite_executor': LINUX,
                  'budget': {'budget', 'event_loop', 'starvation'},
                  'event_loop': {'event_loop', 'starvation'}, 'duplex': {'duplex', 'recovery'},
                  'wakeup': {'wakeup', 'rearm'}, 'group_commit': {'group_commit', 'concurrent_groups'},
                  'multi_client': CLIENT, 'browser_recovery': {'browser_recovery', 'browser_storage'},
                  'cli_recovery': STORAGE}
        return shared.get(area, {area} if area in ALL else ALL)
    if path.endswith('.md') or path.startswith('docs/'):
        return set()
    if path.startswith(('sqlite_monitor', 'sqlite_incident', 'monitoring/',
                        'workspace_db/monitor', 'test/e2e/monitor')):
        return {'monitoring', 'maintenance'}
    if path.startswith(('retained_', 'message_store', 'message_seal', 'sqlite_dms.', 'test/e2e/retained')):
        return {'retained'}
    if path.startswith(('attachment_gc', 'services/auth/tailscale-proxy/')):
        return STORAGE | WEB
    if path.startswith('client/'):
        return WEB | {'backup'}
    if path.startswith('cli/'):
        return CLIENT | STORAGE | {'multi_tab', 'browser_recovery'}
    # Shared helpers, new files and unknown dependencies must never skip tests.
    return ALL


SIGNALS = {
    'SQL write': r'\b(?:INSERT(?: OR \w+)? INTO|UPDATE\s+\w+\s+SET|DELETE FROM|REPLACE INTO)\b',
    'protocol': r'\b[CS]_[A-Z]\w*\b',
    'queue': r'\b\w*(?:queue|enqueue|dequeue|publish|submit|completion|push|pop)\w*\b',
    'state': r'\b(?:state|phase|status)\s*[:=]|::\s*enum\b',
}


def changes(root, base):
    with tempfile.TemporaryDirectory() as tmp:
        commit, tree, env = snapshot_index(root, Path(tmp))

        def git(*args):
            return subprocess.check_output(['git', *args], cwd=root, env=env).decode(errors='surrogateescape')

        base = git('rev-parse', '--verify', '--end-of-options', base+'^{commit}').strip()
        diff = ['diff', '--no-renames', '--no-ext-diff', '--no-textconv', '--no-color']
        paths = git(*diff, '--name-only', '-z', base, tree, '--').split('\0')[:-1]
        review = {}
        selected = set()
        for path in paths:
            jobs = affected(path)
            selected.update(jobs)
            if not jobs or path.startswith('test/') or path.endswith(('_test.odin', '_test.go', '.test.mjs')):
                continue
            lines = git(*diff, '-U0', base, tree, '--', ':(literal)'+path).splitlines()
            delta = '\n'.join(line[1:] for line in lines if line.startswith(('+', '-')) and not line.startswith(('+++ ', '--- ')))
            signals = [name for name, pattern in SIGNALS.items() if re.search(pattern, delta, re.I)]
            if jobs == ALL:
                signals.append('shared or unmapped')
            if signals:
                review[path] = signals
        return dict(commit=commit, tree=tree, clean=tree == git('rev-parse', commit+'^{tree}').strip(),
                    base=base, paths=paths, affected=sorted(selected), review=review)


def plan(profile, selected):
    jobs = sorted(selected if profile == 'changed' else ALL)
    if profile == 'weekly':
        jobs += ['sqlite_executor', 'sqlite_crash', 'monitoring']
    return jobs


def save(folder, data):
    # Publish only complete JSON even if a long run is interrupted.
    tmp = folder / 'summary.tmp'
    tmp.write_text(json.dumps(data, indent=2)+'\n')
    tmp.replace(folder / 'summary.json')
    lines = [f"# Specular: {data['profile']} ({data['status']})", '',
             f"Commit `{data['commit']}` · tree `{data['tree']}` · base `{data['base']}`", '',
             'Replay method describes the check, not its result. Only passed rows supply evidence for this tree.',
             '',
             '- `interval-linearization`: find a model order consistent with recorded intervals. Check overlap separately.',
             '- `serial-observation`: replay events in the observed or simulated order.',
             '- `scenario-with-intervals`: also linearize selected application calls. See counts below.',
             '- `projected-scenario`: match selected events or snapshots at scenario boundaries.', '',
             '| Campaign | Result | Replay method | Histories | Steps | States | Mutation controls | Negative | Overlap | Last clean pass |',
             '|---|---|---|---:|---:|---:|---:|---:|---:|---|']
    for key, row in data['jobs'].items():
        values = row.get('metrics', {})
        numbers = [str(values[k]) if values.get(k) is not None else '–'
                   for k in ('histories', 'steps', 'states', 'mutations', 'negative')]
        overlap = values.get('overlap')
        numbers.append('–' if overlap is None else f'{overlap:.1%}')
        status = row['status']
        if 'exit' in row:
            status = f'[{status}]({key}.log)'
        lines.append(' | '.join(['| '+key, status, row['evidence_class'], *numbers, row.get('last_pass', '–')+' |']))
    lines += ['', '– means unavailable. A failed run does not classify untested mutations as survivors.',
              'A pass applies only to the recorded tree and bounds. See each campaign’s summary.json for raw evidence.',
              '', '## Application intervals', '',
              'These calls and controls are separate from the table. Strict overlap refers to distinct owners, not internal SQL work.', '']
    for key, row in data['jobs'].items():
        for case, counts in row.get('intervals', {}).items():
            lines.append(f"- {key}/{case}: {counts['calls']} calls, {counts['overlaps']}/{counts['pairs']} pairs overlapped, "
                         f"{counts['controls']} altered histories rejected.")
    lines += ['', '## Instrumentation review', '']
    if data['baseline_missing']:
        lines.append('No prior clean full run available. Only local changes were compared with HEAD.')
    for path, reasons in data['review'].items():
        lines.append(f"- `{path}`: {', '.join(reasons)}. Review: {', '.join(sorted(affected(path)))}.")
    for name, row in data['jobs'].items():
        if 'contention' in row:
            race = row['contention']
            lines.append(f"- {name}: {race['overlapping']}/{race['attempts']} focused pairs overlapped "
                         f"({', '.join(race['outcomes'])}). Excluded from baseline overlap.")
        if 'rolling' in row:
            lines.append('- '+row['rolling'])
        for warning in row.get('metrics', {}).get('warnings', []):
            lines.append(f'- {name}: {warning}')
        if row.get('error'):
            lines.append(f"- {name}: {row['error']}")
    tmp.write_text('\n'.join(lines)+'\n')
    tmp.replace(folder / 'report.md')


def history(root, reports, profile, base):
    previous = {}
    for path in sorted(reports.glob('*/summary.json'), reverse=True):
        try:
            old = json.loads(path.read_text())
        except (OSError, ValueError) as error:
            print(f'Ignoring {path}: {error}', file=sys.stderr)
            continue
        if not isinstance(old, dict) or old.get('suite') != 'nrc-specular' or not old.get('clean'):
            continue
        if subprocess.run(['git', 'merge-base', '--is-ancestor', old['commit'], 'HEAD'], cwd=root,
                          stderr=subprocess.DEVNULL).returncode:
            continue
        if (not base and old['status'] == 'passed' and old['profile'] in ('nightly', 'weekly')
                and all(old['jobs'].get(key, {}).get('status') == 'passed' for key in ALL)):
            base = old['commit']
        for key, row in old['jobs'].items():
            if key in SIM and (old.get('requested_profile') == 'weekly') != (profile == 'weekly'):
                continue
            if row['status'] == 'passed':
                previous.setdefault(key, old['commit'])
    return base, previous


def validate(name, child, weekly):
    def exhausted(search):
        if search.get('exhausted') is not True or not search.get('distinct', 0) > 0:
            raise ValueError('missing or incomplete positive search')

    if name in INTERVAL_CASES:
        sizes, controls = INTERVAL_CASES[name]
        intervals = child.get('intervals', {})
        if intervals.keys() != sizes.keys():
            raise ValueError('missing interval histories')
        for case, size in sizes.items():
            evidence = intervals[case]
            rows, order = evidence['rows'], evidence['order']
            if (len(rows) != size or sorted(order) != list(range(1, size+1))
                    or evidence['negative'].keys() != controls):
                raise ValueError(f'incomplete interval evidence: {case}')
            # Recheck the chosen path on raw timestamps, independently of TLC's ranks.
            pairs = overlaps = 0
            for pos, index in enumerate(order):
                owner, start, stop, *_ = rows[index-1]
                if start >= stop:
                    raise ValueError(f'invalid interval: {case}')
                for prior in order[:pos]:
                    peer, begin, end, *_ = rows[prior-1]
                    if stop <= begin or (owner == peer and (prior > index or end > start)):
                        raise ValueError(f'invalid interval order: {case}')
                    if owner != peer:
                        pairs += 1
                        overlaps += start < end
            if not overlaps or (pairs, overlaps) != (evidence['pairs'], evidence['overlaps']):
                raise ValueError(f'invalid interval coverage: {case}')
            for search in evidence['negative'].values():
                exhausted(search)
    if name in SIM:
        model = child['models'][name]
        if (set(child['models']) != {name} or child['options']['mutations'] is not weekly
                or model['validated'] != MODELS[name][3]):
            raise ValueError('unexpected simulation coverage')
        exhausted(model['model'])
        exhausted(model['hunt'])
        if weekly and set(model.get('replayed', {})) != set(MODELS[name][-1]):
            raise ValueError('missing simulation mutation evidence')
        return
    if name in LINUX:
        if name == 'sqlite_executor' and child['transactions']['pairs']['target_met'] is not True:
            raise ValueError('insufficient transaction pair coverage')
        if name == 'sqlite_executor' and child['transactions']['contended']['target_met'] is not True:
            raise ValueError('insufficient four-job contention coverage')
        if name == 'sqlite_rollback' and not child['rollback_concurrency']['overlapping']:
            raise ValueError('missing rollback overlap')
        for case in CASES[name]:
            result = child['cases'][case]
            if not result['replay']:
                raise ValueError(f'missing replay: {case}')
            exhausted(result['exploration'])
            if name == 'sqlite_crash' and case != 'legacy_commit':
                exhausted(result['at_most_once'])
        if name == 'rearm':
            exhausted(child['ordinary'])
        blocks = {name: child}
        if name == 'sqlite_executor':
            tx = child['transactions']
            blocks['sqlite_transactions'] = tx
            exhausted(tx['exploration'])
            if not all(tx['cases'][key]['replay'] for key in TRANSACTIONS):
                raise ValueError('missing projected transaction replay')
            for batch in ('windows', 'pairs', 'contended'):
                if not tx[batch]['replay']:
                    raise ValueError(f'missing transaction replay: {batch}')
            exhausted(tx['pairs']['exploration'])
        for key, block in blocks.items():
            exhausted(block['hunt']['safety'])
            if HUNTS[key][3]:
                exhausted(block['hunt']['liveness'])
            faults = {'fairness': {'Progress'}, 'sqlite_crash': {'AtMostOnce'}, 'sqlite_rollback': {'CleanWriter', 'Persisted'},
                      'starvation': {'FreshFirst', 'NoDrain'}, 'recovery': {'Duplicate'}}.get(key, set())
            if key in FAULTS:
                faults.add(FAULTS[key][-1])
            if not all(block.get('model_mutations', {}).get(f) for f in faults):
                raise ValueError(f'missing model mutation: {key}')
            fault = {'sqlite_crash': 'omit_history', 'sqlite_transactions': 'swap_inserts',
                     'sqlite_rollback': 'retain_failed_frame', 'group_commit': 'shift_scope',
                     'stream_return': 'swap_audiences', 'starvation': 'fresh_first'}.get(key)
            if fault and not block.get('odin_mutations', {}).get(fault):
                raise ValueError(f'missing implementation mutation: {fault}')
        if name in CONTENTION:
            for mode in CONTENTION[name]:
                label = 'contended_' + CASES[name][mode]
                if f'Search_{label}_contention' not in child['trace_negatives']:
                    raise ValueError(f'incomplete contention evidence: {label}')
            race = contention_summary(name, child['cases'])
            if not race['target_met'] or race != child['contention']:
                raise ValueError(f'insufficient contention coverage: {name}')
        if name == 'fairness':
            validate_rolling(child)
        return
    families = {'backup': MODULES['backup'].split(), 'multi_client': ['', 'mixed'],
                'cli_recovery': ['', 'Assets', 'Tickets', 'MultiFile', 'Retries', 'Combined'],
                'proxy_gc': ['', 'DurableUpload', 'GCCrashes', 'StorageRetry', 'staging']}
    for family in families.get(name, ['']):
        block = child[family] if family else child
        replays = block['replays'].values() if 'replays' in block else [block['replay']]
        witnesses = [r for r in replays if r.get('witness_steps', 0) > 0]
        if not witnesses or not block['mutants']:
            raise ValueError('missing replay or mutation evidence')
        if name == 'multi_tab':
            for stage in MODULES[name].split():
                exhausted(block['search'][stage])
        else:
            exhausted(block['search'])
        if name == 'monitoring':
            for stage in ('Commit', 'Lease', 'Overflow', 'Race'):
                exhausted(block['stages'][stage])
            if len(witnesses) != 13 or 'receipt' not in block['negative']:
                raise ValueError('incomplete monitoring evidence')
        if name == 'asset_recovery':
            exhausted(block['mixed'])
        if name == 'maintenance':
            for stage in ('Pressure', 'Admission', 'Bytes', 'Blend', 'Flow'):
                exhausted(block['stages'][stage])
            lengths = dict(maintenance1=20, maintenance2=18, maintenance3=19, maintenance4=22, pressure=230,
                           blend=106, flow1=13, flow2=12, flow3=9)
            controls = {'overtake', 'cursor', 'partial2', 'partial3', 'pressure_early_refusal', 'pressure_late_retry',
                        'blend_bytes', 'blend_read', 'blend_retry', 'blend_client', 'blend_early_refusal', 'flow1_partial', 'flow2_partial',
                        'blend_early_read', 'flow1_early_commit', 'flow2_early_commit',
                        'flow3_partial', 'flow1_early', 'flow2_early', 'flow3_ghost',
                        'pressure_missing_refusal', 'pressure_missing_retry', 'pressure_early_dispatch', 'pressure_suffix'}
            controls.update(f'{kind}{i}' for kind in ('truncated', 'suffix') for i in range(1, 5))
            controls.update(f'{kind}{i}' for kind in ('early', 'duplicate') for i in range(1, 4))
            mutants = dict(lost='Atomic', extra='Budget', monopoly='RotationBound', tick_reset='RotationBound',
                           resume='Reset', repeat='Exact',
                           blend_late='Credits', blend_duplicate='Exact', flow_loss='Durable', flow_overtake='Ordered',
                           pressure_charge='Capacity', pressure_premature='Refusal', pressure_starve='RetryBound',
                           pressure_duplicate='DrainExact')
            if ({k: r.get('witness_steps') for k, r in block['replays'].items()} != lengths
                    or any(r.get('invariant') != 'Missing' for r in witnesses)
                    or block['saturation'] != dict(cycle='Progress', actions=[[48, 'Tick', 48], [48, 'Drain', 16], [16, 'Refill', 48]])
                    or block['byte_saturation'] != dict(cycle='Progress', actions=[[2, 'Tick', 2], [2, 'Drain', 1], [1, 'Tick', 1], [1, 'Refill', 2]])
                    or block['byte_worker'] != 'admitted' or block['frame_reserve'] != 'missed first release'
                    or block['stream_exclusion'] != 'overtook final return'
                    or not 9*1048576-120000 < block['blend_writer_bytes'] <= 10*1048576
                    or set(block['negative']) != controls or set(block['implementation_mutants']) != {'short_tick'}
                    or {k: m.get('invariant') for k, m in block['mutants'].items()} != mutants
                    or not all(m.get('witness_steps', 0) > 0 for m in block['mutants'].values())):
                raise ValueError('incomplete maintenance evidence')
            exhausted(block['implementation_mutants']['short_tick'])
            for result in block['negative'].values():
                exhausted(result)
        if name == 'shared_shard':
            exhausted(block['stages']['Load'])
            controls = {'foreign', 'suffix', 'leaked', 'load_early_refusal', 'load_missing_retry',
                        'load_late_peer', 'load_foreign_ack', 'load_suffix'}
            controls.update(f'{kind}{i}' for kind in ('early', 'truncated') for i in range(1, 6))
            controls.update(f'partial{i}' for i in (3, 4, 5))
            mutants = dict(alias='Isolation', retain='Rollback', premature='Atomic', changed='Stable',
                           rebroadcast='Once', load_leak='Capacity', load_premature='Overload',
                           load_starve='PeerBound', load_duplicate='DrainExact')
            lengths = {f'bundle{i}': n for i, n in enumerate((79, 79, 73, 61, 65), 1)}
            lengths['load'] = 237
            if ({k: r.get('witness_steps') for k, r in block['replays'].items()} != lengths
                    or any(r.get('invariant') != 'Missing' for r in witnesses)
                    or set(block['negative']) != controls or set(block['implementation_mutants']) != {'suppressed'}
                    or {k: m.get('invariant') for k, m in block['mutants'].items()} != mutants
                    or not all(m.get('witness_steps', 0) > 0 for m in block['mutants'].values())):
                raise ValueError('incomplete shared shard evidence')
            exhausted(block['implementation_mutants']['suppressed'])
            for result in block['negative'].values():
                exhausted(result)
        if name == 'system':
            controls = {'early', 'suffix', 'stale'}
            controls.update(f'{kind}{i}' for kind in ('foreign', 'missing') for i in range(1, 5))
            controls.update(f'recovery{i}_{shard}' for i in (3, 4) for shard in (40, 21))
            controls.update({'duplicate3', 'duplicate4'})
            mutants = dict(misroute='Routing', lost='Recovery', phantom='Recovery', duplicateWrite='Durable',
                           rebroadcast='Delivery', disconnected='Delivery', excluded='Replacement')
            if (set(block['replays']) != {f'system{i}' for i in range(1, 5)} or len(witnesses) != 4
                    or any(r.get('invariant') != 'Missing' for r in witnesses)
                    or set(block['negative']) != controls
                    or {k: m.get('invariant') for k, m in block['mutants'].items()} != mutants
                    or not all(m.get('witness_steps', 0) > 0 for m in block['mutants'].values())):
                raise ValueError('incomplete system evidence')
            exhausted(block['implementation_mutants']['suppressed'])
            for result in block['negative'].values():
                exhausted(result)


def run(root, reports, profile, base, only):
    from specular_metrics import metrics
    now = datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%S.%fZ')
    folder = reports / now
    folder.mkdir(mode=0o700)
    print(folder, flush=True)
    base, previous = history(root, reports, profile, base)
    data = changes(root, base or 'HEAD')
    selected = only or plan(profile, data['affected'])
    jobs = {name: dict(status='not selected') for name in sorted(ALL)}
    for key, name in enumerate(selected):
        label = name if name not in selected[:key] else name+'_repeat'
        jobs[label] = dict(status='pending', name=name)
    for key, row in jobs.items():
        row['evidence_class'] = EVIDENCE[row.get('name', key)]
        if key in previous:
            row['last_pass'] = previous[key]
    data.update(suite='nrc-specular', profile='focused' if only else profile,
                status='incomplete', jobs=jobs, started_at=now, baseline_missing=not base,
                requested_profile=profile)
    save(folder, data)
    for key, row in jobs.items():
        if row['status'] != 'pending':
            continue
        args = command(row['name'], profile == 'weekly')
        print('Running', key, flush=True)
        dest = folder / key
        with (folder / (key+'.log')).open('w') as log:
            result = subprocess.run([sys.executable, '-B', *args, '--output', dest], cwd=root,
                                    stdout=log, stderr=subprocess.STDOUT)
        row.update(status='failed', exit=result.returncode)
        try:
            child = json.loads((dest / 'summary.json').read_text())
            if not isinstance(child, dict):
                raise ValueError('invalid campaign report')
            if any(child.get(field) != data[field] for field in ('commit', 'tree')):
                row['error'] = 'campaign snapshot differs from the planned source; stopping suite'
                break
            name = row['name']
            expected = 'model-check' if name in SIM else 'backup-restore' if name == 'backup' else name.replace('_', '-')
            if child.get('campaign') != expected:
                raise ValueError('unexpected campaign')
            values = metrics(child)
            row['metrics'] = {'warnings': values['warnings']}
            if result.returncode or child.get('status') != 'passed':
                raise ValueError(child.get('error') or 'incomplete campaign')
            validate(name, child, profile == 'weekly')
            if name in INTERVAL_CASES:
                row['intervals'] = {case: dict(calls=len(e['rows']), pairs=e['pairs'], overlaps=e['overlaps'],
                                               controls=len(e['negative'])) for case, e in child['intervals'].items()}
            if name in CONTENTION:
                row['contention'] = child['contention']
            if name == 'fairness':
                row['rolling'] = rolling_summary(child['cases'])
            row.update(status='passed', metrics=values)
            if data['clean']:
                row['last_pass'] = data['commit']
        except (ValueError, OSError, KeyError, TypeError, AttributeError) as error:
            row['error'] = str(error)
        save(folder, data)
    data['status'] = 'failed' if any(j['status'] == 'failed' for j in jobs.values()) else 'passed' if selected else 'skipped'
    save(folder, data)
    print(folder / 'report.md', data['status'])
    return int(data['status'] == 'failed')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('profile', choices=['check', 'changed', 'nightly', 'weekly'])
    parser.add_argument('--base', help='Git commit to compare with the current worktree')
    parser.add_argument('--plan', action='store_true', help='show selection without running tests')
    parser.add_argument('--reports', type=Path, help='persistent directory outside the checkout')
    parser.add_argument('--only', nargs='+', choices=sorted(ALL), help='focused run instead of a full profile')
    args = parser.parse_args()
    print(f'{inventory(ROOT)} TLA+ files, {len(MODULES)} areas, {len(ALL)} campaigns')
    if args.profile == 'check':
        sys.exit(0)
    if args.profile == 'changed' and not args.base:
        parser.error('changed needs --base')
    if args.only and len(set(args.only)) != len(args.only):
        parser.error('duplicate campaign')
    if args.plan:
        base = history(ROOT, args.reports, args.profile, args.base)[0] if args.reports else args.base
        data = changes(ROOT, base or 'HEAD')
        data['baseline_missing'] = not base
        jobs = args.only or plan(args.profile, data['affected'])
        print(json.dumps(dict(**data, jobs=jobs, evidence_classes={name: EVIDENCE[name] for name in jobs}), indent=2))
        sys.exit(0)
    if not args.reports or args.reports.resolve().is_relative_to(ROOT):
        parser.error('choose --reports outside the repository')
    reports = args.reports.resolve()
    reports.mkdir(parents=True, exist_ok=True)
    with (reports / '.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        sys.exit(run(ROOT, reports, args.profile, args.base, args.only))
