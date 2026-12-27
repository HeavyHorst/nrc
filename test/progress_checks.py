"""Finite executor liveness checks, separate from the safety and replay specs."""
import json
from pathlib import Path

from model_hunts import bfs, bfs_result


def run(runner, spec, output):
    """Run in the campaign's disposable spec tree; leave logs and traces in output."""
    spec, output = Path(spec).resolve(), Path(output).resolve()
    module = spec / 'ProgressMC.tla'
    def search(cfg, name, violation=None):
        if runner is not None:
            return bfs(runner, module, cfg, output, name, violation)
        config = output / (name + '.cfg')
        log = output / (name + '.log')
        receipt = json.loads((output / (name + '.log.run.json')).read_text())
        command = receipt['command']
        if (config.read_text() != cfg or command[-3] != '-config' or Path(command[-2]).name != config.name
                or command[-1] != module.name):
            raise ValueError(f'Unexpected progress configuration: {config}')
        return bfs_result(module, cfg, log, name, violation, receipt['exit_code'])

    if spec.parent.name == 'admission':
        modes, target, stalled = range(6), 4, 'Release(1)'
        properties = ['Returns', 'Complete']
        trigger = dict(n=5, second=True, reason=3, held=[1], released=[2])
    elif spec.parent.name == 'group_commit':
        modes, target, stalled = range(7), 1, 'Rollback(1)'
        properties = ['Decisions', 'Returns', 'Complete']
        trigger = dict(submitted=4, writer='rollback', batch=[1, 2, 3], rc=19, decided=[])
    else:
        raise ValueError(f'No progress model for {spec}')

    fair = []
    for mode in modes:
        checks = properties + (['Progress'] if mode == target else [])
        name = f'progress_fair_{mode}'
        cfg = f"CONSTANT Mode = {mode}\nSPECIFICATION Fair\nPROPERTIES {' '.join(checks)}\n"
        stats = search(cfg, name)
        log = output / (name + '.log')
        if 'temporal properties for the complete state space' not in log.read_text():
            raise RuntimeError(f'Missing complete temporal check: {log}')
        fair.append(dict(mode=mode, properties=checks, log=log.name, **stats))

    # Independent reachability check on MC.Next. The starvation run changes
    # only weak fairness and checks the same targeted response as Fair.
    cfg = f'CONSTANT Mode = {target}\n'
    reach = search(cfg+'INIT Init\nNEXT Next\nINVARIANT Unreachable\n', 'progress_reach', 'Unreachable')
    control = search(cfg+'SPECIFICATION Starved\nPROPERTY Progress\n', 'progress_starved', 'Progress')
    for name, result in [('progress_reach', reach), ('progress_starved', control)]:
        path = output / (name + '.log.trace.json')
        trace = json.loads(path.read_text())['counterexample']
        states, actions = trace['state'], trace['action']
        steps = len(states)-1
        if (steps < 1 or len(actions) != steps + int('cycle' in result)
                or any(edge[0] != states[i] or edge[2] != states[i+1]
                       for i, edge in enumerate(actions[:steps]))
                or ('cycle' in result and not actions[-1][0] == actions[-1][2] == states[-1])
                or any(states[-1][1]['s'][key] != value for key, value in trigger.items())):
            raise RuntimeError(f'Unexpected progress witness: {path}')
        result.update(mode=target, trace=path.name, witness_steps=steps)
    return dict(fair=fair, trigger=trigger, reachability=reach, starvation=dict(stalled=stalled, **control))
