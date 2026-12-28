"""Check connection lifetime and SQLite ordering against disposable Odin builds."""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys

import sim_evidence
import stream_intervals
from campaign_report import campaign_report, pinned_hegel
from run_mutation_audit import MUTATIONS, classify, execute, mutate

ROOT = Path(__file__).resolve().parents[1]
MODELS = {
    'lifecycle': ('Lifecycle', 'test_model_close_barrier', 'NRC_LIFECYCLE_TRACES', 6,
                  'connection.odin', {'early': 'CloseBarrier'}),
    'sqlite_streams': ('Streams', 'test_model_sqlite_streams', 'NRC_STREAM_TRACES', 3,
                       'runtime_simulation.odin', {'suffix': 'NoSuffix'}),
    'sqlite_completion': ('Completion', 'test_simulation_task_commit_across_socket_reuse',
                          'NRC_COMPLETION_TRACES', 12, 'worker_db.odin',
                          {'socket': 'NoStaleReply', 'drop': 'PeerNotified', 'double': 'NoDuplicateCompletion',
                           'drop_rejection': 'ExactlyOnce'}),
}

# Step operators and their emitted labels. On complete accepted schedules,
# CancelA followed by another A chunk implies the tail was discarded.
ACTIONS = {
    'lifecycle': dict(Partial='Partial PartialError', Begin='Start_Close', Retire='Run_Send Run_Receive',
                      Close='Run_Close', Reuse='Install_Replacement'),
    'sqlite_streams': dict(ChunkA='ChunkA CancelA', Join='SubmitB', ChunkB='ChunkB', Read='Read'),
    'sqlite_completion': dict(Submit='Create DeleteMissing', Capture='Commit Reject', EOF='EOF',
                              Reuse='ReuseAndCreate', DeliverOld='DeliverOld', CaptureNew='CommitNew',
                              DeliverNew='DeliverNew'),
}
TRIGGERS = {
    'lifecycle': ('failed_send', 'PartialError Start_Close Run_Send Run_Receive'),
    'sqlite_streams': ('discarded_tail', 'CancelA ChunkA'),
    'sqlite_completion': ('late_commit', 'Create ReuseAndCreate DeliverOld'),
}


def inject(source, fault):
    if fault == 'early':
        return mutate(source, dict(name=fault, old='c.pending_io != 1 do return', new='c.pending_io > 2 do return'))
    if fault == 'socket':
        # Save the FD at submission and use it instead of the generation at delivery.
        for old, new in [
            ('import "core:log"', 'import "core:log"\nimport "core:net"'),
            ('Worker_DB_Pending :: struct {', 'Worker_DB_Pending :: struct {\n\tsock: net.TCP_Socket,'),
            ('handle           = c.handle,', 'handle = c.handle,\n\t\tsock = c.sock,'),
            ('c := connection_get_by_handle(pending.handle)', 'c := connection_get(pending.sock)'),
        ]:
            source = mutate(source, dict(name=fault, old=old, new=new))
        return source
    if fault == 'drop_rejection':
        return mutate(source, dict(name=fault, old='pending.callback(c, pending.correlation, job)', new='''
            skip := false
            if c == nil && job.request.opcode == .C_DeleteTask && job.result.command.count == 1 {
                reply, err := pr.parseTaskListResponse(job.result.command.frames[0].payload, nil, nil)
                skip = err == nil && !reply.success && string(reply.error) == "Task not found"
            }
            if !skip do pending.callback(c, pending.correlation, job)'''))
    name = {'drop': 'sqlite-drop-disconnected-commit', 'double': 'sqlite-double-callback',
            'suffix': 'sqlite-publish-cancelled-suffix'}[fault]
    return mutate(source, next(m for m in MUTATIONS if m['name'] == name))


