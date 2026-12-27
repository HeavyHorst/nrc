"""Drive one worker schedule per fixture from an independent MC reachability search."""
import json
from pathlib import Path
import subprocess

from model_hunts import HUNTS, bfs


# Restrict Next to cuts the harness can enforce. No observed events or results
# enter this search. Compare only the worker projection, not one lane ordering.
PLANS = {
    'group_commit': ('NRC_OBSERVE_AFTER',
                     r"(s'.seen /\ ~s.seen => s.submitted \in {2,3})",
                     r'Trigger /\ s.seen /\ s.submitted = 4'),
    'concurrent_groups': ('NRC_HOLD_UNTIL',
                          r"(3 \in s.held \ s'.held => Trigger) /\ (5 \in s'.held => 3 \in s.held)",
                          r's.held = {6} /\ s.released = {2,5} /\ s.delivered = <<2,5,6>> /\ s.spool = "returned"'),
    'stream_return': ('NRC_DROP_FIRST',
                      r"(s'.live # s.live => s.stopping) /\ (s'.calls > 0 => s.live = {})",
                      r'Trigger /\ s.events = 0 /\ s.replies = 0'),
}


def schedule(name, path):
    trace = json.loads(path.read_text())['counterexample']
    states, actions = trace['state'], trace['action']
    if not actions or len(states) != len(actions)+1:
        raise ValueError('incomplete worker plan')
    worker = []
    for i, (left, action, right) in enumerate(actions):
        if left != states[i] or right != states[i+1]:
            raise ValueError('disconnected worker plan')
        old, new = left[1]['s'], right[1]['s']
        op = action['name'].lower()
        if name == 'stream_return':
            if old['live'] != new['live']:
                job, = set(old['live']) - set(new['live'])
                worker.append(['disconnect', job])
            elif old['stopping'] != new['stopping']:
                worker.append(['stop', 0])
            elif new['detached'] != old['detached']:
                worker.append(['detach', 0])
            elif old['phase'] != new['phase']:
                step = {'queued': 'submit', 'received': 'receive', 'held': 'callback', 'returned': 'release'}
                if new['phase'][0] in step:
                    worker.append([step[new['phase'][0]], 1])
        elif op in ('submit', 'observe', 'receive', 'release'):
            worker.append([op, action['context']['j']])

    if name == 'group_commit':
        value = worker.index(['observe', 2])
        expected = [['submit', j] for j in range(1, 5)]
        expected.insert(value, ['observe', 2])
        valid = value in (2, 3) and new['writer'] == 'rollback' and new['batch'] == [1, 2, 3] and new['rc'] == 19
    elif name == 'concurrent_groups':
        expected = [['submit', j] for j in (5, 1, 2, 3, 4, 7, 6)]
        expected += [['receive', 2], ['release', 2], ['receive', 3], ['receive', 5], ['release', 5],
                     ['receive', 6], ['release', 3]]
        value, = new['held']
        valid = value == 6 and new['chunk'] == 1 and new['spool'] == 'returned' and new['found'] == [6]
    else:
        value = worker[2][1]
        expected = [['submit', 1], ['stop', 0], ['disconnect', value], ['disconnect', 3-value]]
        expected += [['receive', 1], ['callback', 1], ['release', 1]] * 3 + [['detach', 0]]
        valid = value in (1, 2) and new['detached'] and new['pops'] == 2 and new['credits'] == 0
    if not valid or worker != expected:
        raise ValueError(f'unsupported worker plan: {worker}')
    return dict(setting=PLANS[name][0], value=value, worker=worker, model_steps=len(actions))


def confirm(name, folder, logs):
    plan = schedule(name, folder/'plan.log.trace.json')
    width = len(plan['worker'])
    if [[e['op'], e['job']] for e in logs[2][:width]] != plan['worker']:
        raise ValueError('worker did not follow TLC schedule')
    if name == 'group_commit':
        commit, = [e for e in logs[0] if e['op'] == 'commit']
        valid = commit['status'] == 19 and logs[2][-1]['counter'] == 0
    elif name == 'concurrent_groups':
        read = logs[2][width-2]
        valid = read['found'] and read['task_id'] == 2 and logs[2][width-1]['more']
    else:
        pops = [e for e in logs[0] if e['op'] == 'consume']
        valid = len(pops) == 3 and logs[2][width-1]['stop'] <= pops[-1]['start']
    if not valid:
        raise ValueError('missing worker cut or result')
    return plan


