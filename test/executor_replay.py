"""Drive bounded admission counterexamples on real, gated executor lanes."""
from concurrent.futures import ThreadPoolExecutor
import itertools
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

from admission_contract import EXECUTOR, FAULTS
from campaign_report import pinned_hegel
from model_hunts import bfs, bfs_result
from run_mutation_audit import mutate


ROOT = Path(__file__).resolve().parents[1]
MIB = 1 << 20
TEST = 'test_admission_replay'
# Independent BurstReasons prefixes from MC.tla, through the first violation.
ORIGINAL = {'BurstReasons': [0, 0, 0, 0, 2], 'Admission': [0, 2, 0]}
COUNT = ('order.outstanding >= CONNECTION_MAX_REQUESTS {\n'
         '\t\tif rejection != nil do rejection^ = .Connection_Limit')
MUTATIONS = {
    'BurstReasons': (COUNT, COUNT.replace('.Connection_Limit', '.Worker_Limit')),
    'Admission': ('if bytes > remaining^ do return false', 'if bytes >= remaining^ do return false'),
}


def transitions(trace):
    """Only finite paths, never a projected subsequence or a lasso."""
    witness = trace['counterexample']
    states, actions = witness['state'], witness['action']
    if not actions or len(states) != len(actions) + 1:
        raise ValueError('expected a nonempty finite TLC witness')
    for i, (src, action, dst) in enumerate(actions):
        if (src != states[i] or dst != states[i+1] or type(src[0]) is not int or type(dst[0]) is not int
                or src[0] != i+1 or dst[0] != i+2):
            raise ValueError(f'disconnected TLC transition {i+1}')
        yield src[1], action, dst[1]


def balances(live):
    writes = [step for step in live if step['write']]
    return dict(credits=len(live), bytes=sum(MIB + s['extra'] for s in live),
                writers=len(writes), writer_bytes=sum(MIB + s['extra'] for s in writes))


def schedule(trace, rule):
    mode, = [m for m, _, _, _, name in FAULTS if name == rule]
    expected = ORIGINAL[rule]
    plan = dict(mode=mode, slots=12 if mode == 1 else 9, budget=5*MIB+1 if mode == 1 else 16*MIB,
                reserved_bytes=MIB+1 if mode == 1 else 0, attempts=[])
    edges = list(transitions(trace))
    if trace['vars'] != ['s'] or len(edges) != len(expected):
        raise ValueError(f'unexpected {rule} prefix')
    zero = {str(k): 0 for k in range(7)}
    state = dict(n=0, slots=0, bytes=0, writers=0, wb=0, count=zero.copy(), cost=zero.copy(), wc=zero.copy(),
                 reason=0, accepted=[], pending=[], posted=[], released=[], held=[], second=False, closed=False, checked=False)
    if json.dumps(edges[0][0], sort_keys=True) != json.dumps({'s': state}, sort_keys=True):
        raise ValueError('wrong admission initial state')
    live = []
    for i, (_, action, dst) in enumerate(edges, 1):
        job = action['context'].get('j')
        if (action['name'] != 'Attempt' or action['location']['module'] != 'base'
                or action['parameters'] != ['j'] or type(job) is not int or job != i):
            raise ValueError(f'unsupported admission transition {i}')
        # In both supported prefixes all attempts use key 1, before any return.
        step = dict(job=job, key=1, write=mode == 1 or job == 1, extra=mode == 1 and job == 2)
        plan['attempts'].append(step)
        reason = dst['s']['reason']
        if type(reason) is not int or reason != (expected[i-1] if i < len(edges) else (2 if mode == 1 else 3)):
            raise ValueError(f'wrong {rule} witness verdict at {i}')
        if not reason:
            live.append(step)
            state['accepted'].append(job)
            state['pending'].append(job)
        b = balances(live)
        state.update(n=i, reason=reason, slots=b['credits'], bytes=b['bytes'], writers=b['writers'], wb=b['writer_bytes'])
        state['count']['1'], state['cost']['1'], state['wc']['1'] = b['credits'], b['bytes'], b['writers']
        if json.dumps(dst, sort_keys=True) != json.dumps({'s': state}, sort_keys=True):
            raise ValueError(f'inconsistent admission state at {i}')
    return plan, [dst['s']['reason'] for _, _, dst in edges]


