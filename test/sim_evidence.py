"""Direct Linux observations for the three pilots. Never consume simulator logs."""
import json
import os
import shutil
import sys
from pathlib import Path

from run_mutation_audit import execute, mutate


SAMPLE = r'''
import "core:encoding/json"
import "core:fmt"
#assert(!NRC_SIMULATION)
linux_sample :: proc(name: string, state: $T) {
    data, err := json.marshal(state)
    assert(err == nil)
    defer delete(data)
    fmt.printfln("LINUX %s %s", name, string(data))
}
'''

# Only the disposable snapshot is instrumented. Preserve callback dispatch,
# release and completion ordering, including both possible retirement orders.
RELEASE = 'worker_db_release(job, pending)'
HOOKS = {
    'lifecycle': {
        'connection_close_barrier_linux_test.odin': [
            ('_: int, _: net.Network_Error) {', '_: int, err: net.Network_Error) {\n if err != nil do life_errors += 1'),
            ('connection_close(conn, false)', 'life_start(conn, &ctx)'),
            ('conn.pending_io, u32(2)', 'conn.pending_io, u32(3)'),
            # The extra receive pin can retire in a later tick than the send.
            ('for ctx.terminal_callbacks == 0 && time.since(start) < time.Second',
             'for (ctx.terminal_callbacks == 0 || life_received == 0) && time.since(start) < time.Second'),
            ('testing.expect_value(t, ctx.terminal_callbacks, 1)',
             'testing.expect_value(t, ctx.terminal_callbacks, 1)\n testing.expect_value(t, life_received, 1)'),
            ('testing.expect_value(t, td.connection_count, 0)',
             'life_sample("Run_Close")\n testing.expect_value(t, td.connection_count, 0)'),
            ('unexpected: [32]byte', 'next := life_reuse(replacement)\n defer connection_test_uninstall(next)\n unexpected: [32]byte')],
        'callbacks.odin': [
            ('defer connection_io_unpin(ctx)', 'defer { life_received += 1; life_sample("Run_Receive") }\n defer connection_io_unpin(ctx)'),
            ('finish_outbox_operation(io_ctx, item.action, sent, err)',
             'finish_outbox_operation(io_ctx, item.action, sent, err)\n life_sample("Run_Send")')]},
    'sqlite_completion': {
        'worker_db_test.odin': [
            ('paths[0] = path', 'paths[shard_for_workspace(transmute([]byte)string("worker-sqlite"))] = path'),
            ('worker_db_test_results = {}\n\tc :=', 'worker_db_test_results = {}\n if !task_handler_case {commit_run(t, path); return}\n c :=')],
        # nbio translates a zero-result TCP CQE to Connection_Closed. Inspect
        # the result before the callback clears the one-shot handle.
        'callbacks.odin': [('c.recv_completion = nil', '''
            commit_eof = received == 0 && c.recv_completion != nil && c.recv_completion.result == 0
            c.recv_completion = nil''')],
        'worker_db.odin': [
            ('did_work = true\n\t\tpending, exists', 'did_work = true\n commit_capture(commit_test, job)\n pending, exists'),
            ('pending.callback(c, pending.correlation, job)', '''
            index := job.request.request_id == commit_ids[0] ? 0 : 1
            commit_calls[index] += 1
            pending.callback(c, pending.correlation, job)'''),
            (RELEASE, RELEASE + '\n commit_sample(commit_test, pending.correlation == 703 ? "DeliverOld" : "DeliverNew")')]},
    'sqlite_streams': {
        'worker_db_test.odin': [
            ('fault != .None ? worker_db_test_spool_command : sqlite_execute_command', 'stream_pages'),
            ('c.verified_subject = "subject-a"\n\tif fault', 'c.verified_subject = "subject-a"\n if budget_case {stream_run(t, path, c); return}\n if fault')],
        'worker_db.odin': [(RELEASE, '''
            assert(!job.result.delivery_failed && job.result.status == 0)
            consumed := job.result.command.count
            if consumed > 0 do assert(job.result.command.spool.open && job.result.command.reading)
            worker_db_release(job, pending)
            stream_returned(pending.correlation, consumed)''')]},
}


