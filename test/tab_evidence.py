"""Replay the journal and callback boundaries omitted by the public event projections."""
import hashlib
import json

from model_hunts import bfs

CFG = 'INIT Start\nNEXT Step\nCHECK_DEADLOCK FALSE\nINVARIANT Missing\n'
SOURCES = {
    'Comments.Write': 'Saved operation ID and scoped slot at the wrapped comment send',
    'Comments.Store': 'Correlated response held before dispatch; independent comment rows while held',
    'Comments.Ack': 'Dispatched correlation removed from held replies and slot read back after callback',
    'Comments.Stale': 'Rejected save of cached operation, original reply still held',
    'Comments.Read': 'Composer recovery.read result, scoped slot and tab socket queues',
    'Comments.Restart': 'Physical slot versus scoped read and fresh socket queues after profile restart',
    'Contest.Save': 'Each lock contestant’s predecessor, save outcome, slot readback and new socket sends',
    'Contest.Reopen': 'Winning operation restored by the reopened composer before any send',
    'Files.Upload': 'Saved create/link keys and attachment ID matched to POST response',
    'Files.Create': 'Wrapped create key and journal at actual send',
    'Files.Reply': 'Peer File list while create reply held, then correlated dispatch with slot intact',
    'Files.Check': 'Scoped edge page seen count before link submission',
    'Files.Send': 'Wrapped link key and journal at release to socket',
    'Files.Link': 'Peer edge endpoints while link acknowledgement held',
    'Files.Deliver': 'Correlated link response and slot immediately before dispatch',
    'Files.Clear': 'Conditional clear result and storage readback before dialog closes',
    'Files.Resume': 'Second dialog save refusal with original keys after clear, no create sent',
}


def key(value):
    if (not isinstance(value, list) or len(value) != 16 or not any(value)
            or any(type(n) is not int or not 0 <= n <= 255 for n in value)):
        raise ValueError('invalid tab operation ID')
    return bytes(value)


def correlated(send, reply):
    if (any(type(s['id']) is not int or not 0 < s['id'] <= 0xffffffff for s in (send, reply))
            or send['id'] != reply['id']):
        raise ValueError('uncorrelated tab response')


def comments(probe):
    steps = probe['steps']
    ids = [key(steps[i]['send']['key']) for i in (0, 5)]
    if ids[0] == ids[1]:
        raise ValueError('reused replacement operation')

    def identity(value):
        return 0 if value is None else ids.index(key(value))+1

    # The final two retries overlap. Linearize the independent held replies in
    # tab order, as in comments.mjs; neither tab can clear until both are held.
    schedule = 'Store Read Store Ack Stale Store Ack Restart Restart Read Read Store Store Ack Ack'
    held = {}
    for i, (action, step, log) in enumerate(zip(schedule.split(), steps, probe['log'], strict=True)):
        event, visible, first, second, login, room, t, op = log
        path = f'comments.json.steps[{i}]'
        if (type(t) is not int or t not in (1, 2) or t != step['tab'] or step['pending']
                or len(step['slots']) > 1 or identity(step['visible']) != visible):
            raise ValueError(f'{path}: wrong socket or scoped slot')
        slot = identity(step['slots'][0]) if step['slots'] else 0
        fields = {'slot': slot, 'event': event, 'actor': t, 'op': op, 'scope[1]': login, 'scope[2]': room,
                  f'sent[{t}]': len(step['pending'])}
        if visible != slot * login * room:
            raise ValueError('wrong namespace')
        call = f'{action}({t})'
        if action == 'Restart':
            call = action
            held.clear()
        elif action == 'Read':
            fields[f'cached[{t}]'] = identity(step['restored'])
        elif action == 'Store':
            send, reply = step['send'], step['reply']
            correlated(send, reply)
            attempt = send['attempt']
            k = identity(send['key'])
            if (t in held or not k or attempt['accepted'] is not True or attempt['stored'] != send['stored']
                    or reply['stored'] != send['stored'] or reply['origin'] != 30 or reply['op'] != event
                    or reply['delivered'] is not False):
                raise ValueError('wrong held comment')
            yield f'Write({t},{k})', path+'.send', {'slot': identity(send['stored']),
                f'cached[{t}]': identity(attempt['key']), f'sent[{t}]': k}
            held[t] = (send, reply)
            fields.update({'rows[1]': first, 'rows[2]': second})
        elif action == 'Stale':
            attempt = step['attempt']
            if (attempt['accepted'] is not False or attempt['expected'] != attempt['key']
                    or identity(attempt['stored']) != slot):
                raise ValueError('stale retry not rejected')
            fields[f'cached[{t}]'] = identity(attempt['key'])
        else:
            send, reply = held.pop(t)
            if step['send'] != send or step['reply'] != dict(reply, delivered=True) or identity(send['key']) != op:
                raise ValueError('wrong callback dispatched')
            # The last tab already retired the operation on a storage event.
            if event != 10 and step['cleanup'] != dict(key=send['key'], removed=event != 5, stored=step['visible']):
                raise ValueError('wrong conditional removal')
        if step['held'] != ([held[t][1]['id']] if t in held else []):
            raise ValueError('wrong held queue')
        fields[f'held[{t}]'] = identity(held[t][0]['key']) if t in held else 0
        yield call, path, fields