def observations(folder, plan, reasons):
    def lane(tid):
        path = folder / f"{plan['mode']}-{tid}.ndjson"
        return [json.loads(line) for line in path.read_text().splitlines()]

    rows, live = [], []
    worker = lane(2)
    if len(worker) < len(plan['attempts']):
        raise ValueError(f'{folder}: incomplete replay')
    for step, reason in zip(plan['attempts'], reasons, strict=True):
        if reason == 0:
            live.append(step)
        b = balances(live)
        expected = dict(op='attempt', job=step['job'], key=step['key'], write=step['write'],
                        counter=MIB + step['extra'], status=reason, accepted=reason == 0, **b,
                        own_slots=b['credits'], own_bytes=b['bytes'], own_writes=b['writers'])
        event = worker[len(rows)]
        row = {k: event[k] for k in expected}
        if any(type(row[k]) is not type(v) or row[k] != v for k, v in expected.items()):
            raise ValueError(f'{folder}: expected {expected}, observed {row}')
        rows.append(row)
    ids = [step['job'] for step in live]
    tail = worker[len(rows):]
    publishes = lane(0) + lane(1)
    if ([(e['op'], e['job']) for e in tail] != [(op, j) for op in ('receive', 'release') for j in ids]
            or sorted(e['job'] for e in publishes) != ids
            or any(e['op'] != 'publish' or e['start'] < worker[len(rows)-1]['stop'] for e in publishes)
            or any(e['status'] or e['more'] for e in publishes + tail)
            or any(tail[-1][k] for k in ('credits', 'bytes', 'writers', 'writer_bytes', 'own_slots', 'own_bytes', 'own_writes'))):
        raise ValueError(f'{folder}: unexpected publication or drain')
    return rows


def check_result(result):
    summary = json.loads(result.read_text())
    test, = summary['packages']['workspace_db']
    if (summary['total'] != 1 or summary['success'] != 1 or test['name'] != TEST
            or test['success'] is not True or test['fail_reason'] is not None):
        raise ValueError(f'unexpected replay test result: {result}')


def replay(work, output):
    output = output.resolve()
    env = dict(os.environ, HEGEL_LIBHEGEL_PATH=pinned_hegel(ROOT, work), NRC_ODIN_TEST_RUNS='1')
    evidence = {}
    with tempfile.TemporaryDirectory(prefix='nrc-replay-') as tmp:
        scratch = Path(tmp)
        for directory in work.iterdir():
            if directory.is_dir() and directory.name != 'workspace_db':
                (scratch / directory.name).symlink_to(directory.resolve())
        db = shutil.copytree(work / 'workspace_db', scratch / 'workspace_db')
        shutil.copyfile(work / 'test/model_check/admission/harness/replay.odin', db / 'replay_test.odin')
        path = scratch / EXECUTOR
        original = path.read_text()
        for rule, (old, new) in MUTATIONS.items():
            witness = output / f'mutant_{rule}.log.trace.json'
            plan, reasons = schedule(json.loads(witness.read_text()), rule)
            plan_file = output / f'{rule}.schedule.json'
            plan_file.write_text(json.dumps(plan, indent=2) + '\n')
            mutation = dict(name=rule, old=old, new=new)
            case = evidence[rule] = dict(trace=witness.name, schedule=plan_file.name, bounds=plan,
                                         mutation=mutation, witness_status=reasons)
            for version, source, statuses in [('original', original, ORIGINAL[rule]),
                                              ('mutant', mutate(original, mutation), reasons)]:
                path.write_text(source)
                folder = output / f'replay_{rule}_{version}'
                folder.mkdir()
                result = folder / 'result.json'
                with (folder / 'run.log').open('w') as log:
                    subprocess.run(['./test/run_odin_tests.sh', 'workspace_db',
                                    f'-define:ODIN_TEST_NAMES=workspace_db.{TEST}',
                                    f'-define:NRC_REPLAY_PLAN={plan_file}', f'-define:ODIN_TEST_JSON_REPORT={result}'],
                                   cwd=scratch, env=dict(env, NRC_EXECUTOR_TRACES=str(folder)),
                                   stdout=log, stderr=subprocess.STDOUT, check=True, timeout=300)
                check_result(result)
                case[version] = dict(directory=folder.name, observations=observations(folder, plan, statuses))
            fixed, mutant = case['original']['observations'], case['mutant']['observations']
            differences = [a['job'] for a, b in zip(fixed, mutant, strict=True) if a != b]
            if differences != [len(reasons)]:
                raise ValueError(f'{rule}: unexpected divergence at {differences}')
            case['divergence'] = differences[0]
    return evidence


# Retain release history so TLC does not merge permutations with identical
# balances. The worker can choose the release order, not which lane runs first.
ORDERS = r'''---- MODULE Orders ----
EXTENDS MC, TLC
VARIABLE history
Start == Init /\ history = <<>>
Advance ==
    /\ s.n < 7
    /\ \/ /\ history' = history
          /\ \/ Attempt(s.n+1)
             \/ /\ s.n = Burst
                /\ \E j \in Jobs : Publish(j) \/ Receive(j)
       \/ /\ Len(history) < 3
          /\ \E j \in Jobs : Release(j) /\ history' = Append(history,j)
Report == IF s.n = 7 THEN PrintT(<<"retry", history, s.reason>>) ELSE TRUE
====
'''
ORDER_CFG = '''CONSTANT Mode = 5
INIT Start
NEXT Advance
INVARIANTS Balance Ownership Limits BurstReasons Report
CHECK_DEADLOCK FALSE
'''
REPEAT = dict(name='repeat_writer_slots', old='port.writer_in_flight >= max(1, writer_capacity / 2)',
              new='port.writer_in_flight >= max(1, writer_capacity / 2 - 1)')


