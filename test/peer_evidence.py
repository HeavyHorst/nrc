"""Direct, transition-local readings from three fixed two-browser schedules."""
from dataclasses import dataclass
import hashlib
import json

from model_hunts import bfs
from run_browser_recovery import vector

CFG = 'INIT Start\nNEXT Step\nINVARIANT Missing\n'


@dataclass
class Sample:
    action: str
    fields: str
    values: list
    source: str
    paths: list


def check_target(row, record):
    if (record['workspace'] != row['workspace'] or record['target'] != f"{row['id']:016X}"
            or not record['stamp'].isdigit() or int(record['stamp']) <= 0):
        raise ValueError('wrong SQLite task or revision')


def clients(row):
    writes = row['writes']
    stamps = [w[2] for w in writes]
    if (len(stamps) != 8 or sorted(set(stamps), key=int) != stamps
            or [m['event'] for m in row['marks']] != [10,12,11,13,15,14,16,17,18]):
        raise ValueError('wrong late read/ACK schedule')
    ranks = {stamp: i for i, stamp in enumerate(stamps, 1)}
    ranks[None] = 0
    a, b = row['merges']
    commits = row.get('commits', [])
    if len(commits) != 3 or sorted(w[1] for w in writes[:3]) != [1,2,3]:
        raise ValueError('missing race writes')
    prior, previous = 'Rev0', commits[0]['previous']
    for i, db in enumerate(commits):
        check_target(row, db)
        w = writes[i]
        if (db['rank'] != i+1 or db['prior'] != prior or db['previous'] != previous
                or not 0 < int(previous) < int(db['stamp']) or db['title'] != f'Rev{w[1]}'
                or db['stamp'] != w[2] or w[0] != 131 or a[i]['frame'] != w):
            raise ValueError('mismatched race write')
        for actor, merge in enumerate((a[i], b[i]), 1):
            if (merge['frame'][:3] != w[:3] or bool(merge['frame'][3]) != (w[1] == actor)
                    or merge['before'] != previous or merge['revision'] != db['stamp'] or merge['title'] != db['title']):
                raise ValueError('mismatched race merge')
        prior, previous = db['title'], db['stamp']
        yield Sample('Write', 'order a b db', [0,w[1],ranks[a[i]['revision']],ranks[b[i]['revision']],db['rank']],
                     'SQLite OLD/NEW task versions in update order joined to both synchronous browser merges by title and revision',
                     [f'commits[{i}]', f'writes[{i}]', f'merges[0][{i}]', f'merges[1][{i}]'])
    for i, mark in enumerate(row['marks']):
        e, left, right = mark['event'], mark['left'], mark['right']
        if not left['ready'] or right['ready'] != (e not in (16,17)):
            raise ValueError('wrong peer connection state')
        paths = [f'marks[{i}]']
        if e in (11,14):
            # A refresh racing with the barrier must not conceal a stale merge.
            op, stamp = (136,stamps[2]) if e == 11 else (131,stamps[4])
            j, = [j for j,m in enumerate(a) if m['frame'][0] == op and m['frame'][2] == stamp and m['frame'][3]]
            if a[j]['revision'] != left['revision']:
                raise ValueError('cache changed after held dispatch')
            paths.append(f'merges[0][{j}]')
        yield Sample(f'Mark{e}', 'event a b', [e,0,ranks[left['revision']],ranks[right['revision']]],
                     'Browser barrier and both cached updatedAt ranks before DOM polling; no SQLite observation',
                     paths)