def probe(work, folder, name, env):
    target = work/'linux_model_test.odin'
    if target.exists():
        raise ValueError('expected clean Linux probe snapshot')
    original = {}
    log = folder/'linux.log'
    try:
        for filename, hooks in HOOKS[name].items():
            path = work/filename
            source = original[path] = path.read_text()
            for old, new in hooks:
                source = mutate(source, dict(name=name, old=old, new=new))
            path.write_text(source)
        source = (work/'test/model_check'/name/'harness/linux.odin').read_text()
        target.write_text(source.replace('package main', 'package main\n' + SAMPLE))
        command = ['./test/run_odin_tests.sh', '.', '-define:ODIN_TEST_NAMES=main.test_linux_model',
                   '-define:ODIN_TEST_LOG_LEVEL=error']
        if execute(command, work, log, env, 300) or 'The test was successful.' not in log.read_text():
            raise RuntimeError(f'Linux probe failed: {log}')
    finally:
        target.unlink(missing_ok=True)
        for path, source in original.items():
            path.write_text(source)


FIELDS = {
    'lifecycle': 'pins sends receives closes callbacks errors retained mapped',
    'sqlite_completion': 'pending credits charged old_calls new_calls replies errors broadcasts',
    'sqlite_streams': 'pending credits frames reads consumed charged',
}
SOURCES = {
    'lifecycle': 'Linux loopback short send CQE, terminal send/receive callbacks, close state, handle and reused FD lookup.',
    'sqlite_completion': 'Linux EOF and FD reuse; captured creates checked via independent SQLite reads, worker callback entries, credits and decoded requester/subscriber outboxes.',
    'sqlite_streams': 'Linux executor spool and worker releases, pending map, port credits, Get_Task callback and decoded task-dependent outboxes. No cancellation.',
}
CONTROL = {
    'lifecycle': ('Start_Close', 'closes'),
    'sqlite_completion': ('DeliverOld', 'replies'),
    'sqlite_streams': ('ChunkB', 'frames'),
}
LINUX_LABELS = {
    'lifecycle': 'PartialError Start_Close Run_Send Run_Receive Run_Close Install_Replacement',
    'sqlite_completion': 'Create Commit EOF ReuseAndCreate DeliverOld CommitNew DeliverNew',
    'sqlite_streams': 'ChunkA SubmitB ChunkB Read',
}


def observations(name, folder):
    raw = (folder/'linux.log').read_text()
    if 'The test was successful.' not in raw:
        raise ValueError('missing successful Linux probe')
    allowed = set(LINUX_LABELS[name].split())
    events = []
    for line in raw.splitlines():
        if not line.startswith('LINUX '):
            continue
        _, label, data = line.split(' ', 2)
        state = json.loads(data)
        if (label not in allowed or not isinstance(state, dict) or set(state) != set(FIELDS[name].split())
                or any(type(v) is not (bool if k in ('charged', 'retained', 'mapped') else int)
                       for k, v in state.items())):
            raise ValueError('unexpected Linux observation')
        events.append((label, state))
    if {label for label, _ in events} != allowed:
        raise ValueError('missing Linux observation')
    return events


def consumer(name, module, events):
    # Embed the actual trace, not an environment path that can be rebound.
    # In the control run TLC must exhaust every possible single-site change
    # (e.g. a wrong visible frame count on ANY B chunk) without reaching Done.
    rows = []
    for label, state in events:
        record = ', '.join(f'{k} |-> {str(state[k]).upper()}' for k in FIELDS[name].split())
        rows.append(f'<<"{label}", [{record}]>>')
    site, field = CONTROL[name]
    return rf'''---- MODULE Linux ----
EXTENDS {module}, Sequences
CONSTANT Negative
VARIABLE cursor, bad
Samples == <<{', '.join(rows)}>>
Start == /\ Init /\ cursor = 0
         /\ bad \in IF Negative THEN {{i \in 1..Len(Samples): Samples[i][1] = "{site}"}} ELSE {{0}}
Match == /\ cursor < Len(Samples) /\ cursor' = cursor + 1 /\ UNCHANGED bad
         /\ Step /\ last' = Samples[cursor'][1]
         /\ LET state == Samples[cursor'][2] IN
              Observed' = IF cursor' = bad THEN [state EXCEPT !.{field} = @ + 1] ELSE state
Replay == Match \/ UNCHANGED <<vars, cursor, bad>>
Missing == ~(Done /\ cursor = Len(Samples))
====
'''


