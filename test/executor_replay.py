"""Drive bounded admission counterexamples on real, gated executor lanes."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

from admission_contract import EXECUTOR, FAULTS
from campaign_report import pinned_hegel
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
                summary = json.loads(result.read_text())
                test, = summary['packages']['workspace_db']
                if (summary['total'] != 1 or summary['success'] != 1 or test['name'] != TEST
                        or test['success'] is not True or test['fail_reason'] is not None):
                    raise ValueError(f'unexpected replay test result: {result}')
                case[version] = dict(directory=folder.name, observations=observations(folder, plan, statuses))
            fixed, mutant = case['original']['observations'], case['mutant']['observations']
            differences = [a['job'] for a, b in zip(fixed, mutant, strict=True) if a != b]
            if differences != [len(reasons)]:
                raise ValueError(f'{rule}: unexpected divergence at {differences}')
            case['divergence'] = differences[0]
    return evidence