def contest(probe):
    steps = probe['competition']
    ids = [key(steps[i]['key']) for i in (0, 1, 3, 4)]
    if len(set(ids)) != 4:
        raise ValueError('contest keys not distinct')
    for i, (step, t) in enumerate(zip(steps, (1, 2, None, 1, 2), strict=True)):
        path = f'comments.json.competition[{i}]'
        slot = ids.index(key(step['stored']))+1
        if t is None:
            yield 'Reopen', path, {'slot': slot, 'expected': ids.index(key(step['restored']))+1, 'sent': step['sends']}
            continue
        if (step['tab'] != t or type(step['accepted']) is not bool
                or step['sends'] != ([step['key']] if step['accepted'] else [])):
            raise ValueError('contest send does not match save')
        expected = 0 if step['expected'] is None else ids.index(key(step['expected']))+1
        yield f'Save({t})', path, {'slot': slot, 'expected': expected, f'sent[{t}]': len(step['sends']),
                                  'event': t if step['accepted'] else 10+t}


def files(row):
    data = row['evidence']
    first, second = data['tabs']
    if ([s['op'] for s in first] != ['save', 30, 140, 'check', 40, 150, 'clear']
            or [s['op'] for s in second] != ['save'] or row['events'] != [1001, 1030, 1140, 1040, 1150, 2003]):
        raise ValueError('wrong stale file sequence')
    upload, create, reply, check, send, deliver, clear = first
    resume, = second
    correlated(create, reply)
    correlated(send, deliver)
    record = upload['record']
    file, = data['files']
    if (key(create['key']) == key(send['key']) or record != [create['key'], send['key'], data['fileId']]
            or file[1:] != [data['fileId']] or data['edges'] != [[1, data['company'], 1, file[0], 2]]
            or clear['record'] != record or resume['record'] != record
            or upload['accepted'] is not True or clear['accepted'] is not True or resume['accepted'] is not False
            or any(s['slots'] not in ([], [record]) for s in first+second)):
        raise ValueError('wrong file checkpoint, callback or stored endpoints')
    path = 'files.json[1].evidence.'
    tab = path+'tabs[0]'
    yield 'Upload', tab+'[0]', {'slot': len(upload['slots'])}
    yield 'Create(1)', tab+'[1]', {'slot': len(create['slots']), 'creates': sum(s['op'] == 30 for s in first)}
    yield 'Reply(1)', tab+'[2]', {'slot': len(reply['slots']), 'files': len(data['files']), 'event': 1000+reply['op']}
    yield 'Check(1)', tab+'[3]', {'slot': len(check['slots']), 'edges': check['edges']}
    yield 'Send(1)', tab+'[4]', {'slot': len(send['slots']), 'links': sum(s['op'] == 40 for s in first)}
    yield 'Link(1)', path+'edges', {'edges': len(data['edges'])}
    yield 'Deliver(1)', tab+'[5]', {'slot': len(deliver['slots']), 'event': 1000+deliver['op']}
    yield 'Clear(1)', tab+'[6]', {'slot': len(clear['slots'])}
    yield 'Resume', path+'tabs[1][0]', {'slot': len(resume['slots']), 'stale': int(not resume['accepted'])}