def simulate(work, case, env, model, fault=None):
    _, test, variable, count, _, _ = MODELS[model]
    traces = case / 'traces'
    traces.mkdir()
    log = case / 'simulation.log'
    command = ['./test/run_odin_tests.sh', '.', '-define:NRC_SIMULATION=true',
               '-define:ODIN_TEST_LOG_LEVEL=error', '-define:ODIN_TEST_NAMES=main.' + test]
    code = execute(command, work, log, {**env, variable: str(traces)}, 300)
    text = log.read_text()
    if fault:
        expected = {'early': 'close submitted with outstanding I/O',
                    'suffix': 'cancelled stream published a suffix',
                    'socket': 'nrc_sim_client_frame_count(sim, recipient) to be 0, got 1',
                    'drop': 'nrc_sim_client_opcode_count(sim, recipient, .S_TaskCreated) to be 1, got 0',
                    'drop_rejection': 'sim_commit_requests[0].calls to be 1, got 0',
                    'double': 'nrc_sim_client_opcode_count(sim, recipient, .S_TaskCreated) to be 1, got 2'}
        if classify(code, text, dict(test=test, failure=expected[fault])) != 'detected':
            raise RuntimeError(f'{fault}: expected a specific regression failure, see {log}')
    elif code or 'The test was successful.' not in text:
        raise RuntimeError(f'Simulation failed, see {log}')
    schedules = {}
    for path in sorted(traces.glob('*.ndjson')):
        events = [json.loads(line)['event'] for line in path.read_text().splitlines()]
        schedule = tuple(e['name'] for e in events)
        if schedule in schedules:
            raise RuntimeError(f'Duplicate schedule: {path}')
        schedules[schedule] = path
    if len(schedules) != count:
        raise RuntimeError(f'Expected {count} distinct schedules in {traces}')
    return schedules


def check(runner, spec, case, *, trace=None, violation=None, mismatch_line=None, config=None):
    module = MODELS[spec.name][0]
    if trace:
        module = 'Replay' if mismatch_line is None else 'Trace'
        config = spec / 'Replay.cfg' if module == 'Replay' else spec.parent / 'Trace.cfg'
        log = case / f'{trace.stem}.log'
    elif config:
        log = case / f'{config.stem}.log'
    else:
        config = spec / f'{module}.cfg'
        log = case / 'model.log'
        if violation:
            config = case / 'fault.cfg'
            config.write_text((spec / f'{module}.cfg').read_text().replace('"none"', f'"{case.name}"'))
    env = dict(os.environ, JSON=str(trace)) if trace else os.environ
    cmd = [sys.executable, '-B', runner, 'check', str(spec / f'{module}.tla'),
           '--config', str(config), '--heap', '256m', '--log', str(log)]
    runner_log = log.with_suffix('.runner.log')
    code = execute(cmd, spec, runner_log, env, 120)
    if not log.exists():
        raise RuntimeError(f'Specular Lite failed, see {runner_log}')
    text = log.read_text()
    if violation:
        if code == 12 and f'Invariant {violation} is violated' in text:
            states = json.loads(Path(str(log) + '.trace.json').read_text())['counterexample']['state']
            return [s for _, s in states[1:]]
    elif mismatch_line is not None:
        if code == 11 and 'Deadlock reached' in text:
            states = json.loads(Path(str(log) + '.trace.json').read_text())['counterexample']['state']
            if states[-1][1]['line'] == mismatch_line:
                return
    elif code == 0 and 'Model checking completed. No error has been found.' in text:
        stats = re.search(r'([\d,]+) states generated, ([\d,]+) distinct states found, 0 states left on queue', text)
        depth = re.search(r'The depth of the complete state graph search is (\d+)', text)
        if stats and depth:
            if not trace:
                print(f'{config.name}: {stats[0]}, depth {depth[1]}', flush=True)
            return dict(config=config.name, generated=int(stats[1].replace(',', '')),
                        distinct=int(stats[2].replace(',', '')), depth=int(depth[1]), exhausted=True)
    raise RuntimeError(f'Unexpected TLC result ({code}), see {log}')


