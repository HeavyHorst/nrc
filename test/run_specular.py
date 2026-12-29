"""Plan or run the NRC Specular campaigns serially on Linux."""
import argparse
import ast
from datetime import datetime, timezone
import fcntl
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

import cyclic_simulation
import deep_simulation
import group_replay
import incremental_model
import io_intervals
import real_coverage
import run_cascade_model
import run_graph_model
import run_monitor_model
import run_retained_model
import run_system_model
import stream_intervals
import executor_replay
import progress_checks
from admission_replay import CYCLES, observations, schedule
from campaign_report import snapshot_index
from executor_reference import accepts
from model_hunts import ACTION_CHECKS, CAMPAIGNS, FAULTS, HUNTS, TEMPORAL_CHECKS
from property_delta import compare
from property_sources import ORDER, PAGES, PRIMARY, contracts, model_folder
from run_executor_model import (CASES, CONTENTION, EXECUTOR_CONTROLS, SERIAL, TRANSACTIONS,
                                archive_inputs, contention_cases, contention_control, contention_summary, merge, validate_rolling)
from model_coverage import inventory as action_inventory, rolling_summary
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

EXTRA_INPUTS = {
    'test/model_hunts.py': APP,
    'test/incremental_model.py': {'maintenance'},
    'test/maintenance_evidence.py': {'maintenance'},
    'test/retained_evidence.py': {'retained'},
    'test/sim_evidence.py': SIM,
    'test/peer_evidence.py': {'multi_client', 'repeat'},
    'test/tab_evidence.py': {'multi_tab'},
    'test/recovery_evidence.py': {'asset_recovery', 'browser_storage'},
    'test/system_evidence.py': {'shared_shard', 'system'},
    'test/client_evidence.py': {'browser_recovery', 'cli_recovery'},
    'test/run_browser_model.py': {'browser_recovery'},
    'test/run_cli_model.py': {'cli_recovery'},
    'test/storage_evidence.py': {'proxy_gc', 'monitoring'},
    'test/monitor_evidence.py': {'monitoring'},
    'test/model_check/sqlite_rollback/harness/fault.c': {'sqlite_crash', 'sqlite_rollback'},
    'test/run_proxy_gc_model.py': {'proxy_gc'},
    'test/executor_probes.py': {'sqlite_executor', 'admission', 'stream_return', 'group_commit', 'concurrent_groups'},
    'test/run_graph_model.py': {'graph', 'cascade'},
    'test/io_intervals.py': io_intervals.MODELS,
    'test/stream_intervals.py': {'sqlite_streams'},
    'test/model_check/duplex/harness/peer.odin': io_intervals.MODELS,
    'test/executor_replay.py': {'admission'},
    'test/deep_simulation.py': {'fairness', *cyclic_simulation.MODELS},
    'test/cyclic_simulation.py': set(cyclic_simulation.MODELS),
    'test/group_replay.py': {*group_replay.PLANS, *CONTENTION},
    'test/progress_checks.py': {'admission', 'group_commit'},
}

APPLICATION_CHECKS = {
    'system': run_system_model, 'graph': run_graph_model, 'cascade': run_cascade_model,
    'monitoring': run_monitor_model, 'retained': run_retained_model,
}