def mixed(row):
    if [row[k] for k in ('local','remote','mode','partial')] != [131,133,1,True]:
        raise ValueError('wrong held update')
    left, right = row['states']
    a, b = left['samples'], right['samples']
    move, ack = a[:2]
    commit, broadcast = b[:2]
    op, cid, value = ack['frame']
    read_id, = ack['reads']
    if (op != 131 or not cid or not read_id or read_id == cid or commit['frame'] != [op,0,value]
            or move['frame'] != [133,0,2] or broadcast['frame'] != move['frame'] or ack['results']):
        raise ValueError('wrong mixed dispatch or premature callback')
    index, = [i for i,s in enumerate(a) if s['frame'][:2] == [136,read_id]]
    read = a[index]
    (reply_id, reply), = read['results']
    if index < 2 or reply_id != cid or read['frame'][2] != reply or read['reads'] or any(s['results'] for s in a[:index]):
        raise ValueError('wrong reconciliation callback')
    # The move's own read may retry while the ACK read is outstanding. Check
    # every target RPC, but project only the ACK read onto Mutations.refresh.
    target = str(row['id'])
    expected = {cid: 21}
    refresh = []
    for sample in a[:index+1]:
        opcode, correlation, _ = sample['frame']
        if correlation:
            if expected.pop(correlation, None) != {131:21, 136:26}.get(opcode, -1):
                raise ValueError('unmatched task RPC')
        for new_id in sample['reads']:
            if not new_id or new_id in expected:
                raise ValueError('invalid task read delta')
            expected[new_id] = 26
        pending = sample['pending']
        if sorted(pending) != sorted([key,target,op,target] for key,op in expected.items()):
            raise ValueError('wrong pending task RPC set')
        refresh.append(int([read_id,target,26,target] in pending))
    if refresh != [0]+[1]*(index-1)+[0]:
        raise ValueError('wrong ACK read lifetime')
    barrier = row.get('commit')
    if not barrier:
        raise ValueError('missing pre-move commit')
    seed, db, held = barrier['seed'], barrier['db'], barrier['held']
    check_target(row, seed)
    check_target(row, db)
    if (seed['title'] != 'Rev1' or seed['status'] != 0 or db['title'] != 'Rev2' or db['status'] != 0
            or int(db['stamp']) <= int(seed['stamp']) or barrier['corr'] != cid
            or held['target'] != target or held['opcode'] != 21 or held['arrived'] != [ack['frame']]
            or held['dispatched'] or held['revision'] != seed['stamp'] or held['cache'] != 11
            or commit['before'] != held['cache'] or ack['stamp'] != db['stamp']
            or commit['stamp'] != db['stamp'] or commit['revision'] != db['stamp']):
        raise ValueError('wrong pre-move commit')
    persisted = int(db['title'][3:])*10 + db['status'] + 1
    if value != persisted or commit['cache'] != persisted:
        raise ValueError('wrong committed task')
    yield Sample('Commit', 'l ack b db a peer', [op,value,commit['cache'],persisted,held['cache'],commit['frame'][2]],
                 'SQLite task before and after update, pending ACK, sender cache and synchronous peer merge before the CLI move',
                 ['commit', 'states[0].samples[1]', 'states[1].samples[0]'])
    yield Sample('Broadcast', 'r a b', [move['frame'][0],move['cache'],broadcast['cache']],
                 'Both caches immediately after CLI move dispatch', ['states[0].samples[0]', 'states[1].samples[1]'])
    yield Sample('Deliver', 'a refresh reply', [ack['cache'],refresh[1],len(ack['results'])],
                 'Cache, pending GetTask for this target and no callback at held ACK dispatch', ['states[0].samples[1]'])
    yield Sample('Read', 'a refresh reply', [read['cache'],refresh[index],reply],
                 'Cache, removal of the correlated GetTask from pending RPCs and original callback at dispatch',
                 [f'states[0].samples[{i}]' for i in range(1,index+1)])


def outcome(sample, n, slot, cid):
    replies = [r for r in sample['replies'] if r[:2] == [n,slot]]
    if cid in sample['pending']:
        if replies:
            raise ValueError('callback still pending')
        return 0
    reply, = replies
    if reply[2] != cid or reply[3] not in (0,1):
        raise ValueError('wrong callback identity')
    return 1 if reply[3] else 2


