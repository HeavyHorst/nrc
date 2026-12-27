"""Drive distinct worker cuts from independent MC reachability searches."""
import json
from pathlib import Path
import subprocess

from model_hunts import HUNTS, bfs


# Restrict Next to cuts the harness can enforce. No observed events or results
# enter this search. Compare only the worker projection, not one lane ordering.
PLANS = {
    'group_commit': ('NRC_OBSERVE_AFTER', (2, 3),
                     r"(s'.seen /\ ~s.seen => s.submitted = Cut) /\ "
                     r"(1 \in s'.staged => s.submitted >= Cut) /\ (2 \in s'.staged => s.submitted = 4)",
                     r'Trigger /\ s.seen /\ s.submitted = 4'),
    'concurrent_groups': ('NRC_RELEASE_FIRST', (3, 6),
                          r"(3 \in s.held \ s'.held => Trigger) /\ (5 \in s'.held => 3 \in s.held) /\ "
                          r"(Trigger => Cut \notin s'.held) /\ (s'.finished[1] > s.finished[1] => 3 \in s.held)",
                          r's.held = {3,6} \ {Cut} /\ s.delivered = <<2,5,6>> /\ (Cut = 3 => s.spool = "returned")'),
    'stream_return': ('NRC_DROP_FIRST', (1, 2),
                      r"(s'.live # s.live => s.stopping) /\ (s'.calls # s.calls => s.live = {1,2} \ {Cut})",
                      r'Trigger /\ s.events = (IF Cut = 1 THEN 3 ELSE 0) /\ s.replies = 0'),
}


def variants(name):
    # Keep the original archive paths for the first cut and distinct replay
    # labels so rechecking both into one archive cannot overwrite a receipt.
    for index, cut in enumerate(PLANS[name][1]):
        yield ('planned' if not index else f'planned_{cut}'), cut


def plan_folder(root, label):
    return root if label == 'planned' else root/label


def archive_inputs(name):
    return {str(plan_folder(Path('worker_plan'), label)/f'Search_{label}{suffix}.ndjson'): (HUNTS[name][0], label, negative)
            for label, _ in variants(name) for suffix, negative in (('', False), ('_result', 'result'))}


def at_cut(name, s, cut):
    # The independent plan and the linearized real run must both reach this
    # state, but need not agree about unrelated lane steps (e.g. Exit(2)).
    if name == 'group_commit':
        return (s['seen'] and s['submitted'] == 4 and s['writer'] == 'rollback' and s['rc'] == 19
                and s['batch'] == [1, 2, 3] and not s['rows'] and not s['published'])
    if name == 'concurrent_groups':
        return (s['held'] == ([6] if cut == 3 else [3]) and s['chunk'] == 1
                and s['spool'] == ('returned' if cut == 3 else 'live') and s['found'] == [6]
                and s['released'] == ([2, 5] if cut == 3 else [2, 5, 6]) and 7 not in s['reads']
                and s['delivered'] == [2, 5, 6] and s['runs'] == [2, 3])
    return (s['detached'] and s['stopping'] and s['pops'] == 2 and s['credits'] == 0 and s['releases'] == 3
            and s['events'] == (3 if cut == 1 else 0) and s['replies'] == 0 and not s['live'] and 1 not in s['exits'])