def wrapper(model, rows):
    cases = []
    for i, (call, _, fields) in enumerate(rows):
        guards = [call]
        for field, value in fields.items():
            if type(value) is not int or value < 0:
                raise ValueError('invalid journal value')
            expr = "s'."+field
            if model == 'Contest' and field.startswith('sent'):
                expr = "Cardinality(s'.sent)" if field == 'sent' else rf"(IF {field[5]} \in s'.sent THEN 1 ELSE 0)"
            guards.append(f'{expr} = {value}')
        cases.append(f'i = {i} -> ' + ' /\\ '.join(guards))
    branches = '\n                [] '.join(cases)
    return rf'''---- MODULE TabTrace ----
EXTENDS {model}
VARIABLE i
Start == Init /\ i = 0
Step == /\ i < {len(rows)} /\ i' = i+1
        /\ CASE {branches}
Missing == ~(i = {len(rows)} /\ Done)
====
'''


def inputs(dest):
    probe = json.loads((dest/'comments.json').read_text())
    stale = json.loads((dest/'files.json').read_text())[1]
    for model, sequence, fault in [('Comments', comments(probe), ('Ack(2)', 'slot')),
                                   ('Contest', contest(probe), ('Save(2)', 'sent[2]')),
                                   ('Files', files(stale), ('Check(1)', 'edges'))]:
        rows = list(sequence)
        yield model, rows, 'tabs_'+model, 'Missing'
        bad = [(call, path, fields.copy()) for call, path, fields in rows]
        call, field = fault
        fields = next(fields for op, _, fields in bad if op == call)
        fields[field] = int(not fields[field])
        yield model, bad, 'tabs_'+model+'_wrong', None


def hashes(dest):
    return {f: hashlib.sha256((dest/f).read_bytes()).hexdigest() for f in ('comments.json', 'files.json')}


def match(runner, spec, dest):
    result = {'sha256': hashes(dest)}
    trace = spec/'TabTrace.tla'
    for model, rows, stem, violation in inputs(dest):
        trace.write_text(wrapper(model, rows))
        (dest/(stem+'.tla')).write_text(trace.read_text())
        result[stem] = bfs(runner, trace, CFG, dest, stem, violation)
    return result


INITIAL = {
    'Comments': dict(slot=0, started=[], confirmed=[], held=[0, 0], actor=0, op=0, scope=[1, 1],
                     cached=[0, 0], sent=[0, 0], rows=[0, 0], event=0, restart=0),
    'Contest': dict(slot=0, expected=0, seen=[], sent=[], event=0, round=0),
    'Files': dict(pc=['upload', 'wait'], slot=0, event=0, files=0, edges=0, creates=0, links=0, keys=[], stale=0),
}

# Only the stale-resume run supplies File readings. Include the silent steps
# and the waiting tab: a matching journal alone does not identify the phase.
FILE_STEPS = {
    'Upload': ('upload', 'create', 1001, dict(slot=1)),
    'Create(1)': ('create', 'reply', 1030, dict(creates=1)),
    'Reply(1)': ('reply', 'check', 1140, dict(files=1)),
    'Check(1)': ('check', 'send', 0, {}),
    'Send(1)': ('send', 'link', 1040, dict(links=1)),
    'Link(1)': ('link', 'insert', 0, dict(keys=[1], edges=1)),
    'Deliver(1)': ('insert', 'clear', 1150, {}),
    'Clear(1)': ('clear', 'done', 0, dict(slot=0)),
}