def repeat(row):
    from run_repeat_model import observations
    # Only this schedule receives *all* delete frames on both sockets. Never
    # substitute the offline cache for a missing dispatch measurement.
    if row['cuts'] != [2,4] or not row['remove'] or row['order'] != 'middle':
        raise ValueError('expected partial cascade')
    events = iter(observations(row)[:-1])  # checks frame IDs, callback identities, history and order
    peer = 0
    for n, r in enumerate(row['rounds'], 1):
        base = f'rounds[{n-1}]'
        for i, frame in enumerate(r['before']['frames']):
            event = next(events)
            e = event[0]
            if e in (1,2):
                event.append(outcome(frame, n, e-1, frame['cid']))
            yield Sample('Send' if e <= 3 else 'Delete', 'event dispatched a b', event,
                         'Matching wire frames, actual dispatch flag and document/reply graph in both caches after receive',
                         [f'{base}.before.frames[{i}]', f'other.frames[{peer}]'])
            peer += 1
        close = next(events)
        if close[-2:] != [outcome(r['offline'], n, i, cid) for i,cid in enumerate(r['sent'])]:
            raise ValueError('pending RPC after close')
        yield Sample('Close', 'event a reply', close, 'Closed socket graph and both correlated callback outcomes after RPC cleanup',
                     [base+'.offline'])
        startup = row['rounds'][1] if n == 1 else row['final']
        path = 'rounds[1]' if n == 1 else 'final'
        yield Sample('Ready', 'event a retry', next(events)+[startup['queued']],
                     'Graph and childRefreshIds membership synchronously after initializeSession', [path+'.ready',path+'.queued'])
        yield Sample('Refresh', 'event a retry', next(events)+[startup['retry']],
                     'Graph and childRefreshIds membership after the same-socket read fence',
                     [path+('.start' if n == 1 else '.state'),path+'.retry'])


def inputs(name, dest):
    if name == 'multi_client':
        plans = [('Clients', 'traces.json', 0, clients, {'db':(1,4), 'rank':(0,2), 'late':(8,2), 'offline':(10,3)}),
                 ('Mutations', 'mixed.json', 18, mixed, {'db':(0,3), 'peer':(0,2), 'pending':(2,1), 'callback':(3,2)})]
    elif name == 'repeat':
        plans = [('Repeat', 'observed.json', 13, repeat, {'pending':(2,8), 'retry':(4,4), 'delete':(9,3)})]
    else:
        raise ValueError(name)
    for model, file, index, extract, faults in plans:
        raw = (dest/file).read_bytes()
        samples = list(extract(json.loads(raw)[index]))
        for sample in samples:
            sample.paths = [f'{file}[{index}].{p}' for p in sample.paths]
        yield model, hashlib.sha256(raw).hexdigest(), samples, faults


def wrappers(model, samples, faults):
    for label, fault in [('',None), *faults.items()]:
        rows = [s.values.copy() for s in samples]
        if fault:
            i, col = fault
            rows[i][col] ^= 1
        yield 'peer'+model+label, rf'''---- MODULE Peer{model} ----
EXTENDS {model}
VARIABLE i
Log == <<{','.join(map(vector, rows))}>>
Start == Init /\ i=0
Step == \/ i<Len(Log) /\ Action /\ i'=i+1 /\ Reading'=Log[i']
        \/ UNCHANGED <<s,i>>
Missing == ~(Done /\ i=Len(Log))
====
'''


def match(name, runner, spec, dest):
    result = {}
    for model, digest, samples, faults in inputs(name, dest):
        trace = spec/f'Peer{model}.tla'
        block = result[model] = {'sha256':digest}
        for stem, wrapper in wrappers(model, samples, faults):
            trace.write_text(wrapper)
            (dest/f'{stem}.tla').write_text(wrapper)
            block[stem] = bfs(runner, trace, CFG, dest, stem, 'Missing' if stem == 'peer'+model else None)
    return result