# Application timeboxes supplement the scenario replays, not every internal step.
INTERVAL_CASES = {
    **{name: (dict.fromkeys(CASES[name], 2), io_intervals.CONTROLS) for name in io_intervals.MODELS},
    'sqlite_streams': ({'sqlite_streams': 17}, stream_intervals.CONTROLS),
    'system': ({f'system{i}': 8 for i in range(1, 5)}, {'timing', 'result', 'prefix'}),
    'monitoring': ({'incident3': 5, 'incident4': 5}, {'response', 'final', 'timing'}),
    'retained': ({'retained5': 3, 'expiry': 3, 'retained6': 6, 'retained8': 6}, {'response', 'final', 'timing'}),
    'graph': ({'graphRace': 4}, {'reply', 'state', 'time'}),
    'cascade': ({'cascadeRace': 5}, {'reply', 'state', 'time'}),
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
    'maintenance': 'Maintenance Pressure Admission Blend Flow Update',
    **{name: 'MC Match base' for name in LINUX},
    'admission': 'MC Match base ProgressMC', 'group_commit': 'MC Match base ProgressMC',
    'fairness': 'MC Match base Deep',
    'sqlite_executor': 'MC Match Trace base', 'sqlite_transactions': 'MC Match Trace base',
    'close_reuse': 'MC Match', 'event_loop': 'MC Match',
    'starvation': 'MC Match Scheduler Cyclic ProgressMC', 'rearm': 'MC Match base Cyclic ProgressMC',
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
    if PRIMARY.keys() != ALL - {'sqlite_executor', 'maintenance', *CAMPAIGNS}:
        raise ValueError('Review campaign source contracts')
    if real_coverage.APPLICATION.keys() != APP:
        raise ValueError('Review application action coverage')
    for name in ALL:
        rules = contracts(root, name, CASES.get(name))
        if name in APP:
            if not dict(real_coverage.model_actions(name)):
                raise ValueError(f'{name}: missing application actions')
            configs = app_configs(name, lambda path: (root/path).read_text())
            if name != 'maintenance' and not rules.keys() <= set(configs[PRIMARY[name][0]].split()):
                raise ValueError(f'{name}: guarantee missing from search')
    return len(expected)


def affected(path):
    if path in EXTRA_INPUTS:
        return EXTRA_INPUTS[path]
    if path == 'test/admission_replay.py':
        return {'maintenance'}
    if path in ('test/property_sources.py', 'test/property_delta.py', 'test/real_coverage.py'):
        return ALL
    for name in CAMPAIGNS:
        if path == f'test/{name}_contract.py':
            return {name}
    if path == 'test/executor_reference.py':
        return {'sqlite_executor'}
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

# Review questions, not claims of coverage. Include the checked-in configuration
# and literal TLC checks assembled by application runners in the same snapshot.
QUESTIONS = {
    'SQL write': 'Which writes commit together, and what can a reader see after rollback?',
    'protocol': 'Which identities, revisions and replies must the trace preserve?',
    'queue': 'Who owns the credit until release, and what orders delivery and wakeup?',
    'state': 'Which transitions are terminal, and can a retry repeat their effects?',
    'shared or unmapped': 'Does this change the model boundary or require a new observation?',
    'model input': 'Did bounds, instrumentation or acceptance criteria change?',
    'implementation': 'Do the current scenarios still exercise this path?',
}


def model_sources(name):
    sources = [command(name)[0]]
    sources.extend(path for path, campaigns in EXTRA_INPUTS.items() if name in campaigns and path not in sources)
    sources.extend(['test/property_sources.py', 'test/property_delta.py', 'test/real_coverage.py'])
    if name in CAMPAIGNS:
        sources.append(f'test/{name}_contract.py')
    if name in LINUX:
        sources += [f'test/model_check/{name}/', 'test/model_coverage.py', 'test/model_hunts.py']
        sources += ['test/model_check/sqlite_executor/spec/'+f for f in ('Trace.cfg', 'Search.cfg', 'Trace.tla')]
        if name not in {'sqlite_crash', 'duplex', 'recovery'}:
            sources.append('test/model_check/sqlite_executor/harness/probe.odin')
        sources += {
            'sqlite_executor': ['test/model_check/sqlite_transactions/', 'test/executor_reference.py'],
            'sqlite_crash': ['test/crash_probes.py'], 'group_commit': ['test/group_probes.py'],
            'concurrent_groups': ['test/group_probes.py', 'test/model_check/group_commit/harness/'],
            'rearm': ['test/model_check/wakeup/harness/'], 'recovery': ['test/model_check/duplex/harness/'],
            'starvation': ['test/model_check/event_loop/harness/'],
        }.get(name, [])
        if name in {'event_loop', 'starvation'}:
            sources += ['test/model_check/budget/'+p for p in ('harness/', 'spec/base.tla', 'spec/Match.tla')]
    elif name in CLIENT:
        modules = ['Clients', 'Mutations'] if name == 'multi_client' else [name.title()]
        sources += [f'test/model_check/multi_client/spec/{m}.tla' for m in modules]
        if name not in {'guarded', 'envelope'}:
            probes = ['probe', 'mutations'] if name == 'multi_client' else [name]
            sources += [f'test/model_check/multi_client/{p}.mjs' for p in probes]
    elif name in {'browser_storage', 'browser_recovery'}:
        module, probe = ('BrowserStorage', 'storage') if name == 'browser_storage' else ('MC', 'probe')
        sources += [f'test/model_check/browser_recovery/spec/{module}.tla', f'test/model_check/browser_recovery/{probe}.mjs']
        if name == 'browser_recovery':
            sources.append('test/model_check/browser_recovery/file_steps.mjs')
    elif name in {'proxy_gc', 'cli_recovery'}:
        modules = ('DurableUpload GCCrashes StorageRetry Staging ProxyGC' if name == 'proxy_gc'
                   else 'Recovery Assets Tickets MultiFile Retries Combined Records')
        sources += [f'test/model_check/cli_recovery/spec/{m}.tla' for m in modules.split()]
        sources.append('test/model_check/cli_recovery/gc_probe.odin.in')
        if name == 'proxy_gc':
            sources += ['test/model_check/cli_recovery/'+p for p in ('durable_test.go.in', 'proxy_test.go.in')]
            sources += ['test/durable_upload.py', 'test/gc_crashes.py', 'test/storage_retry.py',
                        'test/e2e/proxy_gc_test.go', 'test/e2e/cli_retries_test.go']
        else:
            sources.append('test/model_check/cli_recovery/cli_upload_test.go.in')
            sources += [f'test/e2e/cli_{part}_test.go' for part in ('recovery', 'recovery_steps', 'records', 'multifile', 'retries')]
    else:
        sources.append(f'test/model_check/{name}/')
    if name in STORAGE:
        sources.append('test/run_cli_recovery.py')
    if name in {'asset_recovery', 'envelope'}:
        sources.append('test/e2e/operation_test.go')
    if name in {'boundary', 'repeat'}:
        sources.append('test/model_check/multi_client/cascade.mjs')
    if name in {'maintenance', 'system', 'shared_shard'}:
        sources.append('test/e2e/maintenance_model_test.go')
    if name == 'maintenance':
        sources += [f'test/e2e/maintenance_{part}_test.go' for part in ('load', 'blend', 'stream')]
    if name == 'retained':
        sources.append('test/e2e/retained_model_test.go')
    if name == 'monitoring':
        sources += [f'test/e2e/monitor_{part}_test.go' for part in ('model', 'commit', 'race')]
        sources += ['sqlite_monitoring_test.odin', 'sqlite_monitoring_overflow_test.odin']
    if name == 'system':
        sources.append('test/e2e/system_model_test.go')
    if name == 'shared_shard':
        sources.extend(['test/e2e/shared_shard_test.go', 'test/e2e/shared_load_test.go'])
    if name in APP - {'asset_recovery', 'browser_recovery'}:
        sources.append('test/run_browser_recovery.py')
    if name == 'browser_storage':
        sources.append('test/browser_storage_contract.py')
    if name in {'maintenance', 'shared_shard'}:
        sources.extend(['test/maintenance_load.py', 'test/maintenance_mix.py', 'test/admission_replay.py',
                        'worker_db_test.odin'] if name == 'maintenance' else ['test/shared_load.py'])
    if name in INTERVAL_CASES:
        sources.append('test/interval_replay.py')
    return sources


def model_review(git, base, tree, paths, review):
    result = {}
    for path in paths:
        for name in sorted(affected(path)):
            result.setdefault(name, set()).update(review.get(path) or [
                'model input' if path.startswith('test/') else 'implementation'])
    for name, reasons in result.items():
        inputs = model_sources(name)
        modules = git('ls-tree', '-r', '--name-only', tree, '--', *inputs).splitlines()

        def checks(ref):
            files = git('ls-tree', '-r', '--name-only', ref, '--', *inputs).splitlines()
            names = set()
            for file in files:
                if not file.endswith('.cfg') and not (name in APP and file == command(name)[0]):
                    continue
                text = git('show', f'{ref}:{file}').replace('\\n', '\n')
                for kind, group in re.findall(r'\b(INVARIANTS?|PROPERTY|PROPERTIES)[ \t]+([\w \t]+)', text):
                    label = 'property' if kind.startswith('PROP') else 'invariant'
                    names.update(f'{file}:{label}:{item}' for item in group.split())
            return names
        before, after = checks(base), checks(tree)
        result[name] = dict(questions=[QUESTIONS[r] for r in sorted(reasons)],
                            modules=sorted(p for p in modules if p.endswith('.tla')),
                            changed_modules=sorted(p for p in paths if p.endswith('.tla') and p.startswith(tuple(inputs))),
                            checks=sorted(after), removed=sorted(before-after), added=sorted(after-before))
    return result


def positive_configs(source, local=False):
    # Only five-argument bfs calls are positive searches. The sixth argument
    # names the expected violation for replays, reachability and mutants.
    tree = ast.parse(source)
    if not local and (not any(isinstance(node, ast.ImportFrom) and node.module == 'run_browser_recovery'
                              and any(alias.name == 'CFG' and not alias.asname for alias in node.names)
                              for node in tree.body) or any(isinstance(node, ast.Name) and node.id == 'CFG'
                              and isinstance(node.ctx, ast.Store) for node in ast.walk(tree))):
        raise ValueError('Review CFG provider or local override')
    calls = sorted((c for c in ast.walk(tree) if isinstance(c, ast.Call) and isinstance(c.func, ast.Name)
                    and c.func.id == 'bfs' and len(c.args) == 5), key=lambda c: c.lineno)
    if any(c.keywords for c in calls):
        raise ValueError('Review BFS keyword arguments')
    return [ast.unparse(c.args[2]) for c in calls]


def app_configs(name, read):
    # Recover the positive BFS lists without executing code from a historical tree.
    # Reject unknown templates instead of falling back to the current checks.
    source = read('test/run_cli_recovery.py' if name in STORAGE else command(name)[0])
    provider = source if name == 'asset_recovery' else read('test/run_browser_recovery.py')
    graph = ast.parse(provider)
    definitions = [node for node in graph.body if isinstance(node, ast.Assign)
                   and any(isinstance(t, ast.Name) and t.id == 'CFG' for t in node.targets)]
    if (len(definitions) != 1 or ast.literal_eval(definitions[0].value) != 'INIT Init\nNEXT Next\n'
            or sum(isinstance(n, ast.Name) and n.id == 'CFG' and isinstance(n.ctx, ast.Store)
                   for n in ast.walk(graph)) != 1):
        raise ValueError('Review application graph configuration')
    calls = positive_configs(source, local=name in ('asset_recovery', 'browser_recovery'))
    if name in STORAGE:
        if calls != [r"CFG + f'INVARIANTS {invariants}\n'"]:
            raise ValueError('Review storage search')
        modules = {'backup': 'BackupPublish BackupRestore RestoreGate', 'browser_storage': 'BrowserStorage',
                   'cli_recovery': 'Recovery Combined Retries MultiFile Assets Tickets',
                   'proxy_gc': 'ProxyGC Staging StorageRetry DurableUpload GCCrashes'}[name]
        configs = {}
        for module in modules.split():
            helper = {'BrowserStorage': 'browser_storage_contract', 'StorageRetry': 'storage_retry',
                      'DurableUpload': 'durable_upload', 'GCCrashes': 'gc_crashes'}.get(module)
            if helper:
                text = read(f'test/{helper}.py')
            elif module in ('Assets', 'Tickets'):
                base, = re.findall(r"invariants = '([\w ]+ )'", source)
                assets, tickets = re.findall(r"invariants \+= '([\w ]+)'", source)
                configs[module] = base + (assets if module == 'Assets' else tickets)
                continue
            else:
                text = source.split(f"family == '{module}':")[1].split('elif family')[0].split('\n    else:')[0]
            configs[module], = re.findall(r"invariants = '([\w ]+)'", text)
        return configs
    if name == 'multi_tab':
        pairs = re.findall(r"\('(Comments|Contest|Files)', '([\w ]+)', (?:None|'\w+')\)", source)
        if len(pairs) != 3 or len(dict(pairs)) != 3 or calls != [r"CFG + 'INVARIANTS ' + checks + '\n'"]:
            raise ValueError('Review tab checks')
        return dict(pairs)
    if name == 'maintenance':
        suffix = r'INVARIANT NoRefill\n' if 'INVARIANT NoRefill' in source else ''
        if (calls != ["model.with_suffix('.cfg').read_text()", rf"config + 'TRUE\n{suffix}'", rf"config + 'FALSE\n{suffix}'"]
                or positive_configs(read('test/maintenance_load.py')) != ['CFG + invariants']
                or positive_configs(read('test/maintenance_mix.py')) != [r"CFG + 'INVARIANTS ' + invariants + '\n'"]
                or r"common = 'SPECIFICATION Spec\nCHECK_DEADLOCK FALSE\nPROPERTY Progress\nCONSTANTS '" not in source
                or re.findall(r"config = common\+'([^']+)'", source) != [
                    'BytePressure = FALSE FrameReserve = FALSE RetryOnRelease = ',
                    'BytePressure = TRUE RetryOnRelease = TRUE FrameReserve = ']):
            raise ValueError('Review maintenance searches')
        pressure, = re.findall(r'INVARIANTS ([\w ]+)\\n', read('test/maintenance_load.py'))
        pairs = re.findall(r"\('(Blend|Flow)', '([\w ]+)'\)", read('test/maintenance_mix.py'))
        if set(dict(pairs)) != {'Blend', 'Flow'}:
            raise ValueError('Review mixed load checks')
        return dict(pairs, Pressure=pressure)
    modules = {'asset_recovery': ['Writes', 'MC'], 'multi_client': ['Clients', 'Mutations']}.get(name, [PRIMARY[name][0]])
    if name == 'browser_recovery':
        calls.remove(r"'INIT Start\nNEXT Advance\nINVARIANT Missing\n'")
    if name == 'monitoring':
        modules = MODULES[name].split()
        calls = [calls[0], *([calls[1]] * (len(modules)-1))] if len(calls) == 2 else []
    if name == 'shared_shard':
        modules.append('Load')
        calls.extend(positive_configs(read('test/shared_load.py')))
    configs = {}
    for module, expr in zip(modules, calls, strict=True):
        match = re.fullmatch(r"CFG \+ 'INVARIANTS? ([\w ]+)\\n'", expr)
        if not match:
            raise ValueError(f'Review {module} search: {expr}')
        configs[module] = match[1]
    return configs


def relations(delta):
    result = {f'{kind}.{key}': row['relation'] for kind in ('invariants', 'actions', 'temporal')
              for key, row in delta.get(kind, {}).items()}
    if delta.get('fairness'):
        result['fairness'] = delta['fairness']['relation']
    return result


def property_changes(git, before, tree, paths, selected, scratch, required=None, prior_cases=()):
    # Use the same disposable trees as the plan, including uncommitted helpers.
    if required:
        paths = git('diff', '--no-renames', '--name-only', '-z', before, tree, '--').split('\0')
    result = {}
    for name in sorted(ALL.intersection(selected)):
        module = MODELS[name][0] if name in SIM else 'Maintenance' if name == 'maintenance' else 'MC'
        prefix = model_folder(name)
        # Local EXTENDS dependencies can change without a change to the root.
        inputs = tuple(model_sources(name))
        tx = 'test/model_check/sqlite_transactions/spec/'
        if name == 'sqlite_executor' and (any(p.startswith(tx) for p in paths)
                                          or any(k.startswith('transactions/') for k in prior_cases)):
            folders = [scratch/name/side/'transactions' for side in ('old', 'new')]
            for dest, ref in zip(folders, (before, tree)):
                dest.mkdir(parents=True)
                for path in git('ls-tree', '--name-only', ref, '--', tx).splitlines():
                    if path.endswith(('.cfg', '.tla')):
                        (dest/Path(path).name).write_text(git('show', f'{ref}:{path}'))
            result[name] = {f'transactions/{cfg}': compare(*folders, 'MC', *(p/(cfg+'.cfg') for p in folders))
                            for cfg in ('MC', 'Pair')}
        touched = {p for p in paths if p.startswith(inputs) and (p == prefix+module+'.cfg' or
                   (name == 'rearm' and p == prefix+'Ordinary.cfg') or
                   (p.startswith(prefix) and p.endswith('.tla')) or
                   (name == 'event_loop' and p.startswith('test/model_check/budget/spec/')))}
        runner_change = name in APP and any(p.startswith(inputs) and p.endswith('.py') and
                        p not in ('test/property_sources.py', 'test/property_delta.py') for p in paths)
        if not (touched or required == name or runner_change):
            continue
        restored = required == name and not touched
        folders = [scratch/name/side for side in ('old', 'new')]
        configs = []
        for dest, ref in zip(folders, (before, tree)):
            dest.mkdir(parents=True, exist_ok=True)
            for path in git('ls-tree', '--name-only', ref, '--', prefix).splitlines():
                if path.endswith(('.cfg', '.tla')):
                    (dest/Path(path).name).write_text(git('show', f'{ref}:{path}'))
            if name == 'event_loop':
                for src, target in [('base', 'base'), ('Match', 'Budget')]:
                    path = f'test/model_check/budget/spec/{src}.tla'
                    if git('ls-tree', ref, '--', path):
                        (dest/(target+'.tla')).write_text(git('show', f'{ref}:{path}').replace('MODULE Match', 'MODULE Budget'))
            if name in APP and git('ls-tree', ref, '--', prefix):
                try:
                    cfg = app_configs(name, lambda path: git('show', f'{ref}:{path}'))
                except (ValueError, IndexError, SyntaxError, subprocess.CalledProcessError) as exc:
                    result[name] = {'search': dict(status='unsupported', reason=f'Review search configuration: {exc}')}
                    break
                configs.append(cfg)
                for key, checks in cfg.items():
                    (dest/(key+'.cfg')).write_text('INIT Init\nNEXT Next\nINVARIANTS '+checks+'\n')
            if name == 'maintenance' and ref == before and not (dest/'Maintenance.cfg').exists():
                # Before the checked-in config the runner supplied this list inline.
                source = (git('show', f'{ref}:test/run_maintenance_model.py') if
                          git('ls-tree', ref, '--', 'test/run_maintenance_model.py') else '')
                checks = re.findall(r"CFG\+'INVARIANTS ([\w ]+)\\n', output, 'search'", source)
                if len(checks) == 1:
                    (dest/'Maintenance.cfg').write_text('INIT Init\nNEXT Next\nINVARIANTS '+checks[0]+'\n')
        if name in APP and name in result:
            continue
        runs = result.get(name, {})
        if name in APP:
            for key in sorted(set().union(*configs)):
                if (key in prior_cases or prefix+key+'.tla' in touched or prefix+'Records.tla' in touched
                        or len(configs) != 2 or configs[0].get(key) != configs[1].get(key)):
                    runs[key] = compare(*folders, key)
            if name == 'maintenance' and ('Admission' in prior_cases or prefix+'Admission.tla' in touched
                                          or 'test/run_maintenance_model.py' in paths):
                for key, pressure in [('Admission', 'FALSE'), ('Bytes', 'TRUE')]:
                    for dest, ref in zip(folders, (before, tree)):
                        runner = git('show', f'{ref}:test/run_maintenance_model.py')
                        invariant = 'INVARIANT NoRefill\n' if 'INVARIANT NoRefill' in runner else ''
                        (dest/'Admission.cfg').write_text('SPECIFICATION Spec\nPROPERTY Progress\n'+invariant+
                            f'CONSTANT BytePressure = {pressure}\nCONSTANT FrameReserve = FALSE\nCONSTANT RetryOnRelease = TRUE\n')
                    runs[key] = compare(*folders, 'Admission')
            if runs:
                result[name] = runs
            if name != 'maintenance' or not ('search' in prior_cases or touched & {prefix+'Maintenance.tla', prefix+'Maintenance.cfg'}):
                continue
        if name == 'sqlite_executor' and not touched and runs and not set(prior_cases).intersection(CASES[name]):
            continue
        if name == 'rearm':
            runs['ordinary'] = compare(*folders, 'MC', *(p/'Ordinary.cfg' for p in folders))
        result[name] = runs
        for mode, case in enumerate(CASES.get(name, ['search'])):
            if module == 'MC':
                for dest in folders:
                    cfg = dest/'MC.cfg'
                    if not cfg.exists() or 'CONSTANT Mode = 0' not in cfg.read_text():
                        runs[case] = dict(status='unsupported', reason='expected executor Mode = 0 template')
                        break
                    (dest/'mode.cfg').write_text(cfg.read_text().replace('Mode = 0', f'Mode = {mode}'))
                if case in runs:
                    break
                runs[case] = compare(*folders, module, *(p/'mode.cfg' for p in folders))
            else:
                runs[case] = compare(*folders, module)
            if runs[case]['status'] != 'ok':
                break
            if restored:
                runs[case]['restored'] = True
    return result


def changes(root, base, *, failure=None, folder=None, only=None):
    with tempfile.TemporaryDirectory() as tmp:
        commit, tree, env = snapshot_index(root, Path(tmp), folder)

        def git(*args):
            return subprocess.check_output(['git', *args], cwd=root, env=env).decode(errors='surrogateescape')

        base = git('rev-parse', '--verify', '--end-of-options', base+'^{commit}').strip()
        # Reconstruct a dirty failed tree in the disposable index. The patch
        # may include untracked probes that never existed in the base commit.
        def restore(source):
            if source['tree'] == git('rev-parse', source['commit']+'^{tree}').strip():
                return source['tree']
            patch = folder.parent / source['run'] / 'source.patch'
            git('read-tree', source['commit'])
            git('apply', '--cached', '--binary', str(patch))
            if git('write-tree').strip() != source['tree']:
                raise ValueError('archived source differs from failed tree')
            return source['tree']

        before = restore(failure) if failure else git('rev-parse', base+'^{tree}').strip()
        diff = ['diff', '--no-renames', '--no-ext-diff', '--no-textconv', '--no-color']
        paths = git(*diff, '--name-only', '-z', before, tree, '--').split('\0')[:-1]
        review = {}
        selected = set()
        for path in paths:
            jobs = affected(path)
            selected.update(jobs)
            if not jobs or path.startswith('test/') or path.endswith(('_test.odin', '_test.go', '.test.mjs')):
                continue
            lines = git(*diff, '-U0', before, tree, '--', ':(literal)'+path).splitlines()
            delta = '\n'.join(line[1:] for line in lines if line.startswith(('+', '-')) and not line.startswith(('+++ ', '--- ')))
            signals = [name for name, pattern in SIGNALS.items() if re.search(pattern, delta, re.I)]
            if jobs == ALL:
                signals.append('shared or unmapped')
            if signals:
                review[path] = signals
        # Implementation edits are relative to the failed snapshot. A pending
        # property review must instead keep its original (possibly dirty) graph.
        origin = dict(commit=base, tree=before, run=failure['run'] if failure else None)
        required = None
        if failure and 'delta_base' in failure:
            origin = failure['delta_base']
            restore(origin)
            required = only[0]
        prior_cases = failure.get('delta_cases', []) if required else []
        deltas = property_changes(git, origin['tree'], tree, paths, only or selected, Path(tmp), required, prior_cases) if folder else {}
        reviews = {}
        for name, runs in deltas.items():
            # Witness order can vary. Bind review to the exact source inputs
            # and per-mode verdicts, rather than the first BFS path returned.
            files = git('ls-tree', '-r', tree, '--', *model_sources(name))
            verdicts = {case: [d['status'], d.get('added'), d.get('removed'), d.get('not_compared'),
                               relations(d)]
                        for case, d in runs.items()}
            signature = json.dumps([name, origin['tree'], files, verdicts], sort_keys=True)
            reviews[name] = hashlib.sha256(signature.encode()).hexdigest()
        return dict(commit=commit, tree=tree, clean=tree == git('rev-parse', commit+'^{tree}').strip(),
                    pressure_inputs=[incremental_model.inputs(git, ref) for ref in (before, tree)],
                    property_deltas=deltas, delta_base=origin, review_keys=reviews, base_tree=before,
                    base=base, paths=paths, affected=sorted(selected), review=review,
                    model_review=model_review(git, before, tree, paths, review))


WEEKLY_REPEATS = ['sqlite_executor', 'sqlite_crash', 'monitoring']


def plan(profile, selected):
    jobs = sorted(selected if profile == 'changed' else ALL)
    if profile == 'weekly':
        jobs += WEEKLY_REPEATS
    return jobs


def weekly_receipt(folder, key, row):
    # Bind the accepted verdict to this label (including repeats) and its raw evidence.
    # JSON turns integer simulation seeds into strings; sort only after that conversion.
    serialized = json.loads(json.dumps(row))
    digest = hashlib.sha256(json.dumps([folder.name, key, serialized], sort_keys=True).encode())
    for path in [folder/(key+'.log'), *sorted((folder/key).rglob('*'))]:
        if path.is_file():
            digest.update(str(path.relative_to(folder)).encode() + b'\0')
            digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def resume_weekly(reports, data):
    for path in sorted(reports.glob('*/summary.json'), reverse=True):
        try:
            old = json.loads(path.read_text())
            if not isinstance(old, dict) or old.get('suite') != 'nrc-specular' or old.get('profile') != 'weekly':
                continue
            # Never revive an older week after another full run has superseded it.
            if (old['status'] != 'incomplete' or old['started_at'] != path.parent.name or
                    any(old[field] != data[field] for field in ('commit', 'tree', 'clean', 'base', 'base_tree',
                                                               'requested_profile', 'review_keys', 'baseline_missing')) or
                    list(old['jobs']) != list(data['jobs'])):
                return
            # record() publishes findings before save() checkpoints the job. Never
            # move the evidence out from under an already durable failure.
            recorded = {event['job'] for finding in data['findings'].values() for event in finding['history']
                        if event['run'] == path.parent.name and 'error' in event}
            for key, row in old['jobs'].items():
                if row['name'] != data['jobs'][key]['name'] or (key in recorded) != (row['status'] == 'failed'):
                    return
                if row['status'] == 'pending':
                    continue
                if (row['status'] not in ('passed', 'failed') or
                        old['receipts'][key] != weekly_receipt(path.parent, key, row)):
                    return
            return path.parent, old
        except (OSError, ValueError, KeyError, TypeError) as error:
            print(f'Cannot resume {path}: {error}', file=sys.stderr)
            return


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
             '- `scenario-with-intervals`: also linearize selected calls, not the entire scenario. See counts below.',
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
    lines += ['', '## Real action coverage', '',
              'Only passed jobs count. Target: 90% per model. A missing measurement is not a pass.', '']
    for key, row in data['jobs'].items():
        if row['status'] == 'passed' and 'real_coverage' in row:
            audit = row['real_coverage']
            lines.append(f"- {key}: {audit['headline']}. See [action evidence and gaps]({key}/real-coverage.json).")
    lines += ['', '## Executor checks', '']
    for key, row in data['jobs'].items():
        if row['status'] != 'passed':
            continue
        if 'contention' in row:
            race = row['contention']
            lines.append(f"- {key}: {race['overlapping']}/{race['attempts']} focused pairs overlapped "
                         f"({', '.join(race['outcomes'])}). Excluded from baseline overlap.")
        if 'progress' in row:
            lines.append(f"- {key}: {row['progress']} finite modes completed under weak fairness. "
                         f"Relaxing fairness at {row['stalled']} produced a stalled cycle.")
        if 'two_waves' in row:
            waves = row['two_waves']
            lines.append(f"- {key}: SQL windows overlapped in {waves['within_round_ratio']:.1%} of all "
                         f"writer/reader pairs within {waves['trials']} controlled two-wave rounds. Excluded from baseline overlap.")
        if 'executor_replay' in row:
            for rule, step in row['executor_replay'].items():
                lines.append(f'- {key}/{rule}: only the mutated executor reproduced the violation at attempt {step}.')
            orders = row['release_orders']
            lines.append(f"- {key}: replayed {orders['orders']} release orders, {orders['divergences']} mutant differences, "
                         f"{len(orders['regressions'])} minimal reproductions.")
        if 'incremental' in row:
            change = row['incremental']
            lines.append(f"- {key}/Pressure: {change['disposition']}. {change['reason']}.")
            if 'checks' in change:
                lines.append('  Full, focused and open views passed. The late retry violated FirstRelease.')
        if 'worker_plan' in row:
            lines.append(f"- {key}: worker actions per TLC plan: {row['worker_plan']}. Each altered result was rejected.")
        if 'samples' in row:
            lines.append(f"- {key}: {len(row['samples'])} random TLC samples, {sum(row['samples'].values())} "
                         'observed transitions. Samples are excluded from exhaustive state counts.')
    lines += ['', '## Instrumentation review', '']
    if data['baseline_missing']:
        lines.append('No prior clean full run available. Only local changes were compared with HEAD.')
    for path, reasons in data['review'].items():
        lines.append(f"- `{path}`: {', '.join(reasons)}. Review: {', '.join(sorted(affected(path)))}.")
    for name, scope in data['model_review'].items():
        lines.append(f"- {name}: {' '.join(scope['questions'])} Modules: {', '.join(scope['modules'])}. "
                     f"Changed modules: {', '.join(scope['changed_modules']) or 'none'}. "
                     f"Added: {', '.join(scope['added']) or 'none'}. "
                     f"Removed: {', '.join(scope['removed']) or 'none'}.")
    lines += ['', '## Findings and revalidation', '']
    for name, runs in data['property_deltas'].items():
        for case, delta in runs.items():
            changes = [f'{key}: {value}' for key, value in relations(delta).items() if value != 'equivalent']
            changes.extend('Review: '+item for item in delta.get('not_compared', []))
            lines.append(f"- {name}/{case}: {delta['status']}. {', '.join(changes)} See property_deltas in summary.json.")
    for key, finding in data['findings'].items():
        lines.append(f"- `{key}` {finding['campaign']}: {finding['status']} ({finding['last_run']})")
    if 'repair' in data:
        lines.append(f"- Rechecking `{data['repair']['id']}`: {data['repair']['reason']}")
    for name, row in data['jobs'].items():
        if 'diagnosis' in row:
            lines.append(f"- {name}/{row['diagnosis']['stage']}: {row['diagnosis']['next']}")
        for pressure, result in row.get('confirmed', {}).items():
            lines.append(f"- {pressure}: admitted on release {result['first_admission']}; historical mutant missed "
                         f"{result['missed_releases']} releases across {result['cycles']} cycles per configuration.")
        if 'comparison' in row:
            lines.append(f"- {name}: independent executor model agreed on {len(row['comparison'])} histories.")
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
        complete = old['status'] == 'passed' and old['profile'] in ('nightly', 'weekly')
        if old['profile'] == 'weekly':
            # A week predating receipts cannot certify a complete, intact archive.
            required = {name: name for name in ALL}
            required.update({name+'_repeat': name for name in WEEKLY_REPEATS})
            for key, name in required.items():
                if key in previous and (base or not complete):
                    continue
                try:
                    row = old['jobs'][key]
                    if (row['name'] != name or row['status'] != 'passed' or
                            old['receipts'][key] != weekly_receipt(path.parent, key, row)):
                        complete = False
                        continue
                except (KeyError, TypeError, OSError):
                    complete = False
                    continue
                if key not in SIM or profile == 'weekly':
                    previous.setdefault(key, old['commit'])
            if not base and complete:
                base = old['commit']
            continue
        if not base and complete and all(old['jobs'].get(key, {}).get('status') == 'passed' for key in ALL):
            base = old['commit']
        for key, row in old['jobs'].items():
            if key in SIM and (old.get('requested_profile') == 'weekly') != (profile == 'weekly'):
                continue
            if row['status'] == 'passed':
                previous.setdefault(key, old['commit'])
    return base, previous


def check_actions(name, child):
    # Use the expected dispatch, not just the events present in this run.
    expected = action_inventory(name)
    reached = {op for case in child['cases'].values() if case.get('replay')
               for op, count in case['actions'].items() if type(count) is int and count > 0}
    coverage = child['coverage']
    if (reached != expected.keys() or coverage['missing'] or coverage['reached'] != len(expected)
            or coverage['denominator'] != len(expected) or coverage['sampled'] != sum(map(bool, expected.values()))):
        raise ValueError(f'incomplete replay action coverage: {name}: {sorted(expected.keys() ^ reached)}')


def check_contention(name, child, dest):
    for trial, (mode, label) in enumerate(contention_cases(name), len(CASES[name])):
        logs, measured = merge(dest/'traces', trial, name)
        group_replay.validate_replay(name, dest, mode, label, logs)
        contention_control(name, mode, logs, measured)
        if any(child['cases'][label][k] != v for k, v in measured.items()):
            raise ValueError(f'contention measurements differ from raw trace: {label}')
        group_replay.validate_replay(name, dest, mode, label+'_contention', logs, negative=True)


def check_progress(name, evidence, dest):
    observed = progress_checks.run(None, ROOT/'test/model_check'/name/'spec', dest)
    if evidence != observed or len(observed['fair']) != len(CASES[name]):
        raise ValueError(f'progress report differs from TLC evidence: {name}')


def confirm_executor(dest, evidence):
    if evidence.keys() != executor_replay.ORIGINAL.keys():
        raise ValueError('missing executor schedules')
    for rule, original in executor_replay.ORIGINAL.items():
        case = evidence[rule]
        trace = json.loads((dest/f'mutant_{rule}.log.trace.json').read_text())
        plan, reasons = executor_replay.schedule(trace, rule)
        if (plan != json.loads((dest/f'{rule}.schedule.json').read_text()) or plan != case['bounds']
                or reasons != case['witness_status'] or case['divergence'] != len(original)
                or original[:-1] != reasons[:-1] or original[-1] == reasons[-1]):
            raise ValueError(f'executor schedule differs from TLC: {rule}')
        for version, statuses in [('original', original), ('mutant', reasons)]:
            rows = executor_replay.observations(dest/f'replay_{rule}_{version}', plan, statuses)
            if rows != case[version]['observations']:
                raise ValueError(f'executor replay differs from observed submissions: {rule}/{version}')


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
            if name in io_intervals.MODELS:
                io_intervals.validate_rows(name, case, rows, order)
            if name == 'sqlite_streams':
                stream_intervals.validate(evidence)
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
        if not model.get('linux'):
            raise ValueError('missing independent Linux witness')
        return
    if name in LINUX:
        if name == 'sqlite_executor' and child['transactions']['pairs']['target_met'] is not True:
            raise ValueError('insufficient transaction pair coverage')
        if name == 'sqlite_executor' and child['transactions']['contended']['target_met'] is not True:
            raise ValueError('insufficient four-job contention coverage')
        if name == 'sqlite_executor':
            if child['transactions'].get('two_waves', {}).get('target_met') is not True:
                raise ValueError('insufficient two-wave SQL overlap')
            expected = {**dict.fromkeys(('Search_'+case for case in CASES[name]), True),
                        **dict.fromkeys(EXECUTOR_CONTROLS, False)}
            if (set(child['trace_negatives']) != EXECUTOR_CONTROLS.keys() or child['comparison'].keys() != expected.keys()
                    or any(child['comparison'][k] is not value for k, value in expected.items())):
                raise ValueError('incomplete independent executor comparison')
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
            for batch in ('windows', 'pairs', 'contended', 'two_waves'):
                if not tx[batch]['replay']:
                    raise ValueError(f'missing transaction replay: {batch}')
            exhausted(tx['pairs']['exploration'])
        for key, block in blocks.items():
            if key in CAMPAIGNS:
                rules = CAMPAIGNS[key].RULES
                if block.get('model_mutations', {}).keys() != rules.keys():
                    raise ValueError(f'incomplete model mutations: {key}')
                if block.get('contracts') != contracts(ROOT, key, CASES[key]):
                    raise ValueError(f'incomplete contracts: {key}')
                for rule, witness in block['model_mutations'].items():
                    kind = 'action' if rule in ACTION_CHECKS else 'cycle' if rule in TEMPORAL_CHECKS else 'invariant'
                    if witness.get(kind) != rule or witness.get('witness_steps', 0) < 1:
                        raise ValueError(f'missing {key} {kind} witness: {rule}')
            if key == 'sqlite_executor':
                if set(block['contracts']) != ORDER.keys() or any(
                        block['model_mutations'][inv]['invariant'] != inv or
                        block['model_mutations'][inv]['witness_steps'] < 1 for inv in ORDER):
                    raise ValueError('missing executor invariant witness')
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
                     'concurrent_groups': 'shift_scope',
                     'admission': 'wrong_budget_owner', 'stream_return': 'swap_audiences', 'starvation': 'fresh_first'}.get(key)
            if fault and not block.get('odin_mutations', {}).get(fault):
                raise ValueError(f'missing implementation mutation: {fault}')
            if key in CAMPAIGNS and block['odin_mutations'][fault] != (['bytes'] if key == 'admission' else CASES[key]):
                raise ValueError(f'wrong implementation mutation cases: {fault}')
        if name in CONTENTION:
            for _, label in contention_cases(name):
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
    if name in ('monitoring', 'proxy_gc') and not child.get('storage'):
        raise ValueError('missing transition-local storage evidence')
    if name == 'maintenance' and child.get('maintenance_readings') != 1:
        raise ValueError('missing maintenance site readings')
    if name in ('shared_shard', 'system') and child.get('system_readings') != 1:
        raise ValueError('missing shard site readings')
    evidence = {'multi_client': 'peer_evidence', 'repeat': 'peer_evidence', 'multi_tab': 'tab_evidence',
                'retained': 'retained_evidence', 'cli_recovery': 'client_evidence',
                'asset_recovery': 'recovery_evidence', 'browser_storage': 'recovery_evidence'}
    if name in evidence and not child.get(evidence[name]):
        raise ValueError(f'{name}: missing transition-local readings')
    if name in ('boundary', 'envelope'):
        required = {'peer_receipt','fresh_history','complete_audience','sample','late_sample'} if name == 'boundary' else {'revision','attachment','saved_guard'}
        if not required <= child.get('negative', {}).keys():
            raise ValueError(f'{name}: missing action controls')
        for key in required:
            exhausted(child['negative'][key])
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
            stages = {'Commit', 'Lease', 'Overflow', 'Race'}
            cases = {f'{kind}{i}' for kind, count in dict(monitor=4, commit=2, lease=2, overflow=1, race=4).items()
                     for i in range(1, count+1)}
            disk = {case+'_disk' for case in cases} | {f'outbox{i}' for i in range(1, 5)}
            rejected = {case+'_reject' for case in cases} | {'outbox1_lease', 'outbox2_receipt', 'outbox3_queue', 'outbox4_retired'}
            controls = set('missing conflict snapshot lease revision human actor value action relabel retire inherited truncated suffix receipt'.split())
            controls.update(f'{case}_bad' for case in 'lease1 lease2 overflow1 race1 race3 race4 commit1 commit2'.split())
            hunts = dict.fromkeys(stages, 'Hunt') | {key: key for key in ('NoEarly', 'NoLate', 'RunFirst')}
            mutants = dict.fromkeys(stages, 'Safety') | dict(premature='Threshold', lost='Accounting',
                                                             duplicate='Accounting', wrong_end='FIFO', re_retire='Removed')
            if (block['stages'].keys() != stages or block['replays'].keys() != cases
                    or block['storage'].keys() != disk | rejected
                    or any(block['storage'][key].get('invariant') != 'Missing'
                           or block['storage'][key].get('witness_steps', 0) < 1 for key in disk)
                    or len(witnesses) != len(cases) or block['negative'].keys() != controls
                    or any(r.get('invariant') != 'Missing' for r in witnesses)
                    or {k: v.get('invariant') for k, v in block['hunts'].items()} != hunts
                    or {k: v.get('invariant') for k, v in block['mutants'].items()} != mutants
                    or any(r.get('witness_steps', 0) < 1 for r in [*block['hunts'].values(), *block['mutants'].values()])):
                raise ValueError('incomplete monitoring evidence')
            for key in rejected:
                exhausted(block['storage'][key])
            for result in [*block['stages'].values(), *block['negative'].values()]:
                exhausted(result)
        if name == 'asset_recovery':
            exhausted(block['mixed'])
        if name == 'retained':
            controls = {f'{kind}{i}' for kind in ('wrong', 'boundary') for i in range(1, 9)}
            mutants = dict(early='Durable', loss='Durable', pending='Once', replay='Once',
                           leave='Membership', expire='Retention', resurrect='Retention', pin='Pinned')
            if (set(block['replays']) != {f'chat{i}' for i in range(1, 9)} or len(witnesses) != 8
                    or {k: v.get('invariant') for k, v in block['mutants'].items()} != mutants
                    or {k: v.get('invariant') for k, v in block['hunts'].items()} !=
                       {'NoPeerFirst': 'NoPeerFirst', 'NoLeaveFirst': 'NoLeaveFirst'}
                    or any(v.get('witness_steps', 0) < 1 for v in [*block['mutants'].values(), *block['hunts'].values()])
                    or set(block['negative']) != controls | {'rebroadcast2', 'suffix4'}):
                raise ValueError('incomplete retained histories or controls')
            for result in block['negative'].values():
                exhausted(result)
        if name == 'maintenance':
            if set(block['contracts']) != PAGES.keys() | {'saturation', 'byte_saturation'}:
                raise ValueError('missing maintenance contract')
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