def config(negative):
    return f'CONSTANT Fault = "none"\nCONSTANT Negative = {str(negative).upper()}\nINIT Start\nNEXT Replay\nINVARIANT Missing\n'


def lifecycle_states(labels):
    # Only the order of the two terminal callbacks varies in this probe.
    if (len(labels) != 6 or labels[:2] != ['PartialError', 'Start_Close']
            or set(labels[2:4]) != {'Run_Send', 'Run_Receive'}
            or labels[4:] != ['Run_Close', 'Install_Replacement']):
        raise ValueError('invalid Linux close order')
    obs = dict(pins=2, sends=1, receives=1, closes=0, callbacks=0, errors=0, retained=True, mapped=True)
    yield dict(phase='open', failSend=False, obs=obs)
    yield dict(phase='open', failSend=True, obs=obs)
    obs = dict(obs, pins=3, mapped=False)
    yield dict(phase='closing', failSend=True, obs=obs)
    for label in labels[2:4]:
        obs = dict(obs, pins=obs['pins']-1, closes=int(obs['pins'] == 2))
        if label == 'Run_Send':
            obs.update(sends=0, callbacks=1, errors=1)
        else:
            obs.update(receives=0)
        yield dict(phase='closing', failSend=True, obs=obs)
    obs = dict(obs, pins=0, closes=0, retained=False)
    yield dict(phase='closed', failSend=True, obs=obs)
    yield dict(phase='reused', failSend=True, obs=dict(obs, mapped=True))


def completion_states(labels):
    # The Linux worker holds the captured old create across EOF and reuse.
    if labels != LINUX_LABELS['sqlite_completion'].split():
        raise ValueError('invalid Linux completion order')
    silent = dict(replies=0, errors=0, broadcasts=0)
    state = dict(old='idle', fresh='idle', connection='original', create=False, held=[], credits=0,
                 committed=[], old_calls=0, new_calls=0, frames=silent)
    yield state
    for changes in [
        dict(old='submitted', create=True, held=[703], credits=1),
        dict(old='ready', committed=[703]),
        dict(connection='closing'),
        dict(connection='replacement', fresh='submitted', held=[703, 901], credits=2),
        dict(old='done', held=[901], credits=1, old_calls=1, frames=dict(silent, broadcasts=1)),
        dict(fresh='ready', committed=[703, 901], frames=silent),
        dict(fresh='done', held=[], credits=0, new_calls=1, frames=dict(silent, replies=1, broadcasts=1)),
    ]:
        state = dict(state, **changes)
        yield state


def stream_states(labels):
    a = b = reads = 0
    joined = False
    yield dict(a=a, b=b, joined=joined, stopped=False,
               obs=dict(pending=2, credits=2, charged=True, frames=0, consumed=0, reads=0))
    for label in labels:
        size = 0
        if label == 'ChunkA' and a < 200 and (a < 64 or joined):
            size = min(32, 200-a)
            a += size
        elif label == 'SubmitB' and a == 64 and not joined:
            joined = True
        elif label == 'ChunkB' and joined and b < 200:
            size = min(32, 200-b)
            b += size
        elif label == 'Read' and a == 200 and not reads:
            reads = 1
        else:
            raise ValueError('invalid Linux stream order')
        credits = int(a < 200) + (1-reads) + int(joined and b < 200)
        yield dict(a=a, b=b, joined=joined, stopped=False,
                   obs=dict(pending=credits, credits=credits, charged=credits > 0, frames=size, consumed=size, reads=reads))
    if a != 200 or b != 200 or reads != 1:
        raise ValueError('incomplete Linux streams')