def audit(spec, output, baseline):
    model = spec.name
    actions = ACTIONS[model]
    source = (spec / f'{MODELS[model][0]}.tla').read_text()
    step = next(line for line in source.splitlines() if line.startswith('Step == '))
    if set(step.removeprefix('Step == ').split(' \\/ ')) != set(actions):
        raise RuntimeError(f'{model}: update the Step coverage inventory')
    hits = {label: [path.name for seq, path in baseline.items() if label in seq]
            for labels in actions.values() for label in labels.split()}
    hunt, trigger = TRIGGERS[model]
    paths = []
    for seq, path in baseline.items():
        events = iter(seq)
        if all(label in events for label in trigger.split()):
            paths.append(path.name)
    covered = sum(any(hits[label] for label in labels.split()) for labels in actions.values())
    lines = [(spec / 'harness/trace-coverage.md').read_text().rstrip(), '',
             f'## Simulation coverage: {covered}/{len(actions)} Step actions', '',
             'Only complete TLC-accepted baseline traces count. Not production coverage.', '',
             '| Action | Event | Accepted traces |', '|---|---|---|']
    for action, labels in actions.items():
        for label in labels.split():
            lines.append(f'| {action} | {label} | {", ".join(hits[label]) or "missing"} |')
    lines += ['', f'Hunt {hunt} (ordered subsequence `{trigger}`): {", ".join(paths) or "missing"}.']
    (output / 'trace-coverage.md').write_text('\n'.join(lines) + '\n')
    if not paths or not all(hits.values()) or set().union(*baseline) != set(hits):
        raise RuntimeError(f'{model}: incomplete coverage, see {output / "trace-coverage.md"}')
    return dict(actions=covered, denominator=len(actions), events=hits, trigger_traces=paths)


def validate(work, output, report, model, runner, env):
    module = MODELS[model][0]
    output.mkdir()
    spec = work / 'test/model_check' / model
    template = (spec.parent / 'Trace.tla.in').read_text()
    (spec / 'Trace.tla').write_text(template.replace('@MODEL@', module))
    # Fairness only drives the trace cursor. Keep the deadlock-only wrapper for
    # negative replays so a temporal error cannot mask the first mismatched line.
    (spec / 'Replay.tla').write_text(r'''---- MODULE Replay ----
EXTENDS Trace
allVars == <<vars, line>>
ReplaySpec == Start /\ [][Advance]_allVars /\ WF_allVars(Advance)
TraceMatched == <>(line = Len(Log) + 1 /\ Done)
====
''')
    (spec / 'Replay.cfg').write_text('CONSTANT Fault = "none"\nSPECIFICATION ReplaySpec\nPROPERTIES TraceMatched\n')
    print(model, flush=True)
    baseline = simulate(work, output, env, model)
    for trace in baseline.values():
        check(runner, spec, output, trace=trace)
    report['validated'] = len(baseline)
    report['coverage'] = audit(spec, output, baseline)
    print(f'{len(baseline)} simulation traces accepted', flush=True)
    return baseline


def hunt(runner, spec, output, report):
    config = spec / f'MC_hunt_{TRIGGERS[spec.name][0]}.cfg'
    if list(spec.glob('MC_hunt_*.cfg')) != [config]:
        raise RuntimeError(f'{spec.name}: update hunt inventory')
    report['hunt'] = check(runner, spec, output, config=config)
    probe = output / 'premise.cfg'
    probe.write_text(config.read_text() + '\nINVARIANT Unreached\n')
    witness = check(runner, spec, output, config=probe, violation='Unreached')
    report['hunt']['premise_witness'] = [state['last'] for state in witness]


