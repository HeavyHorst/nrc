"""Seeded safety samples of fairness Mode 7, not an exhaustive liveness check."""
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys


SEEDS = (9121, 41333, 88571)
DEPTH = 20000
WINDOW = 1000
QUAD = r'<<(\d+), (\d+), (\d+), (\d+)>>'
CHECKPOINT = re.compile(rf'^<<"deep", (\d+), {QUAD}, {QUAD}>>$', re.M)


def progress(text, seed):
    # DeepNext logs its source state, so request one extra step to observe DEPTH.
    if (f'Running Random Simulation with seed {seed} with 1 worker ' not in text
            or f'Simulation using seed {seed} and aril 0' not in text
            or f'1 traces generated (trace length: mean={DEPTH+1}, var(x)=0, sd=0)' not in text
            or 'Finished in ' not in text or 'Error:' in text):
        raise RuntimeError(f'Incomplete TLC simulation for seed {seed}')
    rows = [list(map(int, row)) for row in CHECKPOINT.findall(text)]
    if [row[0] for row in rows] != list(range(0, DEPTH+1, WINDOW)) or any(rows[0]):
        raise RuntimeError(f'Missing or invalid depth checkpoints for seed {seed}')
    minimum = WINDOW
    for before, after in zip(rows, rows[1:]):
        delta = [b-a for a, b in zip(before[1:], after[1:])]
        # Each restored replacement required a refusal, possibly in the prior window.
        if min(delta) < 32 or sum(delta) + sum(delta[4:]) > WINDOW + 4:
            raise RuntimeError(f'Invalid mixed queue progress at {after[0]} for seed {seed}')
        minimum = min(minimum, *delta)
    return dict(depth=rows[-1][0], served=rows[-1][1:5], restored=rows[-1][5:],
                min_per_queue_per_window=minimum)


def lost_retry(code, text, trace):
    if code != 12 or 'Error: Invariant Balance is violated.' not in text:
        raise RuntimeError(f'Expected Balance violation: {trace}')
    witness = json.loads(trace.read_text())['counterexample']
    states, edges = witness['state'], witness.get('action', [])
    if len(states) < WINDOW+2 or len(edges) != len(states)-1:
        raise RuntimeError(f'Incomplete retry witness: {trace}')
    for i, (_, state) in enumerate(states):
        if state['steps'] != i or (i and (edges[i-1][0] != states[i-1] or edges[i-1][2] != states[i])):
            raise RuntimeError(f'Disconnected retry witness at {i}: {trace}')
        q, served, restored = state['s']['q'], state['served'], state['restored']
        if i == 0 and (any(q+served+restored) or state['s']['retry']):
            raise RuntimeError(f'Nonempty initial queues: {trace}')
        if i == WINDOW and min(served+restored) < 32:
            raise RuntimeError(f'Missing initial pressure: {trace}')
        if i:
            prev = states[i-1][1]
            for j in range(4):
                returned = j+1 in prev['s']['retry'] and j+1 not in state['s']['retry']
                if (served[j] != prev['served'][j] + (q[j] < prev['s']['q'][j])
                        or restored[j] != prev['restored'][j] + returned
                        or q[j]+served[j] != 3+restored[j] - (i == len(edges) and returned)):
                    raise RuntimeError(f'Incorrect queue balance at {i}: {trace}')
    before, after = states[-2][1], states[-1][1]
    dropped = set(before['s']['retry']) - set(after['s']['retry'])
    if (before['steps'] < WINDOW or after['steps'] != len(states)-1 or after['steps'] != before['steps']+1
            or len(dropped) != 1 or not dropped <= {1, 2, 3, 4} or before['s']['q'] != after['s']['q']):
        raise RuntimeError(f'Expected a lost replacement after sustained load: {trace}')
    return dict(invariant='Balance', witness_steps=after['steps'], queue=dropped.pop(), trace=trace.name)


def run(runner, spec, output):
    spec, output = Path(spec).resolve(), Path(output).resolve()
    for name in ('base.tla', 'MC.tla', 'Deep.tla', 'Deep.cfg', 'DeepLost.cfg'):
        if runner is not None:
            shutil.copyfile(spec / name, output / name)
        elif (spec / name).read_bytes() != (output / name).read_bytes():
            raise ValueError(f'Changed simulation input: {name}')

    def sample(seed, config):
        log = output / f'{config}_{seed}.log'
        flags = ['-simulate', 'num=1', '-depth', str(DEPTH+1), '-seed', str(seed)]
        if runner is not None:
            with log.with_suffix('.runner').open('x') as stream:
                result = subprocess.run([sys.executable, '-B', runner, 'check', spec / 'Deep.tla',
                                         '--config', config+'.cfg', '--heap', '256m', '--log', log, '--', *flags],
                                        cwd=spec, stdout=stream, stderr=subprocess.STDOUT, timeout=600)
        receipt = json.loads(log.with_suffix('.log.run.json').read_text())
        code = receipt['exit_code']
        expected = ['-config', config+'.cfg', *flags, 'Deep.tla']
        if receipt['command'][-len(expected):] != expected or (runner is not None and code != result.returncode):
            raise RuntimeError(f'Unexpected simulation command or exit status: {log}')
        text = log.read_text()
        if config == 'DeepLost':
            evidence = lost_retry(code, text, Path(str(log)+'.trace.json'))
        elif code != 0:
            raise RuntimeError(f'TLC simulation failed: {log}')
        else:
            evidence = progress(text, seed)
        return dict(seed=seed, config=config+'.cfg', log=log.name, receipt=log.name+'.run.json', **evidence)

    return dict(module='Deep.tla', mode=7, window=WINDOW, requested_depth=DEPTH+1,
                runs=[sample(seed, 'Deep') for seed in SEEDS],
                negative_control=sample(SEEDS[0], 'DeepLost'))