def findings(reports):
    path = reports / 'findings.json'
    return json.loads(path.read_text()) if path.exists() else {}


ADMISSION = {'slots': 'saturation.log.trace.json', 'bytes': 'byte_saturation.log.trace.json'}


def confirm_admission(dest, child, prior):
    # Compare the archived schedule, not TLC state numbers or source locations,
    # against the inputs and actual worker observations from the fresh builds.
    result = {}
    for pressure, filename in ADMISSION.items():
        case = child['admission_replay'][pressure]
        steps = schedule(dest/filename, pressure)
        if case['cycles'] != CYCLES or json.loads((dest/f'{pressure}.schedule.json').read_text()) != steps:
            raise ValueError(f'worker schedule differs from TLC: {pressure}')
        for path in prior:
            if path.name == filename and schedule(path, pressure) != steps:
                raise ValueError(f'archived schedule differs: {path}')
        for variant in ('fixed', 'historical'):
            build = case[variant]
            rows = observations(dest/build['log'], steps, pressure, variant == 'fixed')
            if rows != build['observations']:
                raise ValueError(f'worker report differs from observations: {pressure}/{variant}')
        result[pressure] = dict(cycles=CYCLES, first_admission=case['fixed']['observations'][-1]['released'],
                                missed_releases=case['historical']['observations'][-1]['released'])
    return result


