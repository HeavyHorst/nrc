"""Check a socket operation and its independent peer alongside each serial replay."""
from copy import deepcopy
import json

from interval_replay import check_intervals, recheck_intervals


MODELS = {'duplex', 'recovery', 'close_reuse'}
CONTROLS = {'owner', 'peer', 'time'}
SEND, READ, DETACH = 1, 2, 3


def expected(model, case):
    # Rows are always [owner, peer], even when the peer produces the byte.
    if model == 'duplex':
        return [[SEND, 1, 42], [READ, 1, 42]]
    if model == 'recovery':
        value = 41 if case == 'cancel_error' else 45
        return [[READ, 1, value], [SEND, 1, value]]
    if model == 'close_reuse':
        return [[DETACH, 3 if case == 'extra_pin' else 2, 0], [READ, 0, 0]]
    raise ValueError(model)


def validate_rows(model, case, rows, order=None):
    if (len(rows) != 2 or any(len(r) != 6 or any(type(x) is not int or x < 0 for x in r)
                              or not r[0] or r[1] >= r[2] for r in rows)):
        raise ValueError(f'{case}: invalid socket calls')
    owner, peer = rows
    if owner[0] == peer[0] or max(owner[1], peer[1]) >= min(owner[2], peer[2]):
        raise ValueError(f'{case}: no independent peer overlap')
    if [r[3:] for r in rows] != expected(model, case):
        raise ValueError(f'{case}: incorrect socket outcome')
    if order is not None and order != ([2, 1] if model == 'recovery' else [1, 2]):
        raise ValueError(f'{case}: read before data or shutdown')


def observations(traces, model, mode, case):
    rows = json.loads((traces / f'{mode}-io.json').read_text())
    validate_rows(model, case, rows)
    # Tie the measured operation back to the original, unranked owner log.
    def event(lane, ops, job=None):
        for line in (traces / f'{mode}-{lane}.ndjson').read_text().splitlines():
            e = json.loads(line)
            if e['op'] in ops and (job is None or e['job'] == job):
                return e
        raise ValueError(f'{case}: missing owner event {ops}')

    (_, start, stop, _, count, value), peer = rows
    if model == 'duplex':
        supply = event(1, {'supply'})
        linked = supply['start'] <= start < stop <= supply['stop'] and supply['kernel'] == 2
    elif model == 'recovery':
        submit = event(1, {'submit'}, value - 40)
        selected = event(0, {'first', 'second'}, value - 40)
        linked = submit['start'] <= start < submit['stop'] <= peer[1] and selected['start'] == stop
    else:
        detach = event(0, {'detach'})
        linked = start == detach['start'] and stop <= detach['stop'] and count == detach['job']
    if not linked:
        raise ValueError(f'{case}: socket interval does not match owner history')

    producer = int(model == 'recovery')
    consumer = 1 - producer
    (op, n, byte), (_, length, _) = (expected(model, case)[i] for i in (producer, consumer))
    # An initially open, empty stream can supply one byte or signal EOF on
    # shutdown. The read must observe exactly what the producer published.
    transition = rf'''
Initial == <<>>
Apply(s, r) == CASE /\ s = Initial /\ r[4] = {op} /\ r[5] = {n} /\ r[6] = {byte}
                     -> {{<<{length}, r[6]>>}}
                  [] /\ s = <<r[5], r[6]>> /\ r[4] = {READ} -> {{<<0>>}}
                  [] OTHER -> {{}}
Accept(s) == s = <<0>>
'''
    bad = {key: deepcopy(rows) for key in CONTROLS}
    bad['owner'][0][4] ^= 1
    bad['peer'][1][4 if model == 'close_reuse' else 5] ^= 1
    # Force the read to finish before the operation supplying data or EOF.
    # Preserve both durations. Touching calls are ordered.
    shift = rows[consumer][2] - rows[producer][1]
    bad['time'][producer][1] += shift
    bad['time'][producer][2] += shift
    return rows, transition, bad


def check(runner, spec, output, report, traces, model, mode, case):
    check_intervals(runner, spec, output, report, case, *observations(traces, model, mode, case))


def recheck(output, name, cases, intervals):
    if name not in MODELS or intervals.keys() != set(cases) or not cases:
        raise ValueError(f'{name}: unexpected socket interval cases')
    for mode, case in enumerate(cases):
        rows, model, bad = observations(output/'traces', name, mode, case)
        evidence = intervals[case]
        validate_rows(name, case, rows, evidence['order'])
        read = rows[0] if name == 'recovery' else rows[1]
        states = [[], read[4:], [0]]
        recheck_intervals(output, name+'/spec', case, rows, model, bad, evidence, states)