def inputs(name):
    mode, trigger, _, _ = HUNTS[name]
    _, guard, target = PLANS[name]
    return (f'---- MODULE Plan ----\nEXTENDS MC\nTrigger == {trigger}\n'
            f'Planned == {guard}\nUnreached == ~({target})\n====\n',
            f'CONSTANT Mode = {mode}\nINIT Init\nNEXT Next\nACTION_CONSTRAINT Planned\nINVARIANT Unreached\nCHECK_DEADLOCK FALSE\n')


def change_result(name, logs):
    job = 6 if name == 'concurrent_groups' else 1
    event = next(e for e in logs[2] if e['op'] == 'receive' and e['job'] == job)
    event['status'] += 1


def validate_plan(name, folder, evidence, merge):
    logs, _ = merge(folder, HUNTS[name][0], name)
    if (inputs(name) != ((folder/'Plan.tla').read_text(), (folder/'plan.cfg').read_text())
            or confirm(name, folder, logs) != evidence or json.loads((folder/'inputs.json').read_text()) != evidence):
        raise ValueError('worker plan differs from evidence')
    receipt(folder, 'plan', 'Plan.tla', 'Unreached')
    validate_replay(name, folder, HUNTS[name][0], 'planned', logs)
    change_result(name, logs)
    validate_replay(name, folder, HUNTS[name][0], 'planned_result', logs, negative=True)


def receipt(folder, stem, module, invariant):
    log = (folder/(stem+'.log')).read_text()
    record = json.loads((folder/(stem+'.log.run.json')).read_text())
    args = record['command']
    message = f'Invariant {invariant} is violated' if invariant else 'Model checking completed. No error has been found.'
    if (args[-3] != '-config' or Path(args[-2]).name != stem+'.cfg' or args[-1] != module
            or record['exit_code'] != (12 if invariant else 0) or message not in log):
        raise ValueError(f'unexpected replay result: {stem}')
    return log


def validate_replay(name, folder, mode, label, logs, negative=False):
    common = Path(__file__).parent/'model_check/sqlite_executor/spec'
    for stage in (['Search'] if negative else ['Search', 'Trace']):
        stem = stage+'_'+label
        cfg = (common/(stage+'.cfg')).read_text().replace('Mode = 0', f'Mode = {mode}')
        if stage == 'Trace' and mode == HUNTS[name][0]:
            cfg += '\nPROPERTY TriggerReached\n'
        if (folder/(stem+'.cfg')).read_text() != cfg:
            raise ValueError(f'unexpected replay config: {stem}')
        log = receipt(folder, stem, 'Audit.tla' if stage == 'Trace' else 'Trace.tla',
                      'NoMatch' if stage == 'Search' and not negative else None)
        if negative and 'distinct states found, 0 states left on queue' not in log:
            raise ValueError(f'incomplete negative search: {stem}')
        if stage == 'Search' and not negative:
            states = json.loads((folder/(stem+'.log.trace.json')).read_text())['counterexample']['state']
            witness = [json.loads(line) for line in (folder/(stem+'.witness.ndjson')).read_text().splitlines()]
            if (witness != [s['pc'] for _, s in states[1:]] or len(witness) != sum(map(len, logs))
                    or witness[-1] != [len(lane)+1 for lane in logs]):
                raise ValueError(f'incomplete replay witness: {stem}')
        if [json.loads(line) for line in (folder/(stem+'.ndjson')).read_text().splitlines()] != logs:
            raise ValueError(f'replay trace mismatch: {stem}')


def replay(work, spec, output, runner, command, env, merge, check):
    name = spec.parent.name
    mode = HUNTS[name][0]
    folder = output/'worker_plan'
    folder.mkdir()
    module = spec/'Plan.tla'
    source, cfg = inputs(name)
    module.write_text(source)
    (folder/module.name).write_text(source)
    bfs(runner, module, cfg, folder, 'plan', 'Unreached')
    plan = schedule(name, folder/'plan.log.trace.json')
    (folder/'inputs.json').write_text(json.dumps(plan, indent=2)+'\n')
    subprocess.run([*command, f"-define:{plan['setting']}={plan['value']}"], cwd=work,
                   env=dict(env, NRC_EXECUTOR_TRACES=str(folder)), timeout=300, check=True)
    logs, _ = merge(folder, mode, name)
    confirm(name, folder, logs)
    check(runner, spec, folder, mode, logs, label='planned')
    # Same observed order, wrong result. The original matcher must reject it.
    change_result(name, logs)
    check(runner, spec, folder, mode, logs, label='planned', negative='result')
    return plan