def diagnose(dest, message):
    # Route evidence, not blame. Expected TLC violations (e.g. NoMatch) in
    # unrelated logs are positive witnesses, not evidence of a product defect.
    if 'snapshot differs' in message:
        return dict(stage='snapshot', next='Freeze the source and rerun before interpreting observations.')
    if 'insufficient contention' in message.lower():
        return dict(stage='coverage', next='Check available CPUs and rerun the whole cohort. Low overlap alone does not imply a functional failure.')
    if 'property delta' in message:
        return dict(stage='property', next='Justify each changed verdict against the source or restore the contract.')
    if 'worker transitions' in message or 'worker replay' in message or 'schedule differs' in message:
        return dict(stage='reproduction', next='Compare the first divergent worker observation with the schedule. Check gates and masked effects.')
    if dest.name in ('sqlite_executor', 'sqlite_executor_repeat') and ('disagreement' in message or 'Unexpected TLC result' in message):
        # TLC can fail before the campaign reaches the independent comparison.
        inputs = {**{'Search_'+case: case for case in CASES['sqlite_executor']}, **EXECUTOR_CONTROLS}
        for stem, case in inputs.items():
            path = dest/(stem+'.ndjson')
            if not path.exists() or not re.search(r'\b'+stem+r'\b', message) or 'archive_' in message:
                continue
            try:
                logs = [json.loads(line) for line in path.read_text().splitlines()]
                verdict = accepts(case, logs)
            except (OSError, ValueError, TypeError, AttributeError):
                return dict(stage='instrumentation', next='Check the raw trace format and owner logs.', trace=path.name)
            expected = stem not in EXECUTOR_CONTROLS
            return dict(stage='conformance', trace=path.name, reference=verdict, expected=expected,
                        next=('Inspect the TLC matcher and run the archived history again.' if verdict == expected else
                              'Check the raw fields against the source and the independent model before changing TLC.'))
    if 'disagreement' in message or 'Unexpected TLC result' in message or 'probe needs review' in message:
        return dict(stage='conformance', next='Compare the probe and model at the rejected event, then recheck archived and fresh traces.')
    if 'Incomplete BFS:' in message:
        log = Path(message.split('Incomplete BFS: ')[-1])
        if log.parent == dest and log.is_file():
            match = re.search(r'(?:Invariant|Action property|Temporal property) (\w+) (?:is|was) violated', log.read_text())
            witness = dest/(log.name+'.trace.json')
            if match and witness.is_file():
                return dict(stage='counterexample', property=match[1], witness=witness.name,
                            next='Check the source guarantee and reproduce this order in code before attributing a defect.')
    return dict(stage='unclassified', next='Inspect the failing job log and its controls before choosing a resolution.')