def order_plan(order):
    if (len(order) > 3 or any(type(j) is not int or not 1 <= j <= 5 for j in order)
            or len(set(order)) != len(order)):
        raise ValueError('invalid release order')
    return dict(mode=5, slots=5, budget=16*MIB, reserved_bytes=0, releases=list(order),
                attempts=[dict(job=j, key=k, write=j in (1, 6, 7), extra=False)
                          for j, k in enumerate((1, 2, 3, 4, 5, 1, 1), 1)])


def read_orders(folder):
    log = folder/'orders.log'
    record = json.loads((folder/'orders.log.run.json').read_text())
    args = record['command']
    if ((folder/'Orders.tla').read_text() != ORDERS or (folder/'orders.cfg').read_text() != ORDER_CFG
            or args[-3] != '-config' or Path(args[-2]).name != 'orders.cfg' or args[-1] != 'Orders.tla'):
        raise ValueError('unexpected order search')
    stats = bfs_result(folder/'Orders.tla', ORDER_CFG, log, 'orders', None, record['exit_code'])
    orders = {}
    for ids, reason in re.findall(r'^<<"retry", <<([\d, ]*)>>, (\d+)>>$', log.read_text(), re.M):
        order = tuple(map(int, ids.split(', '))) if ids else ()
        if order in orders or int(reason) != (0 if order else 3):
            raise ValueError(f'inconsistent TLC retry: {order}')
        orders[order] = int(reason)
    expected = {p for n in range(4) for p in itertools.permutations(range(1, 6), n)}
    if orders.keys() != expected:
        raise ValueError('incomplete TLC release orders')
    return orders, stats


def order_status(folder, order):
    plan = order_plan(order)
    if json.dumps(json.loads((folder/'inputs.json').read_text()), sort_keys=True) != json.dumps(plan, sort_keys=True):
        raise ValueError('wrong replay input')
    check_result(folder/'result.json')
    writer, reader, worker = [[json.loads(line) for line in (folder/f'5-{i}.ndjson').read_text().splitlines()]
                             for i in range(3)]
    if len(worker) <= 11+len(order) or any(e['op'] != 'publish' for e in writer + reader):
        raise ValueError(f'{folder}: missing retry or wrong lane event')
    for lane in (writer, reader, worker):
        previous = 0
        for e in lane:
            if (any(type(e[k]) is not int for k in ('job', 'start', 'stop'))
                    or not previous <= e['start'] <= e['stop']):
                raise ValueError(f'{folder}: invalid job or interval')
            previous = e['stop']
    retry = worker[11+len(order)]
    reason = retry['status']
    received = [e['job'] for e in worker[6:11]]
    accepted = [1, 2, 3, 4, 5] + ([] if reason else [7])
    expected = [('attempt', j) for j in range(1, 7)] + [('receive', j) for j in received]
    expected += [('release', j) for j in order] + [('attempt', 7)]
    if not reason:
        expected.append(('receive', 7))
    expected += [('release', j) for j in accepted if j not in order]
    if (sorted(received) != [1, 2, 3, 4, 5] or type(reason) is not int or reason not in range(4)
            or [(e['op'], e['job']) for e in worker] != expected
            or [e['job'] for e in writer] != [j for j in accepted if j in (1, 7)]
            or sorted(e['job'] for e in reader) != [2, 3, 4, 5]):
        raise ValueError(f'{folder}: wrong worker order or publications')
    received_at = {e['job']: e['stop'] for e in worker if e['op'] == 'receive'}
    live = {}
    for e in worker + writer + reader:
        j = e['job']
        step = plan['attempts'][j-1]
        fields = dict(key=step['key'], status=0, more=False, failed=False)
        if e['op'] == 'attempt':
            status = 3 if j == 6 else reason if j == 7 else 0
            fields.update(status=status, accepted=not status, counter=MIB, write=step['write'])
            if not status:
                live[j] = step
        elif e['op'] == 'release':
            del live[j]
        if e['op'] == 'publish':
            if e['start'] < (retry['start'] if j == 7 else worker[5]['stop']):
                raise ValueError('early publication')
            if e['start'] > received_at[j]:
                raise ValueError(f'{folder}: received job {j} before publication')
        else:
            own = balances([s for s in live.values() if s['key'] == step['key']])
            fields.update(**balances(live.values()), own_slots=own['credits'], own_bytes=own['bytes'],
                          own_writes=own['writers'])
        if any(type(e[k]) is not type(v) or e[k] != v for k, v in fields.items()):
            raise ValueError(f'{folder}: inconsistent {e["op"]} for {j}')
    return reason