def witness_path(model, samples):
    """Model-only state checks for the three fixed paths, not additional readings."""
    if model == 'Clients':
        s = dict(order=[], todo=[1,2,3], db=0, a=0, b=0, event=0, seen=[], lateRead=False, lateAck=False)
        yield s
        for rank, sample in enumerate(samples[:3], 1):
            writer = sample.values[1]
            if writer not in s['todo']:
                raise ValueError('invalid race order')
            s = dict(s, order=s['order']+[writer], todo=sorted(set(s['todo'])-{writer}), db=rank, a=rank, b=rank)
            yield s
        for event, db in [(10,3),(12,4),(11,4),(13,5),(15,6),(14,6),(16,6),(17,8),(18,8)]:
            seen = sorted(s['seen']+[event])
            s = dict(s, event=event, seen=seen, lateRead=11 in seen, lateAck=14 in seen,
                     db=db, a=4 if event == 13 else db, b=0 if event in (16,17) else db)
            yield s
    elif model == 'Mutations':
        s = dict(l=131, r=133, db=11, a=11, b=11, local=False, remote=False, ack=0, ackRank=0,
                 cacheRank=0, mode=0, before=0, after=0, peer=[], refresh=False, reply=0, settled=False)
        yield s
        s = dict(s, local=True, db=21, b=21, peer=[21], ack=21, ackRank=1)
        yield s
        cache = samples[1].values[1]
        if cache not in (13,23):
            raise ValueError('invalid move cache')
        s = dict(s, remote=True, db=23, b=23, peer=[21,2], cacheRank=2, mode=1, a=cache, before=cache, after=cache)
        yield s
        yield dict(s, refresh=True)
        yield dict(s, a=23, reply=23, settled=True)
    else:
        seed, empty = [1,0,0], [0,0,0]
        s = dict(n=1, phase=0, todo=[1,2,3], a=seed, b=seed, db=seed, reply=[0,0], retry=False,
                 lost=False, event=0, dispatched=0, deletion=0, interrupted=False)
        yield s
        for n, cut in [(1,2),(2,4)]:
            for i, event in enumerate([1,3,2] + ([9,10,11,12] if n == 2 else [])):
                b, reply = s['b'].copy(), s['reply'].copy()
                if event in (1,3):
                    b[0] = 2*n + int(event == 3)
                elif event == 2:
                    b[n] += 1
                elif event != 12:
                    b[{9:1,10:2,11:0}[event]] = 0
                if i < cut and event in (1,2):
                    reply[event-1] = 1
                s = dict(s, event=event, todo=sorted(set(s['todo'])-{event}), dispatched=int(i < cut),
                         lost=i >= cut, b=b, a=b if i < cut else s['a'], reply=reply,
                         deletion=event if event >= 9 else 0, db=empty if event >= 9 else b)
                yield s
            s = dict(s, event=4, phase=1, reply=[v or 2 for v in s['reply']])
            yield s
            s = dict(s, event=5, phase=2, retry=bool(s['a'][0]), a=empty)
            yield s
            s = dict(s, event=7, phase=0 if n == 1 else 3, n=2, todo=[1,2,3] if n == 1 else [],
                     retry=False, lost=False, a=s['db'], reply=[0,0])
            yield s


def post(model, state):
    s = state['s']
    if model == 'Clients':
        if not s['event']:
            return [0,s['order'][-1],s['a'],s['b'],s['db']]
        return [s['event'],0,s['a'],s['b']]
    if model == 'Mutations':
        if not s['remote']:
            return [s['l'],s['ack'],s['b'],s['db'],s['a'],*s['peer']]
        if not s['refresh'] and not s['settled']:
            return [s['r'],s['a'],s['b']]
        return [s['a'],int(s['refresh']),s['reply']]
    e = s['event']
    if e == 4:
        return [e,*s['a'],*s['reply']]
    if e in (5,7):
        return [e,*s['a'],int(s['retry'])]
    return [e,s['dispatched'],*s['a'],*s['b']] + ([s['reply'][e-1]] if e in (1,2) else [])


def readings(name, child, dest):
    from real_coverage import checked_control, checked_run, connected
    result = {}
    for model, digest, samples, faults in inputs(name, dest):
        block = child['peer_evidence'][model]
        if block['sha256'] != digest:
            raise ValueError('changed peer readings')
        module = 'Peer'+model
        for stem, wrapper in wrappers(model, samples, faults):
            if stem != 'peer'+model:
                checked_control(dest, stem, module, CFG, wrapper, block[stem])
                continue
            if (dest/f'{stem}.tla').read_text() != wrapper:
                raise ValueError('wrong peer projection')
            checked_run(dest, stem, module, CFG, 'Missing')
            states = connected(dest, stem, module, 'Step')
            if block[stem] != dict(invariant='Missing',witness_steps=len(samples)):
                raise ValueError('incomplete peer witness')
            for i, (actual, expected) in enumerate(zip(states, witness_path(model, samples), strict=True)):
                # JSON comparison also distinguishes booleans from 0/1 and rejects extra fields.
                if json.dumps(actual, sort_keys=True) != json.dumps(dict(i=i,s=expected), sort_keys=True):
                    raise ValueError(f'invalid {model} witness state {i}')
            for sample, state in zip(samples, states[1:], strict=True):
                if vector(post(model, state)) != vector(sample.values):
                    raise ValueError('wrong peer post-state')
                entry = result.setdefault(model+'.'+sample.action, dict(status='covered', fields=sample.fields.split(),
                                                                        source=sample.source, traces=[]))
                entry['traces'].extend(sample.paths)
    return result
