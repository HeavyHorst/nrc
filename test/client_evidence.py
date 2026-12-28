"""Transition-local recovery readings. Only indexed edges below earn credit."""
import hashlib
import json

from model_hunts import bfs
import run_browser_model
import run_cli_model

CFG = 'INIT Start\nNEXT Step\nINVARIANT Missing\n'
BROWSER = [
    (1, 'Save', 'journal saved', 'localStorage readback immediately after setItem under the origin lock'),
    (2, 'Create', 'journal saved key', 'slot and wrapped operation ID at WebSocket.send'),
    (4, 'Restart', 'before saved', 'persisted slot and operation ID in the reopened profile before opening the composer'),
    (5, 'Resume', 'journal saved key', 'operation ID returned by NRCRecovery.read when restoring the composer'),
    (6, 'Create', 'journal saved key', 'slot and wrapped operation ID at WebSocket.send'),
    (7, None, 'journal saved event', 'replay before dispatch, not a direct server store measurement'),
    (8, 'Finish', 'journal', 'slot cleared under the origin lock only after correlated replay with the saved ID'),
]


def browser_rows(row):
    steps = row['journalSteps']
    if (row['observation'][0] != 4 or row['events'] != [30, 140, 2, 3, 30, 186]
            or [s['op'] for s in steps] != ['setItem', 'send', 'reopened', 'restore', 'send', 'replay', 'removeItem']):
        raise ValueError('wrong comment retry sequence')
    first = steps[0]['stored']
    retry, replay = steps[4:6]
    if (any(type(s['correlation']) is not int or not 0 < s['correlation'] <= 0xffffffff for s in (retry, replay))
            or retry['correlation'] != replay['correlation'] or replay['originOpcode'] != 30 or replay['opcode'] != 186
            or replay['count'] != 1 or replay['stored'] != first or replay['stored'] != retry['key']):
        raise ValueError('replay does not confirm the pending retry')

    def identity(key):
        if (not isinstance(key, list) or len(key) != 16 or not any(key)
                or any(type(b) is not int or not 0 <= b <= 255 for b in key)):
            raise ValueError('bad operation ID')
        return 1 if key == first else 2

    rows = []
    for step in steps:
        values = [step['count']]
        if step['op'] == 'removeItem':
            if step['stored'] is not None:
                raise ValueError('slot not cleared')
        else:
            values.append(identity(step['stored']))
        if step['op'] in ('send', 'restore'):
            values.append(identity(step['key']))
        elif step['op'] == 'replay':
            values.append(step['opcode'])
        rows.append(values)
    return rows


def inputs(name, dest):
    if name == 'browser_recovery':
        raw = dest/'traces.json'
        rows = browser_rows(json.loads(raw.read_text())[4])
        return raw, rows, 'BrowserTrace', run_browser_model.wrapper, {
            'slot': (0, 0), 'restore': (3, 2), 'retryKey': (4, 2), 'earlyRemoval': (5, 0)}
    raise ValueError(name)


def data(rows):
    from run_browser_recovery import vector
    return ','.join(map(vector, rows))


def controls(rows, faults):
    for label, (index, field) in faults.items():
        bad = [row.copy() for row in rows]
        bad[index][field] ^= 1
        yield 'journal_'+label, data(bad)


def match(name, runner, spec, dest):
    if name == 'cli_recovery':
        return run_cli_model.match(runner, spec, dest)
    raw, rows, module, wrapper, faults = inputs(name, dest)
    trace = spec/(module+'.tla')
    result = {'sha256': hashlib.sha256(raw.read_bytes()).hexdigest()}
    for stem, values in [('journal', data(rows)), *controls(rows, faults)]:
        trace.write_text(wrapper(values))
        (dest/(stem+'.tla')).write_text(trace.read_text())
        result[stem] = bfs(runner, trace, CFG, dest, stem, 'Missing' if stem == 'journal' else None)
    return result


def readings(name, child, dest):
    from real_coverage import application_path, checked_control
    block = child['client_evidence']
    if name == 'cli_recovery':
        return run_cli_model.readings(block, dest)
    raw, rows, module, wrapper, faults = inputs(name, dest)
    if block['sha256'] != hashlib.sha256(raw.read_bytes()).hexdigest():
        raise ValueError('changed journal readings')
    states = application_path(dest, 'journal', block['journal'], module, data(rows))
    for stem, values in controls(rows, faults):
        checked_control(dest, stem, module, CFG, wrapper(values), block[stem])
    plan, prefix, path = BROWSER, 'MC.', 'traces.json[4].journalSteps'
    pcs = 'save create write ack wait create write ack done'.split()
    if [(x['i'], x['s']['pc']) for x in states] != list(enumerate(pcs)):
        raise ValueError('incomplete journal witness')
    result = {}
    for index, ((edge, action, fields, source), row) in enumerate(zip(plan, rows, strict=True)):
        state = states[edge]['s']
        observed = [state[k] for k in fields.split()]
        if observed != row or any(type(v) is not int for v in observed):
            raise ValueError(f'wrong {action} post-state')
        if action is None:  # Required witness context, not an implementation reading for this action.
            continue
        entry = result.setdefault(prefix+action, dict(status='covered', fields=fields.split(), source=source, traces=[]))
        entry['traces'].append(f'{path}[{index}]')
        if prefix == 'MC.' and action == 'Finish':
            entry['traces'] = [f'{path}[{i}]' for i in range(index-2, index+1)]
    return result