def record(folder, data, key):
    # A failure is an observation, not a confirmed production bug. A routine
    # pass can never silently resolve a different failure in the same job.
    row = data['jobs'][key]
    ledger = data['findings']
    event = dict(run=folder.name, job=key, commit=data['commit'], tree=data['tree'])
    repair = data.get('repair')
    review_key = data['review_keys'].get(row['name'])
    if row['status'] == 'failed':
        message = row['error'].replace(str(folder), '<run>')
        identity = f"{row['name']}:{row['exit']}:{message}"
        if review_key:
            identity += ':'+review_key
            event.update(delta_base=data['delta_base'], review_key=review_key,
                         delta_cases=sorted(data['property_deltas'][row['name']]))
        fid = hashlib.sha256(identity.encode()).hexdigest()[:16]
        row['finding'] = fid
        entry = ledger.setdefault(fid, dict(campaign=row['name'], history=[]))
        entry.update(status='open', last_run=folder.name)
        row['diagnosis'] = diagnose(folder/key, row['error'])
        traces = {}
        for filename in archive_inputs(row['name']):
            path = folder / key / filename
            if path.exists():
                traces[filename] = hashlib.sha256(path.read_bytes()).hexdigest()
        cycles = {}
        if row['name'] == 'maintenance':
            for pressure, filename in ADMISSION.items():
                path = folder/key/filename
                if path.exists():
                    cycles[filename] = hashlib.sha256(path.read_bytes()).hexdigest()
                    try:
                        schedule(path, pressure)
                    except (ValueError, KeyError, TypeError, IndexError):
                        event.setdefault('invalid_cycles', []).append(filename)
        entry['history'].append(dict(event, status='open', error=row['error'], traces=traces,
                                     cycles=cycles, diagnosis=row['diagnosis']))
    if repair and row.get('finding') == repair['id']:
        entry['history'][-1]['repair'] = repair
    elif repair:
        entry = ledger[repair['id']]
        status = repair['resolution'] if data['status'] == 'passed' else 'open'
        if status == 'property-revised' and row.get('approved_review'):
            event['approved_review'] = row['approved_review']
        entry.update(status=status, last_run=folder.name)
        entry['history'].append(dict(event, status=status, repair=repair, follow_up=row.get('finding')))
    tmp = folder.parent / 'findings.tmp'
    tmp.write_text(json.dumps(ledger, indent=2)+'\n')
    tmp.replace(folder.parent / 'findings.json')


