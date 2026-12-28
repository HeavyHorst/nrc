"""Bounded safety hunts and non-vacuity witnesses on the unmodified MC transition relation."""
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

import admission_contract
import concurrent_groups_contract
import group_commit_contract
import stream_return_contract
from run_mutation_audit import mutate


CAMPAIGNS = {'admission': admission_contract, 'group_commit': group_commit_contract,
             'concurrent_groups': concurrent_groups_contract,
             'stream_return': stream_return_contract}
ACTION_CHECKS = {'Restored', 'Admission', 'Delivery', 'Discharge'}
TEMPORAL_CHECKS = {'SocketProgress', 'DatabaseProgress', 'Progress', 'Drain', 'Returns'}


# Mode, trigger, obligation at the trigger, and optional response under MC's fairness.
# Use a separate negative invariant for reachability: a successful safety run alone
# says nothing about whether the specified interleaving can happen.
HUNTS = {
    'sqlite_crash': (3, 's.phase = "recovered" /\\ s.returned = 1 /\\ s.received = 0',
                     's.rows = 1 /\\ s.history = 1 /\\ s.receipt = 1 /\\ s.queued = 0', None),
    'sqlite_rollback': (3, 's.phase = "error" /\\ s.snapshot # 4',
                        's.staged = 1 /\\ s.rows = 0 /\\ s.snapshot = 0 /\\ s.resolved = {}', None),
    'sqlite_transactions': (2, 'Seen(4) /\\ 3 \\in views[1]',
                            'views[1] \\subseteq views[4] /\\ 2 \\notin views[1]', None),
    'sqlite_executor': (3, '(\\E i \\in DOMAIN delivered : delivered[i] = 2)',
                        'failed /\\ Seen(1) /\\ finished[Key(1)] = 2', None),
    'group_commit': (1, 's.writer = "rollback" /\\ Len(s.batch) = 3',
                     's.rows = {} /\\ s.published = {} /\\ s.rc = Constraint', None),
    'concurrent_groups': (2, 's.held = {3,6} /\\ More(3)',
                          '6 \\in s.found /\\ 7 \\notin s.reads /\\ Items(s.runs) = {2,3}', None),
    'admission': (4, 's.n = 5 /\\ 1 \\in s.held', 's.reason = 3 /\\ s.writers = 1', None),
    'fairness': (2, 's.spool = 4', 's.q[Hot] = 1', 's.spool = 0 /\\ s.q[Hot] = 0'),
    'stream_return': (5, 's.detached /\\ s.pops = 2', 's.credits = 0 /\\ 1 \\notin s.exits', 's.joined'),
    'wakeup': (2, 'Waiting /\\ s.sample /\\ s.fd = 0 /\\ s.pending /\\ s.q = {1,2} /\\ s.p[1] = "write" /\\ s.p[2] = "done"',
               '~s.awake /\\ ~s.rescan', 's.awake /\\ s.fd = 1'),
    'rearm': (0, 'Waiting /\\ (s.q # {} \\/ s.list # <<>>)', 's.fd > 0 \\/ ~Idle', 's.pc = "deliver"'),
    'budget': (3, 's.wave = 2 /\\ s.pc = "run" /\\ s.used = 0', 'Ready = 1 /\\ s.awake', 'Done'),
    'event_loop': (4, 'l.phase = "post" /\\ l.turn = 1', 'l.sent = 1023 /\\ l.received = 1', 'Done'),
    'starvation': (1, 'x.ready > 0 /\\ x.carry > 0', 'x.batch = 1024', 'x.ready = 0'),
    'duplex': (2, 's.phase = "inside" /\\ s.tx > 0', 's.held \\notin s.free', 's.event = "tx"'),
    'recovery': (2, 's.cancel /\\ 3 \\in Ids', 's.retries = 1 /\\ s.terminal = "none"', 's.terminal = "data"'),
    'close_reuse': (0, 's.fd = "new" /\\ s.cancel = "ready"',
                    's.active = "new" /\\ s.pins = 1', 's.state = "gone" /\\ s.active = "new"'),
}


def replay_receipt(output, name, module):
    files = {ext: output / f'{name}.{ext}' for ext in ('cfg', 'runner', 'log', 'log.run.json')}
    files['tla'] = module
    trace = output / f'{name}.log.trace.json'
    if trace.exists():
        files['trace'] = trace
    return dict(stem=name, sha256={ext: hashlib.sha256(path.read_bytes()).hexdigest()
                                  for ext, path in files.items()})


