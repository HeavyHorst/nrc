"""Seeded safety samples and separate exhaustive, finite-state progress checks."""
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys

from deep_simulation import DEPTH, SEEDS, WINDOW
from model_hunts import bfs, bfs_result


MODELS = {'rearm': (0, 'base.tla', 'Delivery'),
          'starvation': (1, 'Scheduler.tla', 'DatabaseProgress')}
PAIR = r'<<(\d+), (\d+)>>'
CHECKPOINT = re.compile(rf'^<<"cyclic", (\d+), {PAIR}, {PAIR}>>$', re.M)


def progress(model, text, seed):
    if (f'Running Random Simulation with seed {seed} with 1 worker ' not in text
            or f'Simulation using seed {seed} and aril 0' not in text
            or f'1 traces generated (trace length: mean={DEPTH+1}, var(x)=0, sd=0)' not in text
            or 'Finished in ' not in text or 'Error:' in text):
        raise RuntimeError(f'Incomplete {model} simulation for seed {seed}')
    rows = [list(map(int, row)) for row in CHECKPOINT.findall(text)]
    initial = [1, 1] if model == 'rearm' else [0, 0]
    if [r[0] for r in rows] != list(range(0, DEPTH+1, WINDOW)) or rows[0][1:] != initial+[0, 0]:
        raise RuntimeError(f'Invalid checkpoints for {model} seed {seed}')
    minima = []
    for before, after in zip(rows, rows[1:]):
        step, a, b, c, d = after
        delta = [y-x for x, y in zip(before[1:], after[1:])]
        if model == 'rearm':
            # Each delivery needs a publish and a pop, except for up to two
            # items already in flight at the start of this window.
            valid = (a-c in (0, 1) and b-d in (0, 1)
                     and sum(delta) + 2 * (sum(delta[2:]) - 2) <= WINDOW)
        else:
            # Each five transitions include two DB publications and one tick.
            valid = (1 <= a-c <= 63 and b == step//5*1024 and d == b-1
                     and WINDOW//5*2 <= delta[0] <= WINDOW//5*2*63)
        if not valid or min(delta) < 16:
            raise RuntimeError(f'Invalid {model} pressure at {step} for seed {seed}')
        minima.append(delta[2:])
    return dict(seed=seed, depth=step, issued=[a, b], served=[c, d],
                min_served_per_window=list(map(min, zip(*minima))))


def witness(model, path, cycle):
    trace = json.loads(path.read_text())['counterexample']
    states, edges = trace['state'], trace['action']
    steps = len(states)-1
    if (steps < 1 or len(edges) != steps+int(cycle)
            or any(e[0] != states[i] or e[2] != states[i+1] for i, e in enumerate(edges[:steps]))
            or (cycle and (edges[-1][0] != states[-1] or edges[-1][2] not in states[:-1]))):
        raise RuntimeError(f'Disconnected witness: {path}')
    start = states.index(edges[-1][2]) if cycle else steps
    if model == 'rearm':
        loop = [state['s'] for _, state in states[start:]]
        valid = all(1 in s['todo'] and 1 in s['active'] for s in loop) and any(s['last'] == 2 for s in loop)
        if cycle:
            pairs = list(zip(loop, loop[1:] + loop[:1]))
            valid = (valid and any(2 in a['active'] and 2 not in b['active'] and b['last'] == 2 for a, b in pairs)
                     and any(2 not in a['active'] and 2 in b['active'] and 2 in b['todo'] for a, b in pairs))
    else:
        loop = [state['x'] for _, state in states[start:]]
        valid = all(x['carry'] == 1 for x in loop) and any(x['phase'] == 'tick' and x['ready'] > 0 for x in loop)
        if cycle:
            pairs = list(zip(loop, loop[1:] + loop[:1]))
            valid = (valid and all(x['oldLeft'] == 1 for x in loop)
                     and any(a['phase'] == 'tick' and b['phase'] == 'post' and b['batch'] == 1024 for a, b in pairs)
                     and any(a['phase'] in ('pre', 'post') and a['ready'] > 0 and b['ready'] == 0 for a, b in pairs))
    if not valid:
        raise RuntimeError(f'Unexpected {model} witness: {path}')
    return dict(trace=path.name, witness_steps=steps, cycle_length=len(edges)-start)


def run(runner, spec, output):
    """Use a disposable spec tree, or pass runner=None to validate archived evidence."""
    spec, output = Path(spec).resolve(), Path(output).resolve()
    model = spec.parent.name
    mode, base, response = MODELS[model]
    for name in (base, 'MC.tla', 'ProgressMC.tla', 'Cyclic.tla', 'Cyclic.cfg'):
        if runner is not None:
            shutil.copyfile(spec/name, output/name)
        elif (spec/name).read_bytes() != (output/name).read_bytes():
            raise ValueError(f'Changed cyclic input: {name}')

    def receipt(log, config, *args):
        record = json.loads(log.with_suffix('.log.run.json').read_text())
        cmd = record['command']
        if (cmd[-len(args)-2] != '-config' or Path(cmd[-len(args)-1]).name != config
                or cmd[-len(args):] != list(args) or cmd[cmd.index('-workers')+1] != '1'):
            raise RuntimeError(f'Unexpected command: {log}')
        return record['exit_code']

    def sample(seed):
        log = output/f'Cyclic_{seed}.log'
        flags = ['-simulate', 'num=1', '-depth', str(DEPTH+1), '-seed', str(seed)]
        if runner is not None:
            with log.with_suffix('.runner').open('x') as stream:
                subprocess.run([sys.executable, '-B', runner, 'check', spec/'Cyclic.tla', '--config',
                                'Cyclic.cfg', '--heap', '256m', '--log', log, '--', *flags],
                               cwd=spec, stdout=stream, stderr=subprocess.STDOUT, timeout=600, check=True)
        if receipt(log, 'Cyclic.cfg', *flags, 'Cyclic.tla') != 0:
            raise RuntimeError(f'Failed simulation: {log}')
        return dict(log=log.name, receipt=log.name+'.run.json', **progress(model, log.read_text(), seed))

    def search(name, body, violation=None):
        module = spec/'ProgressMC.tla'
        cfg = f'CONSTANT Mode = {mode}\n{body}\n'
        log = output/(name+'.log')
        if runner is not None:
            bfs(runner, module, cfg, output, name, violation)
        if log.with_suffix('.cfg').read_text() != cfg:
            raise ValueError(f'Changed progress configuration: {log}')
        code = receipt(log, name+'.cfg', module.name)
        stats = bfs_result(module, cfg, log, name, violation, code)
        if violation:
            stats.update(witness(model, log.with_suffix('.log.trace.json'), violation == 'Progress'))
        elif 'temporal properties for the complete state space' not in log.read_text():
            raise RuntimeError(f'Incomplete temporal check: {log}')
        return dict(log=log.name, **stats)

    return dict(module='Cyclic.tla', mode=mode, window=WINDOW, requested_depth=DEPTH+1,
                runs=[sample(seed) for seed in SEEDS], properties=[response, 'Progress'],
                fair=search('cyclic_fair', f'SPECIFICATION Fair\nPROPERTIES {response} Progress'),
                reachability=search('cyclic_reach', 'INIT Init\nNEXT ReachNext\nINVARIANT Unreachable', 'Unreachable'),
                starvation=search('cyclic_starved', 'SPECIFICATION Starved\nPROPERTY Progress', 'Progress'))