def schedule(name, path, cut):
    trace = json.loads(path.read_text())['counterexample']
    states, actions = trace['state'], trace['action']
    if not actions or len(states) != len(actions)+1:
        raise ValueError('incomplete worker plan')
    worker = []
    for i, (left, action, right) in enumerate(actions):
        if left != states[i] or right != states[i+1] or left[0] != i+1 or right[0] != i+2:
            raise ValueError('disconnected worker plan')
        old, new = left[1]['s'], right[1]['s']
        op = action['name'].lower()
        job = action.get('context', {}).get('j')
        if name == 'stream_return':
            if op == 'drop' and set(old['live']) - set(new['live']) == {job}:
                worker.append(['disconnect', job])
            elif op == 'close' and not old['stopping'] and new['stopping']:
                worker.append(['stop', 0])
            elif op == 'detach' and not old['detached'] and new['detached']:
                worker.append(['detach', 0])
            # MC wraps Receive in CanDrain, so TLC labels it Worker.
            elif op == 'worker' and old['phase'] == ['posted'] and new['phase'] == ['received']:
                worker.append(['receive', 1])
            elif op in ('submit', 'callback', 'release'):
                worker.append([op, job])
            elif op not in ('take', 'publish', 'writer', 'exit'):
                raise ValueError(f'unsupported stream step: {action}')
        elif op in ('submit', 'observe', 'receive', 'release'):
            if op == 'observe' and (old['submitted'] != cut or old['seen'] or not new['seen']):
                raise ValueError('observation does not match submission cut')
            if name == 'concurrent_groups' and op in ('receive', 'release'):
                before, after = set(old['held']), set(new['held'])
                if before ^ after != {job} or (job in after) != (op == 'receive'):
                    raise ValueError('completion does not match held set')
            worker.append([op, job])
        elif op not in ('take', 'stage', 'execute', 'seal', 'finalize', 'commit', 'resolve', 'finish', 'publish'):
            raise ValueError(f'unsupported group step: {action}')

    if name == 'group_commit':
        value = worker.index(['observe', 2])
        expected = [['submit', j] for j in range(1, 5)]
        expected.insert(value, ['observe', 2])
    elif name == 'concurrent_groups':
        expected = [['submit', j] for j in (5, 1, 2, 3, 4, 7, 6)]
        expected += [['receive', 2], ['release', 2], ['receive', 3], ['receive', 5], ['release', 5],
                     ['receive', 6], ['release', cut]]
        if old['held'] != [3, 6] or old['spool'] != 'live':
            raise ValueError('missing jointly held spool and read')
        value = job
    else:
        expected = [['submit', 1], ['stop', 0], ['disconnect', cut]]
        expected += [['receive', 1], ['callback', 1], ['release', 1]] * 3 + [['disconnect', 3-cut], ['detach', 0]]
        value = worker[2][1] if len(worker) >= 3 else None
    if worker != expected or value != cut or cut not in PLANS[name][1] or not at_cut(name, new, cut):
        raise ValueError(f'unsupported worker plan: {worker}')
    return dict(setting=PLANS[name][0], value=value, worker=worker, model_steps=len(actions))


def confirm(name, plan, logs):
    width = len(plan['worker'])
    if [[e['op'], e['job']] for e in logs[2][:width]] != plan['worker']:
        raise ValueError('worker did not follow TLC schedule')
    if name == 'group_commit':
        commit, = [e for e in logs[0] if e['op'] == 'commit']
        observe = logs[2][plan['value']]
        valid = (observe['credits'] == plan['value'] and observe['counter'] == 0 and commit['status'] == 19
                 and logs[2][-1]['op'] == 'check' and logs[2][-1]['counter'] == 0)
    elif name == 'concurrent_groups':
        read = logs[2][width-2]
        first, second = logs[2][width-1:width+1]
        valid = (read['found'] and read['task_id'] == 2 and second['op'] == 'release'
                 and {first['job'], second['job']} == {3, 6} and first['more'] == (first['job'] == 3)
                 and second['more'] == (second['job'] == 3) and first['credits'] == (5 if first['more'] else 4))
    else:
        pops = [e for e in logs[0] if e['op'] == 'consume']
        events = int(plan['value'] == 1)
        valid = (len(pops) == 3 and logs[2][width-1]['stop'] <= pops[-1]['start']
                 and all(not e['found'] and not e['own_slots'] and e['writers'] == events
                         for e in logs[2][:width] if e['op'] == 'callback')
                 and logs[2][width-2]['counter'] == 3*events and logs[2][width-1]['credits'] == 0)
    if not valid:
        raise ValueError('missing worker cut or result')
    return plan