def run(root, reports, profile, base, only, repair=None, *, lock=None):
    from specular_metrics import metrics
    ledger = findings(reports)
    if repair:
        entry = ledger.get(repair['id'])
        if not entry or entry['status'] != 'open':
            raise ValueError('repair requires an open finding')
        name = entry['campaign']
        profile = 'weekly'
        only = [job for job in plan(profile, ALL) if job == name]
        failure = next(e for e in reversed(entry['history']) if 'error' in e)
        base = failure['commit']
    now = datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%S.%fZ')
    folder = reports / now
    folder.mkdir(mode=0o700)
    base, previous = history(root, reports, profile, base)
    data = changes(root, base or 'HEAD', failure=failure if repair else None, folder=folder, only=only)
    data['findings'] = ledger
    approvals = {event['approved_review'] for finding in ledger.values() for event in finding['history']
                 if event.get('status') == 'property-revised' and 'approved_review' in event}
    if repair:
        if 'delta_base' in failure and not data['property_deltas'].get(name):
            raise ValueError('missing original property comparison')
        if failure['error'].startswith('property delta requires review') and repair['resolution'] != 'property-revised':
            raise ValueError('property delta requires a property-revised explanation')
        data['repair'] = dict(repair)
        if repair['resolution'] == 'fixed':
            sources = [p for p in data['paths'] if not p.startswith(('test/', 'benchmark/', 'vendor/'))
                       and p.endswith(('.odin', '.go', '.js', '.mjs', '.py', '.sh', '.c'))
                       and not p.endswith(('_test.odin', '_test.go', '.test.mjs', '.e2e.mjs')) and name in affected(p)]
            if not sources:
                raise ValueError('fix requires changed implementation inputs')
            data['repair']['inputs'] = sources
        if repair['resolution'] in ('model-repaired', 'instrumentation-repaired', 'property-revised'):
            inputs = model_sources(name)
            changed = [p for p in data['paths'] if any(p == src or (src.endswith('/') and p.startswith(src)) for src in inputs)
                       and p.endswith(('.tla', '.tla.in', '.cfg', '.odin', '.odin.in', '.py', '.go', '.go.in', '.mjs', '.c'))]
            if repair['resolution'] == 'instrumentation-repaired':
                changed = [p for p in changed if not p.endswith(('.tla', '.cfg', '.tla.in'))]
            if repair['resolution'] == 'property-revised':
                changed = [p for p in changed if p.endswith(('.tla', '.cfg', '.tla.in'))]
                if 'delta_base' in failure:
                    data['repair']['review_key'] = failure['review_key']
            if not changed and 'review_key' not in data['repair']:
                raise ValueError('model repair requires changed model inputs')
            data['repair']['inputs'] = sorted(changed)
    selected = only or plan(profile, data['affected'])
    jobs = {name: dict(status='not selected') for name in sorted(ALL)}
    for key, name in enumerate(selected):
        label = name if name not in selected[:key] else name+'_repeat'
        jobs[label] = dict(status='pending', name=name)
    for key, row in jobs.items():
        row['evidence_class'] = EVIDENCE[row.get('name', key)]
        if row['status'] == 'pending' and (root/model_folder(row['name'])).is_dir():
            row['contracts'] = contracts(root, row['name'], CASES.get(row['name']))
        if key in previous:
            row['last_pass'] = previous[key]
    data.update(suite='nrc-specular', profile='focused' if only else profile,
                status='incomplete', jobs=jobs, started_at=now, baseline_missing=not base,
                requested_profile=profile)
    if data['profile'] == 'weekly' and data['clean']:
        data['receipts'] = {}
        resume = resume_weekly(reports, data)
        if resume:
            (folder/'source.patch').unlink()
            folder.rmdir()
            folder, old = resume
            data.update(started_at=old['started_at'], resumed_at=old.get('resumed_at', [])+[now])
            for key, row in old['jobs'].items():
                if row['status'] != 'pending':
                    jobs[key] = row
                    data['receipts'][key] = old['receipts'][key]
                    continue
                # Keep the interrupted attempt, but give the child a fresh output path.
                for partial in (folder/key, folder/(key+'.log')):
                    if partial.exists():
                        archive = folder/'interrupted'/now
                        archive.mkdir(parents=True, exist_ok=True)
                        partial.rename(archive/partial.name)
    print(folder, flush=True)
    save(folder, data)
    for key, row in jobs.items():
        if row['status'] != 'pending':
            continue
        args = command(row['name'], profile == 'weekly')
        archived = {}
        if repair and repair['resolution'] in ('model-repaired', 'property-revised') and key == entry['campaign']:
            for event in entry['history']:
                if not event.get('traces'):
                    continue
                prior = reports / event['run'] / event['job']
                for filename, digest in event['traces'].items():
                    path = prior / filename
                    if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
                        raise ValueError(f'archived trace changed: {path}')
                    accepted = not archive_inputs(key)[filename][2]
                    checks = archived[str(path)] = {'tlc': accepted}
                    if key == 'sqlite_executor':
                        checks['reference'] = accepted
                        if path.stem[7:] in TRANSACTIONS:
                            checks['transaction'] = True
                # Older ledgers only hashed baseline cases even if extra files exist.
                args.extend(['--recheck-from', str(prior), *event['traces']])
        print('Running', key, flush=True)
        dest = folder / key
        with (folder / (key+'.log')).open('w') as log:
            # An orphaned child may still be writing into the pending directory.
            result = subprocess.run([sys.executable, '-B', *args, '--output', dest], cwd=root,
                                    stdout=log, stderr=subprocess.STDOUT, pass_fds=(lock.fileno(),) if lock else ())
        row.update(status='failed', exit=result.returncode)
        try:
            child = json.loads((dest / 'summary.json').read_text())
            if not isinstance(child, dict):
                raise ValueError('invalid campaign report')
            if any(child.get(field) != data[field] for field in ('commit', 'tree')):
                row['error'] = 'campaign snapshot differs from the planned source; stopping suite'
                record(folder, data, key)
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
            if name in io_intervals.MODELS:
                io_intervals.recheck(dest, name, CASES[name], child['intervals'])
            if name == 'sqlite_streams':
                stream_intervals.recheck(dest, child['intervals'][name])
            if name in APPLICATION_CHECKS:
                APPLICATION_CHECKS[name].recheck(dest, child['intervals'])
            if name in {*CAMPAIGNS, *CONTENTION}:
                check_actions(name, child)
            if name in CONTENTION:
                check_contention(name, child, dest)
            if name in group_replay.PLANS:
                group_replay.validate_plan(name, dest/'worker_plan', child['worker_plan'], merge)
                row['worker_plan'] = {label: len(plan['worker']) for label, plan in child['worker_plan'].items()}
            if name in cyclic_simulation.MODELS:
                cyclic = cyclic_simulation.run(None, root/'test/model_check'/name/'spec', dest)
                if cyclic != child['cyclic']:
                    raise ValueError('cyclic summary differs from TLC evidence')
                row['samples'] = {r['seed']: r['depth'] for r in cyclic['runs']}
            if name in {'admission', 'group_commit'}:
                check_progress(name, child['progress'], dest)
                row.update(progress=len(child['progress']['fair']), stalled=child['progress']['starvation']['stalled'])
            if name == 'admission':
                confirm_executor(dest, child['executor_replay'])
                executor_replay.validate_orders(dest/'release_orders', child['release_orders'])
                row['release_orders'] = {k: child['release_orders'][k] for k in ('orders', 'divergences', 'regressions')}
                row['executor_replay'] = {rule: case['divergence'] for rule, case in child['executor_replay'].items()}
            if name == 'fairness':
                deep = child['deep_simulation']
                if [r['seed'] for r in deep['runs']] != list(deep_simulation.SEEDS):
                    raise ValueError('missing random simulation seeds')
                if deep != deep_simulation.run(None, root/'test/model_check/fairness/spec', dest):
                    raise ValueError('simulation summary differs from TLC evidence')
                row['samples'] = {r['seed']: r['depth'] for r in deep['runs']}
            if name == 'maintenance':
                prior = {}
                if repair:
                    for event in entry['history']:
                        for filename, digest in event.get('cycles', {}).items():
                            path = reports/event['run']/event['job']/filename
                            if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
                                raise ValueError(f'archived cycle changed: {path}')
                            if filename in event.get('invalid_cycles', []):
                                if repair['resolution'] != 'instrumentation-repaired':
                                    raise ValueError('invalid archived cycle needs an instrumentation repair')
                                row.setdefault('invalid_cycles', []).append(str(path))
                                continue
                            prior[path] = digest
                row['confirmed'] = confirm_admission(dest, child, prior)
                row['incremental'] = incremental_model.run(root, dest, data)
                if row['incremental']['disposition'] == 'REVIEW_REQUIRED':
                    raise ValueError('Pressure source requires review: '+row['incremental']['reason'])
                row['rechecked_cycles'] = [str(p) for p in prior]
            for case, delta in data['property_deltas'].get(name, {}).items():
                if delta['status'] != 'ok':
                    raise ValueError(f'incomplete property delta: {case}: {delta["reason"]}')
                revised = (delta.get('review_required') and not delta.get('restored')) or delta['removed'] or any(
                    relation != 'equivalent' for relation in relations(delta).values())
                if revised:
                    signature = data['review_keys'][name]
                    if signature not in approvals and signature != data.get('repair', {}).get('review_key'):
                        raise ValueError(f'property delta requires review: {case}')
                    row['approved_review'] = signature
            if archived:
                if child.get('rechecked') != archived:
                    raise ValueError('missing archived replay')
                row['rechecked'] = archived
            if name == 'sqlite_executor':
                from run_executor_model import recheck_waves
                waves = child['transactions']['two_waves']
                recheck_waves(dest, waves)
                row['two_waves'] = {k: waves[k] for k in ('trials', 'pair_outcomes', 'within_round_ratio')}
                row['comparison'] = child['comparison']
            if name in INTERVAL_CASES:
                row['intervals'] = {case: dict(calls=len(e['rows']), pairs=e['pairs'], overlaps=e['overlaps'],
                                               controls=len(e['negative'])) for case, e in child['intervals'].items()}
            if name in CONTENTION:
                row['contention'] = child['contention']
            if name == 'fairness':
                row['rolling'] = rolling_summary(child['cases'])
            audit = real_coverage.audit(name, child, dest)
            (dest/'real-coverage.json').write_text(json.dumps(audit, indent=2)+'\n')
            row['real_coverage'] = {k: v for k, v in audit.items() if k != 'actions'}
            row.update(status='passed', metrics=values)
            if data['clean']:
                row['last_pass'] = data['commit']
        except (ValueError, OSError, KeyError, TypeError, AttributeError, RuntimeError, IndexError,
                subprocess.SubprocessError) as error:
            row['error'] = str(error)
        if row['status'] == 'failed':
            record(folder, data, key)
        if 'receipts' in data:
            data['receipts'][key] = weekly_receipt(folder, key, row)
        save(folder, data)
    data['status'] = 'failed' if any(j['status'] == 'failed' for j in jobs.values()) else 'passed' if selected else 'skipped'
    if repair and data['status'] == 'passed':
        record(folder, data, next(k for k in reversed(jobs) if jobs[k]['status'] == 'passed'))
    save(folder, data)
    print(folder / 'report.md', data['status'])
    return int(data['status'] == 'failed')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('profile', choices=['check', 'changed', 'nightly', 'weekly', 'findings', 'repair'])
    parser.add_argument('--finding')
    parser.add_argument('--resolution', choices=['model-repaired', 'instrumentation-repaired', 'property-revised', 'fixed', 'false-positive'])
    parser.add_argument('--reason')
    parser.add_argument('--base', help='Git commit to compare with the current worktree')
    parser.add_argument('--plan', action='store_true', help='show selection without running tests')
    parser.add_argument('--reports', type=Path, help='persistent directory outside the checkout')
    parser.add_argument('--only', nargs='+', choices=sorted(ALL), help='focused run instead of a full profile')
    args = parser.parse_args()
    repair = None
    if args.profile in ('repair', 'findings') and (args.only or args.base or args.plan):
        parser.error('findings and repair use the stored evidence, not --only, --base or --plan')
    if args.profile == 'repair':
        if not (args.finding and args.resolution and args.reason and args.reason.strip()):
            parser.error('repair needs --finding, --resolution and --reason')
        repair = dict(id=args.finding, resolution=args.resolution, reason=args.reason)
    elif args.finding or args.resolution or args.reason:
        parser.error('finding options require repair')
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
        if args.profile == 'findings':
            print(json.dumps(findings(reports), indent=2))
            sys.exit(0)
        sys.exit(run(ROOT, reports, args.profile, args.base, args.only, repair, lock=lock))