def successor(model, s, call):
    if model == 'Files':
        if call == 'Resume' and s['pc'] == ['done', 'wait'] and s['files'] and not s['slot']:
            return dict(s, pc=['done', 'done'], stale=1, event=2003)
        if call in FILE_STEPS:
            before, after, event, changes = FILE_STEPS[call]
            if s['pc'] == [before, 'wait']:
                return dict(s, pc=[after, 'wait'], event=event, **changes)
        raise ValueError('invalid file phase')

    action, _, args = call.partition('(')
    if model == 'Contest':
        if call == 'Reopen' and s['round'] == 0 and s['seen'] == [1, 2]:
            return dict(s, expected=s['slot'], round=1, seen=[], sent=[], event=0)
        if call in ('Save(1)', 'Save(2)'):
            t = int(args[0])
            if t not in s['seen']:
                result = dict(s, seen=sorted([*s['seen'], t]), event=10+t)
                if s['slot'] == s['expected']:
                    result.update(slot=2*s['round']+t, sent=[t], event=t)
                return result
        raise ValueError('invalid contest phase')

    restart = s['restart']
    if call == 'Restart' and restart < 2:
        return dict(s, held=[0, 0], cached=[0, 0], sent=[0, 0], actor=1, op=0,
                    scope=[restart, 1-restart], restart=restart+1, event=6+restart)
    if args[:1] not in ('1', '2'):
        raise ValueError('invalid comment tab')
    t = int(args[0])
    index = t-1
    held, sent, cached = (s[field][index] for field in ('held', 'sent', 'cached'))
    slot = s['slot']
    result = {field: value.copy() if isinstance(value, list) else value for field, value in s.items()}
    if action == 'Write' and not held and not sent:
        k = int(args.removesuffix(')').split(',')[1])
        if k in (1, 2) and (cached == slot == k if k in s['started'] else not slot):
            result['cached'][index] = result['sent'][index] = k
            return dict(result, slot=k, started=sorted(set(s['started']) | {k}), event=0)
    result.update(actor=t, scope=[1, 1])
    if action == 'Store' and sent:
        result['sent'][index] = 0
        result['held'][index] = sent
        result['rows'][sent-1] = 1
        return dict(result, op=sent, event=186 if s['rows'][sent-1] else 140)
    if action == 'Read' and not held and not sent and slot:
        result['cached'][index] = slot
        return dict(result, op=slot, event=8 if restart else 2)
    if action == 'Ack' and held:
        result['held'][index] = 0
        return dict(result, confirmed=sorted(set(s['confirmed']) | {held}), slot=0 if slot == held else slot,
                    op=held, event=11-t if restart else 2*t+1)
    if action == 'Stale' and cached and cached != slot:
        return dict(result, op=cached, event=4)
    raise ValueError('invalid comment phase')


def validate_path(model, rows, states):
    expected = INITIAL[model]
    if len(states) != len(rows)+1:
        raise ValueError('incomplete tab replay')
    for i, state in enumerate(states):
        if i:
            expected = successor(model, expected, rows[i-1][0])
        # Compare the complete record, including untouched fields. JSON distinguishes
        # booleans and floats from equal Python integers, even inside tab vectors.
        if json.dumps(state, sort_keys=True) != json.dumps(dict(i=i, s=expected), sort_keys=True):
            raise ValueError(f'{model}: wrong tab state at {i}')
    if model == 'Comments':
        done = (expected['restart'] == 2 and not expected['slot'] and expected['sent'] == expected['held'] == [0, 0]
                and expected['confirmed'] == [1, 2] and expected['rows'] == [1, 1])
    elif model == 'Contest':
        done = (expected['round'] == 1 and expected['seen'] == [1, 2]
                and expected['slot'] == 3 and expected['sent'] == [1])
    else:
        done = expected['pc'] == ['done', 'done']
    if not done:
        raise ValueError(f'{model}: terminal state is not Done')


def readings(name, child, dest):
    from real_coverage import checked_control, checked_run, connected
    block = child['tab_evidence']
    if name != 'multi_tab' or hashes(dest) != block['sha256']:
        raise ValueError('changed tab evidence')
    result = {}
    for model, rows, stem, violation in inputs(dest):
        if not violation:
            checked_control(dest, stem, 'TabTrace', CFG, wrapper(model, rows), block[stem])
            continue
        checked_run(dest, stem, 'TabTrace', CFG, violation)
        if (dest/(stem+'.tla')).read_text() != wrapper(model, rows):
            raise ValueError(f'{stem}: changed tab matcher')
        states = connected(dest, stem, 'TabTrace', 'Step')
        if block[stem].get('invariant') != violation or block[stem].get('witness_steps') != len(rows):
            raise ValueError('incomplete tab replay')
        validate_path(model, rows, states)
        for (call, path, fields), state in zip(rows, states[1:], strict=True):
            action = model+'.'+call.split('(')[0]
            entry = result.setdefault(action, dict(status='covered', source=SOURCES[action], fields=[], traces=[]))
            entry['traces'].append(path)
            for field, expected in fields.items():
                base, _, index = field.partition('[')
                value = state['s'][base]
                if model == 'Contest' and base == 'sent':
                    value = int(int(index[0]) in value) if index else len(value)
                elif index:
                    value = value[int(index[0])-1]
                if type(value) is not int or value != expected:
                    raise ValueError(f'{action}: wrong post-state {field}')
                if base not in entry['fields']:
                    entry['fields'].append(base)
    return result