def inputs(name, cut):
    mode, trigger, _, _ = HUNTS[name]
    _, _, guard, target = PLANS[name]
    return (f'---- MODULE Plan ----\nEXTENDS MC\nCut == {cut}\nTrigger == {trigger}\n'
            f'Planned == {guard}\nUnreached == ~({target})\n====\n',
            f'CONSTANT Mode = {mode}\nINIT Init\nNEXT Next\nACTION_CONSTRAINT Planned\nINVARIANT Unreached\nCHECK_DEADLOCK FALSE\n')


def change_result(name, logs):
    job = 6 if name == 'concurrent_groups' else 1
    event = next(e for e in logs[2] if e['op'] == 'receive' and e['job'] == job)
    event['status'] += 1


def validate_plan(name, folder, evidence, merge):
    mode = HUNTS[name][0]
    if evidence.keys() != dict(variants(name)).keys():
        raise ValueError('missing or unexpected worker plan')
    for label, cut in variants(name):
        dest = plan_folder(folder, label)
        logs, _ = merge(dest, mode, name)
        plan = schedule(name, dest/'plan.log.trace.json', cut)
        if (inputs(name, cut) != ((dest/'Plan.tla').read_text(), (dest/'plan.cfg').read_text())
                or plan != evidence[label] or json.loads((dest/'inputs.json').read_text()) != plan):
            raise ValueError('worker plan differs from evidence')
        confirm(name, plan, logs)
        receipt(dest, 'plan', 'Plan.tla', 'Unreached')
        validate_replay(name, dest, mode, label, logs, plan=plan)
        change_result(name, logs)
        validate_replay(name, dest, mode, label+'_result', logs, negative=True)


def receipt(folder, stem, module, invariant):
    log = (folder/(stem+'.log')).read_text()
    record = json.loads((folder/(stem+'.log.run.json')).read_text())
    args = record['command']
    message = f'Invariant {invariant} is violated' if invariant else 'Model checking completed. No error has been found.'
    if (args[-3] != '-config' or Path(args[-2]).name != stem+'.cfg' or args[-1] != module
            or record['exit_code'] != (12 if invariant else 0) or message not in log):
        raise ValueError(f'unexpected replay result: {stem}')
    return log


def validate_replay(name, folder, mode, label, logs, negative=False, plan=None):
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
            if plan and not any(s['pc'][2] == len(plan['worker'])+1 and at_cut(name, s['s'], plan['value'])
                                for _, s in states):
                raise ValueError(f'replay missed planned cut: {stem}')
        if [json.loads(line) for line in (folder/(stem+'.ndjson')).read_text().splitlines()] != logs:
            raise ValueError(f'replay trace mismatch: {stem}')


def replay(work, spec, output, runner, command, env, merge, check):
    name = spec.parent.name
    mode = HUNTS[name][0]
    module = spec/'Plan.tla'
    plans = {}
    for label, cut in variants(name):
        folder = plan_folder(output/'worker_plan', label)
        folder.mkdir()
        source, cfg = inputs(name, cut)
        module.write_text(source)
        (folder/module.name).write_text(source)
        bfs(runner, module, cfg, folder, 'plan', 'Unreached')
        plan = schedule(name, folder/'plan.log.trace.json', cut)
        (folder/'inputs.json').write_text(json.dumps(plan, indent=2)+'\n')
        subprocess.run([*command, f"-define:{plan['setting']}={plan['value']}"], cwd=work,
                       env=dict(env, NRC_EXECUTOR_TRACES=str(folder)), timeout=300, check=True)
        logs, _ = merge(folder, mode, name)
        plans[label] = confirm(name, plan, logs)
        check(runner, spec, folder, mode, logs, label=label)
        # Same observed order, wrong result. The original matcher must reject it.
        change_result(name, logs)
        check(runner, spec, folder, mode, logs, label=label, negative='result')
    validate_plan(name, output/'worker_plan', plans, merge)
    return plans