def bfs(runner, module, cfg, output, name, violation=None):
    config = output / (name + '.cfg')
    config.write_text(cfg)
    log = output / (name + '.log')
    with (output / (name + '.runner')).open('w') as stream:
        result = subprocess.run([sys.executable, '-B', runner, 'check', str(module),
                                 '--config', str(config), '--heap', '256m', '--log', str(log)],
                                cwd=module.parent, stdout=stream, stderr=subprocess.STDOUT, timeout=1800)
    evidence = bfs_result(module, cfg, log, name, violation, result.returncode)
    # The next replay can overwrite the same module with another schedule.
    if module.parent.parent.name in {'cli_recovery', 'maintenance', 'retained', 'monitoring'}:
        if 'INVARIANT Missing' not in cfg.splitlines():
            (output / f'{name}.checked.tla').write_bytes(module.read_bytes())
        (output / f'{name}.replay.json').write_text(json.dumps(replay_receipt(output, name, module)))
    return evidence


def bfs_result(module, cfg, log, name, violation, code):
    text = log.read_text()
    if violation in ACTION_CHECKS and f'PROPERTY {violation}' in cfg.splitlines():
        if code != 13 or f'Action property {violation} is violated' not in text:
            raise RuntimeError(f'Expected action violating {violation}: {log}')
        witness = dict(action=violation)
    elif violation in TEMPORAL_CHECKS:
        if code != 13 or f'Temporal property {violation} was violated' not in text:
            raise RuntimeError(f'Expected cycle violating {violation}: {log}')
        witness = dict(cycle=violation)
    elif violation:
        if code != 12 or f'Invariant {violation} is violated' not in text:
            raise RuntimeError(f'Expected witness for {violation}: {log}')
        witness = dict(invariant=violation)
    if violation:
        if module.parent.parent.name in CAMPAIGNS and name.startswith('mutant_'):
            trace = json.loads(Path(str(log) + '.trace.json').read_text())['counterexample']
            states, actions = trace['state'], trace['action']
            steps = len(states)-1
            if (steps < 1 or len(actions) != steps + int('cycle' in witness)
                    or any(edge[0] != states[i] or edge[2] != states[i+1] for i, edge in enumerate(actions[:steps]))
                    or ('cycle' in witness and (actions[-1][0] != states[-1] or actions[-1][2] not in states))):
                raise RuntimeError(f'Broken counterexample for {violation}: {log}')
            witness['witness_steps'] = steps
        elif 'invariant' in witness:
            states = json.loads(Path(str(log) + '.trace.json').read_text())['counterexample']['state']
            witness['witness_steps'] = len(states)-1
        return witness
    stats = re.search(r'([\d,]+) distinct states found, 0 states left on queue', text)
    depth = re.search(r'depth of the complete state graph search is (\d+)', text)
    if code or not stats or not depth or 'Model checking completed. No error has been found.' not in text:
        raise RuntimeError(f'Incomplete BFS: {log}')
    return dict(distinct=int(stats[1].replace(',', '')), depth=int(depth[1]), exhausted=True)


def hunt(runner, spec, output, cases):
    mode, trigger, obligation, response = HUNTS[spec.parent.name]
    module = spec / 'Hunt.tla'
    body = (f'---- MODULE Hunt ----\nEXTENDS MC\nTrigger == {trigger}\n'
            f'Unreached == ~Trigger\nSafety == Trigger => ({obligation})\n')
    if response:
        body += f'Response == Trigger ~> ({response})\n'
    module.write_text(body + '====\n')
    (output / module.name).write_text(module.read_text())
    cfg = (spec / 'MC.cfg').read_text().split('INVARIANT')[0].replace('Mode = 0', f'Mode = {mode}')
    name = 'MC_hunt_' + cases[mode]
    result = dict(trigger=trigger, case=cases[mode])
    result['premise'] = bfs(runner, module, cfg+'INVARIANT Unreached\n', output, name+'_reach', 'Unreached')
    result['safety'] = bfs(runner, module, cfg+'INVARIANT Safety\n', output, name)
    if response:
        result['liveness'] = bfs(runner, module, cfg+'PROPERTY Response\n', output, name+'_live')
    return result


