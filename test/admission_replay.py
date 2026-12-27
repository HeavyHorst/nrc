"""Replay the two Admission.Progress lassos on an uninstrumented campaign snapshot."""
import json
import os
from pathlib import Path
import subprocess

from campaign_report import pinned_hegel
from run_mutation_audit import classify, mutate


ROOT = Path(__file__).resolve().parent.parent
TEST = 'test_worker_db_monitor_byte_retry'
CYCLES = 2


def schedule(path, pressure):
    trace = json.loads(path.read_text())
    witness = trace['counterexample']
    states, actions = witness['state'], witness['action']
    expected = {
        'slots': [('tick', 48, 'Tick'), ('drain', 48, 'Drain'), ('refill', 16, 'Refill')],
        'bytes': [('tick', 2, 'Tick'), ('drain', 2, 'Drain'), ('retry', 1, 'Tick'), ('refill', 1, 'Refill')],
    }[pressure]
    if (trace['vars'] != ['used', 'phase'] or len(states) != len(expected) or len(actions) != len(states)):
        raise ValueError(f'wrong Admission cycle shape: {path}')
    cycle = []
    for i, (src, action, dst) in enumerate(actions):
        index, state = src
        if (any(type(node[0]) is not int or type(node[1]['used']) is not int for node in (states[i], src, dst))
                or index != i + 1
                or set(state) != {'used', 'phase'} or action['location']['module'] != 'Admission'
                or (state['phase'], state['used'], action['name']) != expected[i]
                or src != states[i] or dst != states[(i + 1) % len(states)]):
            raise ValueError(f'wrong Admission transition {i + 1}: {path}')
        # Retry is an observation of the synchronous attempt inside release,
        # not another call to the worker timer.
        name = 'Retry' if state['phase'] == 'retry' else action['name']
        cycle.append(dict(action=name, used=dst[1]['used']))
    return [dict(action='Init', used=states[0][1]['used'])] + cycle * CYCLES


def observations(log, steps, pressure, fixed):
    rows = []
    for line in log.read_text().splitlines():
        if line.startswith('ADMISSION '):
            _, reserve, action, used, released, rejected, retry, pending = line.split()
            rows.append(dict(read_reserve=int(reserve), action=action, used=int(used), released=int(released),
                             rejected=int(rejected), retry=int(retry), pending=int(pending)))
    expected = []
    for reserve in ([0] if pressure == 'slots' else [0, 1 << 20]):
        released = rejected = 0
        capacity = steps[0]['used']
        for step in steps:
            action, used = step['action'], step['used']
            admitted = fixed and action == 'Drain'
            if action == 'Tick':
                rejected += 1
            if action == 'Drain':
                released += 1 if fixed else capacity - used
                if pressure == 'bytes' and not fixed:
                    rejected += 1
            expected.append(dict(read_reserve=reserve, action=action, used=capacity if admitted else used,
                                 released=released, rejected=rejected, retry=int(action != 'Init' and not admitted),
                                 pending=int(admitted)))
            if admitted:
                break
    if rows != expected:
        raise ValueError(f'unexpected {pressure} worker transitions: {log}')
    return rows


def replay(work, output, report):
    output = output.resolve()
    evidence = report['admission_replay'] = {}
    worker = work / 'worker_db.odin'
    executor = work / 'workspace_db/executor_linux.odin'
    if 'maintenance_tick' in worker.read_text() or 'pressure_mark' in executor.read_text():
        raise ValueError('restore maintenance campaign instrumentation before Admission replay')
    retry = 'if retry do worker_db_submit_monitor_maintenance()'
    credit = 'request.operation == .Get_Task || request.operation == .Command) && !take_credit'
    env = dict(os.environ, HEGEL_LIBHEGEL_PATH=pinned_hegel(ROOT, work), NRC_ODIN_TEST_RUNS='1')
    for pressure, trace, path, mutant, old, new in [
        ('slots', 'saturation', worker, 'no_retry', retry, '_ = retry'),
        ('bytes', 'byte_saturation', executor, 'frame_reserve', credit,
         credit.replace(')', ' || request.operation == .Monitor_Maintenance)')),
    ]:
        witness = output / f'{trace}.log.trace.json'
        steps = schedule(witness, pressure)
        plan = output / f'{pressure}.schedule.json'
        plan.write_text(json.dumps(steps, indent=2) + '\n')
        case = evidence[pressure] = dict(trace=witness.name, schedule=plan.name, cycles=CYCLES, mutant=mutant)
        source = path.read_text()
        changed = mutate(source, dict(name=mutant, old=old, new=new))
        for fixed, name in [(True, 'slot_worker' if pressure == 'slots' else 'byte_worker'), (False, mutant)]:
            log, result = output / f'{name}.log', output / f'{name}.json'
            result.unlink(missing_ok=True)
            try:
                if not fixed:
                    path.write_text(changed)
                with log.open('w') as stream:
                    run = subprocess.run(['./test/run_odin_tests.sh', '.', '-define:ODIN_TEST_LOG_LEVEL=error',
                                          f'-define:ODIN_TEST_NAMES=main.{TEST}', f'-define:NRC_ADMISSION_TRACE={plan}',
                                          f'-define:ODIN_TEST_JSON_REPORT={result}'], cwd=work, env=env,
                                         stdout=stream, stderr=subprocess.STDOUT)
            finally:
                if not fixed:
                    path.write_text(source)
            # Both harness runs must succeed. A failing test is never a witness.
            if (run.returncode or not result.is_file()
                    or classify(0, log.read_text(), dict(test=TEST)) != 'survived'):
                raise ValueError(f'worker replay failed: {log}')
            summary = json.loads(result.read_text())
            test, = summary['packages']['main']
            if (summary['total'] != 1 or summary['success'] != 1 or test['name'] != TEST
                    or test['success'] is not True or test['fail_reason'] is not None):
                raise ValueError(f'unexpected worker test result: {result}')
            rows = observations(log, steps, pressure, fixed)
            case['fixed' if fixed else 'historical'] = dict(log=log.name, result=result.name, observations=rows)
            if pressure == 'bytes':
                report[name] = 'admitted' if fixed else 'missed first release'