def minimal(order, failures):
    # Every subsequence has its own TLC verdict and independent executor run.
    return next(p for n in range(len(order)+1) for p in itertools.combinations(order, n)
                if failures.get(p) == failures[order])


def label(order):
    return 'release_' + (''.join(map(str, order)) or 'none')


def run_orders(work, folder, orders, env):
    db = work/'workspace_db'
    shutil.copyfile(work/'test/model_check/admission/harness/replay.odin', db/'replay_test.odin')
    path = work/EXECUTOR
    original = path.read_text()
    binary = work/'order-test'
    try:
        for version in ('original', 'mutant'):
            if version == 'mutant':
                path.write_text(mutate(original, REPEAT))
            subprocess.run([env.get('ODIN_BIN', 'odin'), 'build', 'workspace_db', '-build-mode:test',
                            f'-define:ODIN_TEST_NAMES=workspace_db.{TEST}', '-define:HEGEL_REQUIRED=true',
                            '-define:ODIN_TEST_TRACK_MEMORY=true', '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true',
                            '-define:ODIN_TEST_JSON_REPORT=result.json', f'-out:{binary}'],
                           cwd=work, env=env, check=True, timeout=300)

            def execute(dest, order):
                dest.mkdir(parents=True)
                (dest/'inputs.json').write_text(json.dumps(order_plan(order), indent=2)+'\n')
                with (dest/'run.log').open('w') as log:
                    subprocess.run([binary], cwd=dest, env=dict(env, NRC_EXECUTOR_TRACES=str(dest)),
                                   stdout=log, stderr=subprocess.STDOUT, check=True, timeout=60)
                return order_status(dest, order)

            # Fresh processes have separate SQLite files, gates and reports.
            with ThreadPoolExecutor(max_workers=4) as pool:
                statuses = pool.map(lambda p: execute(folder/version/label(p), p), orders)
                failures = {p: (orders[p], status) for p, status in zip(orders, statuses, strict=True)
                            if status != orders[p]}
            for order in sorted({minimal(p, failures) for p in failures}):
                if execute(folder/version/'regressions'/label(order), order) != failures[order][1]:
                    raise ValueError(f'non-reproducible retry: {order}')
            if version == 'original' and failures:
                raise ValueError(f'unexpected executor retry, see {folder/version/"regressions"}')
    finally:
        path.write_text(original)
        (db/'replay_test.odin').unlink()


def order_evidence(folder, selected=None):
    orders, stats = read_orders(folder)
    if selected is not None:
        orders = {p: status for p, status in orders.items() if p in selected}
    failures = {}
    for p, expected in orders.items():
        fixed = order_status(folder/'original'/label(p), p)
        mutant = order_status(folder/'mutant'/label(p), p)
        if fixed != expected or mutant != (2 if p and 1 not in p else expected):
            raise ValueError(f'unexpected retry verdicts for {p}: {fixed}, {mutant}')
        if mutant != fixed:
            failures[p] = (fixed, mutant)
    reductions = {label(p): label(minimal(p, failures)) for p in failures}
    regressions = {}
    for p in sorted({minimal(p, failures) for p in failures}):
        dest = folder/'mutant'/'regressions'/label(p)
        if order_status(dest, p) != failures[p][1]:
            raise ValueError(f'failed to reproduce retry: {p}')
        regressions[label(p)] = str((dest/'inputs.json').relative_to(folder))
    return dict(exploration=stats, orders=len(orders), mutation=REPEAT, divergences=len(failures),
                reductions=reductions, regressions=regressions)


def validate_orders(folder, evidence):
    if order_evidence(folder) != evidence:
        raise ValueError('release orders differ from replay evidence')


def explore_orders(work, output, runner, env, replay_input=None):
    folder = output/'release_orders'
    folder.mkdir()
    module = work/'test/model_check/admission/spec/Orders.tla'
    module.write_text(ORDERS)
    (folder/module.name).write_text(ORDERS)
    bfs(runner, module, ORDER_CFG, folder, 'orders')
    orders, _ = read_orders(folder)
    if replay_input is not None:
        plan = json.loads(Path(replay_input).read_text())
        order = tuple(plan['releases'])
        if json.dumps(plan, sort_keys=True) != json.dumps(order_plan(order), sort_keys=True):
            raise ValueError('invalid regression input')
        orders = {p: orders[p] for n in range(len(order)+1) for p in itertools.combinations(order, n)}
    run_orders(work, folder, orders, env)
    return order_evidence(folder, orders)
