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
        traces = json.loads(raw.read_text())
        rows = browser_rows(traces[4]) + run_browser_model.file_rows(traces[5])
        return raw, rows, 'BrowserTrace', run_browser_model.wrapper, {
            'slot': (0, 0), 'restore': (3, 2), 'retryKey': (4, 2), 'earlyRemoval': (5, 0),
            'upload': (7, 1), 'receipt': (10, 3), 'page': (17, 3), 'lateEdge': (18, 3),
            'scopedMatches': (17, 1), 'lookupBranch': (17, 2),
            'linkKey': (19, 2), 'edgeReplay': (20, 6)}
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


def witness_path():
    """Complete model states for the two fixed cuts, not extra probe readings."""
    initial = dict(file=True, pc='upload', event=0, uploads=0, journal=0, restarts=0, before=0,
                   cut=0, key=1, saved=0, creates=0, links=0, createKeys=[], linkKeys=[], assets=0,
                   edges=0, receipts=[], grants=0, held=0, postCommit=0, edgeReplay=False)
    s = dict(initial, file=False, pc='save')
    for i, change in enumerate([
        {},
        dict(pc='create', journal=1, saved=1),
        dict(pc='write', event=30, creates=1, createKeys=[1]),
        dict(pc='ack', event=140, assets=1, receipts=[1]),
        dict(pc='wait', event=2, restarts=1, before=1, cut=4, key=0, postCommit=1),
        dict(pc='create', event=3, key=1),
        dict(pc='write', event=30, creates=2),
        dict(pc='ack', event=186),
        dict(pc='done', event=0, journal=0),
        initial,
        dict(pc='http', event=1, uploads=1, grants=1),
        dict(pc='create', event=0, journal=1, saved=1),
        dict(pc='write', event=30, creates=1, createKeys=[1]),
        dict(pc='ack', event=140, assets=1, receipts=[1]),
        dict(pc='link', event=0),
        dict(pc='edge', event=40, links=1, linkKeys=[11]),
        dict(pc='wait', event=2, restarts=1, before=1, cut=5, key=0, held=11),
        dict(pc='create', event=3, key=1),
        dict(pc='write', event=30, creates=2),
        dict(pc='ack', event=186),
        dict(pc='link', event=0),
        dict(event=150, held=0, edges=1, receipts=[1, 11]),
        dict(pc='edge', event=40, links=2),
        dict(pc='linked', event=186, edgeReplay=True),
        dict(pc='done', event=0, journal=0),
    ]):
        s = dict(s, **change)
        yield dict(i=i, s=s, initialFile=initial)


def verify_witness(states):
    for i, (actual, expected) in enumerate(zip(states, witness_path(), strict=True)):
        if json.dumps(actual, sort_keys=True) != json.dumps(expected, sort_keys=True):
            raise ValueError(f'wrong browser witness state at {i}')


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
    verify_witness(states)
    result = {}
    for index, ((edge, action, fields, source), row) in enumerate(zip(plan, rows[:len(plan)], strict=True)):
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
    for index, ((_, action, fields, source), row) in enumerate(zip(run_browser_model.FILE, rows[len(plan):], strict=True)):
        state = states[10+index]['s']
        observed = []
        for field in fields.split():
            value = state[field]
            if field in ('receipts', 'linkKeys'):
                observed.extend(sorted(value))
            elif field == 'edgeReplay':
                if type(value) is not bool:
                    raise ValueError('wrong replay flag')
                observed.append(int(value))
            elif field == 'pc':
                # The final page is empty in this cut, independent of the cache lookup.
                observed.extend([int(value == 'linked'), 0])
            else:
                observed.append(value)
        if observed != row or any(type(v) is not int for v in observed):
            raise ValueError(f'wrong File post-state at {index}')
        if action:
            entry = result.setdefault(prefix+action, dict(status='covered', fields=fields.split(), source=source, traces=[]))
            entry['traces'].append(f'traces.json[5].journalSteps[{index}]')
    return result