# Each control changes one transition, never the invariant that should catch it.
# The original bounded configuration must have finished before this runs.
EXECUTOR_FAULTS = [
    (0, 'base', 'seq[j] = finished[Key(j)]+1', 'TRUE', 'ExecutionFIFO'),
    (0, 'base', 'seq[j] = received[Key(j)]+1', 'TRUE', 'ResponseFIFO'),
    (0, 'base', r'Lane(j) # 1 \/ (\A k \in 1..(i-1) : Lane(pending[k]) # 1)', 'TRUE', 'WriterOrder'),
    (2, 'base', r'~(Lane(j) = 1 /\ Lane(1) = 1 /\ Streaming)', 'TRUE', 'WriterHold'),
    (1, 'base', 'IF More(j) THEN credits ELSE credits-1', 'credits-1', 'CreditBalance'),
    (3, 'base', "failed' = (Mode = 3)", "failed' = FALSE", 'Terminal'),
    (0, 'base', r'active[Lane(j)] = 0 /\ Ready(j)', r'FALSE /\ Ready(j)', 'CanRetry'),
]
FAULTS = {
    'sqlite_crash': (3, 'base', '!.history = s.pending', '!.history = @', 'Atomic'),
    'sqlite_rollback': (0, 'base', '!.frames = @ \\ s.failed', '!.frames = @', 'NoFailedAck'),
    'sqlite_transactions': (0, 'base', "![j] = committed'", '![j] = committed', 'Prefix'),
    'fairness': (0, 'base', '!.cursor[Lane(i)] = other', '!.cursor[Lane(i)] = i', 'Bound'),
    'wakeup': (0, 'base', '!.pending = FALSE', '!.pending = @', 'NoLostWake'),
    'rearm': (0, 'base', '!.q = @ \\ {j}', '!.q = @', 'Ownership'),
    'budget': (0, 'base', '!.credits = @-1', '!.credits = @', 'Accounting'),
    'event_loop': (1, 'Match', '!.pending = FALSE', '!.pending = @', 'Limits'),
    'duplex': (0, 'Duplex', '!.free = @ \\ {b}', '!.free = @', 'Ownership'),
    'close_reuse': (0, 'Match', '!.active = IF @ = "old" THEN "none" ELSE @', '!.active = "none"', 'Isolation'),
}


def controls(runner, spec, output):
    results = {}
    faults = [FAULTS[spec.parent.name]] if spec.parent.name in FAULTS else []
    if spec.parent.name in CAMPAIGNS:
        faults.extend(CAMPAIGNS[spec.parent.name].FAULTS)
    if spec.parent.name == 'sqlite_executor':
        faults.extend(EXECUTOR_FAULTS)
    if spec.parent.name == 'sqlite_crash':
        faults.append((3, 'base', 's.receipt = 0', 'TRUE', 'AtMostOnce'))
    if spec.parent.name == 'fairness':
        # Keep scanning but stop dispatching writes, even with a ready head.
        faults.append((4, 'base', 'n == Width(i)', 'n == IF i <= 2 THEN 0 ELSE Width(i)', 'Progress'))
        faults.append((7, 'MC', '!.q[i] = @+1', '!.q[i] = @+2', 'Capacity'))
        faults.append((7, 'MC', '!.q[i] = @+1', '!.q[i] = IF @ = 0 THEN 1 ELSE @', 'Restored'))
        faults.append((8, 'base', 'n == Width(i)', 'n == IF s.closed = {1,2} THEN 0 ELSE Width(i)', 'Drain'))
    if spec.parent.name == 'sqlite_rollback':
        faults.extend([
            (10, 'base', '!.discarded = TRUE', '!.discarded = FALSE', 'CleanWriter'),
            (9, 'base', '!.restarted = TRUE', '!.restarted = TRUE, !.rows = 0', 'Persisted'),
        ])
    for mode, module, old, new, violation in faults:
        source = spec / (module+'.tla')
        original = source.read_text()
        cfg = (spec/'MC.cfg').read_text().split('INVARIANT')[0].replace('Mode = 0', f'Mode = {mode}')
        source.write_text(mutate(original, dict(name=violation, old=old, new=new)))
        try:
            kind = 'PROPERTY ' if violation in ACTION_CHECKS | TEMPORAL_CHECKS else 'INVARIANT '
            results[violation] = bfs(runner, spec/'MC.tla', cfg+kind+violation+'\n',
                                     output, 'mutant_'+violation, violation)
        finally:
            source.write_text(original)
    configs = {'recovery': {'Duplicate': 'CallbackCount'},
               'starvation': {'FreshFirst': 'SocketProgress', 'NoDrain': 'DatabaseProgress'}}
    for name, violation in configs.get(spec.parent.name, {}).items():
        cfg = (spec / (name+'.cfg')).read_text()
        results[name] = bfs(runner, spec/'MC.tla', cfg, output, name, violation)
    return results