def verify(name, folder):
    from real_coverage import checked_run, connected
    from run_model_check import MODELS

    module = MODELS[name][0]
    events = observations(name, folder)
    source = Path(__file__).parent/'model_check'/name/f'{module}.tla'
    if ((folder/source.name).read_bytes() != source.read_bytes()
            or (folder/'Linux.tla').read_text() != consumer(name, module, events)):
        raise ValueError('Linux matcher or model differs from raw evidence')
    checked_run(folder, 'accepted', 'Linux', config(False), 'Missing')
    negative = checked_run(folder, 'control', 'Linux', config(True), None)
    # A fault at i gives one initial state, i-1 matches and i stutters.
    # Different bad indices never merge, so the longest prefix sets depth.
    labels = [label for label, _ in events]
    sites = [i for i, label in enumerate(labels, 1) if label == CONTROL[name][0]]
    distinct = sum(sites)
    stats = [line for line in negative.splitlines() if 'distinct states found,' in line
             or 'depth of the complete state graph search' in line]
    if stats != [f'{2*distinct} states generated, {distinct} distinct states found, 0 states left on queue.',
                 f'The depth of the complete state graph search is {max(sites)}.']:
        raise ValueError('incomplete Linux negative control')
    states = connected(folder, 'accepted', 'Linux', 'Match')
    replay = {'lifecycle': lifecycle_states, 'sqlite_completion': completion_states, 'sqlite_streams': stream_states}
    expected = [dict(state, cursor=i, bad=0, last=label) for i, (label, state) in
                enumerate(zip(['Init', *labels], replay[name](labels), strict=True))]
    # Compare complete states, including unchanged fields and JSON types (0 != false).
    if json.dumps(states, sort_keys=True) != json.dumps(expected, sort_keys=True):
        raise ValueError('invalid Linux model state')
    for (label, state), s in zip(events, states[1:], strict=True):
        if name == 'sqlite_completion':
            obs = dict(s['frames'], pending=len(s['held']), credits=s['credits'], charged=s['credits'] > 0,
                       old_calls=s['old_calls'], new_calls=s['new_calls'])
        else:
            obs = s['obs']
        if label != s['last'] or json.dumps(state, sort_keys=True) != json.dumps(obs, sort_keys=True):
            raise ValueError('Linux witness differs from worker sample')
    return labels


def run(work, output, name, runner, env):
    from run_model_check import MODELS

    folder = output/name/'linux'
    folder.mkdir()
    probe(work, folder, name, env)
    module = MODELS[name][0]
    shutil.copyfile(work/'test/model_check'/name/f'{module}.tla', folder/f'{module}.tla')
    (folder/'Linux.tla').write_text(consumer(name, module, observations(name, folder)))
    for stem, code in [('accepted', 12), ('control', 0)]:
        cfg = folder/f'{stem}.cfg'
        cfg.write_text(config(stem == 'control'))
        cmd = [sys.executable, '-B', runner, 'check', str(folder/'Linux.tla'), '--config', str(cfg),
               '--heap', '256m', '--log', str(folder/f'{stem}.log')]
        if execute(cmd, folder, folder/f'{stem}.runner', os.environ, 120) != code:
            raise RuntimeError(f'unexpected Linux replay result: {folder}/{stem}.log')
    return verify(name, folder)


def readings(name, child, dest):
    from run_model_check import ACTIONS

    recorded = child['models'][name].get('linux')
    if recorded is None:
        return {}  # Older simulation-only archives have no direct evidence.
    labels = verify(name, dest/name/'linux')
    if labels != recorded:
        raise ValueError('Linux action summary differs from witness')
    result = {}
    for op, names in ACTIONS[name].items():
        paths = [f'{name}/linux/accepted.log.trace.json step {i} ({label})'
                 for i, label in enumerate(labels, 1) if label in names.split()]
        if paths:
            result[op] = dict(status='covered', fields=FIELDS[name].split(), source=SOURCES[name],
                              traces=[f'{name}/linux/linux.log', *paths])
    return result