def write_results(output, models, complete):
    findings = dict(schema_version='2', system='NRC simulation: ' + ', '.join(models),
                    generated_by='validation-workflow', workflow_complete=False, findings=[])
    (output / 'findings.json').write_text(json.dumps(findings, indent=2) + '\n')
    lines = ['# Bounded simulation pilots', '',
             'No violations found in the selected baseline and hunt configurations.' if complete else
             'Incomplete. Inspect summary.json and TLC logs before classifying any failure. '
             'Rerun the selected campaign; missing checks are not passes.', '',
             'These are finite safety checks, not production or liveness proofs. '
             'Premise probes and injected mutants are expected failures, not findings.', '',
             '| Pilot | Exhausted BFS | Distinct states | Depth |', '|---|---|---:|---:|']
    for model, result in models.items():
        for key in ('model', 'hunt'):
            if run := result.get(key):
                lines.append(f'| {model} | {run["config"]} | {run["distinct"]} | {run["depth"]} |')
    for model, result in models.items():
        witness = result.get('hunt', {}).get('premise_witness', [])
        lines += ['', f'{model}: {result.get("validated", 0)} validated traces. '
                  f'Premise: {" → ".join(witness) or "not verified"}.']
    lines += ['', '## Linux observations', '',
              'Only complete Linux witnesses with rejected controls count. Action coverage does not imply '
              'coverage of every event variant or ordering. See each model’s linux/ directory.']
    for model, result in models.items():
        observed = set(result.get('linux', [])) if complete else set()
        missing = [op for op, labels in ACTIONS[model].items() if observed.isdisjoint(labels.split())]
        total = len(ACTIONS[model])
        lines.append(f'- {model}: {total-len(missing)}/{total} real actions. Missing: {", ".join(missing) or "none"}.')
    lines += ['', 'Manual classification remains open. Review the logs and replay each unexpected '
              'counterexample against the unmodified implementation. Distinguish implementation bugs '
              'from model, harness or environment errors. Record the evidence and disposition in '
              'findings.json, then rerun affected checks.']
    (output / 'bug-report.md').write_text('\n'.join(lines) + '\n')


def replay_mutations(work, output, report, model, runner, env, baseline):
    _, _, _, _, filename, faults = MODELS[model]
    spec = work / 'test/model_check' / model
    source = work / filename
    original = source.read_text()
    report['replayed'] = {}
    for fault, violation in faults.items():
        case = output / fault
        case.mkdir()
        witness = check(runner, spec, case, violation=violation)
        prefix = tuple(s['last'] for s in witness)
        print(f'{violation}: {" -> ".join(prefix)}', flush=True)
        if not any(s[:len(prefix)] == prefix for s in baseline):
            raise RuntimeError('No simulator schedule covers this counterexample')
        source.write_text(inject(original, fault))
        try:
            replay = simulate(work, case, env, model, fault)
        finally:
            source.write_text(original)
        # Independent streams may interleave differently after the witness ends.
        trace = next(path for s, path in replay.items() if s[:len(prefix)] == prefix)
        events = [json.loads(line)['event'] for line in trace.read_text().splitlines()]
        for event, state in zip(events, witness):
            expected = state.get('obs')
            if expected is None:
                expected = dict(state['frames'], pending=len(state['held']), credits=state['credits'],
                                charged=state['credits'] > 0, old_calls=state['old_calls'],
                                new_calls=state['new_calls'])
            if event['state'] != expected:
                raise RuntimeError(f'{trace}: replay differs from TLC at {event["name"]}')
        check(runner, spec, case, trace=trace, mismatch_line=len(prefix))
        report['replayed'][fault] = dict(invariant=violation, actions=prefix, trace=str(trace))
        print(f'{fault}: reproduced in Odin and rejected by the original model', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--mutations', action='store_true', help='also replay fault scenarios')
    parser.add_argument('--model', choices=MODELS, help='check one model instead of all three')
    parser.add_argument('--output', type=Path, help='new report directory')
    args = parser.parse_args()
    with campaign_report(ROOT, 'model-check', args) as (work, output, report):
        models = report['models'] = {m: {} for m in ([args.model] if args.model else MODELS)}
        try:
            runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'], cwd=work, text=True).strip()
            env = dict(os.environ, HEGEL_LIBHEGEL_PATH=pinned_hegel(ROOT, work), NRC_ODIN_TEST_RUNS='1')
            baselines = {m: validate(work, output / m, result, m, runner, env) for m, result in models.items()}
            for m, result in models.items():
                result['linux'] = sim_evidence.run(work, output, m, runner, env)
            if 'sqlite_streams' in models:
                report['intervals'] = {'sqlite_streams': stream_intervals.run(work, output, runner, env)}
            for m, result in models.items():
                result['model'] = check(runner, work / 'test/model_check' / m, output / m)
            for m, result in models.items():
                hunt(runner, work / 'test/model_check' / m, output / m, result)
            if args.mutations:
                for m, result in models.items():
                    replay_mutations(work, output / m, result, m, runner, env, baselines[m])
            report['status'] = 'passed'
        finally:
            write_results(output, models, report['status'] == 'passed')
