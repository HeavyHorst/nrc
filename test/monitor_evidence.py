"""Replay monitoring disk samples on the same edges as the command results."""
import hashlib
import json

from model_hunts import bfs
from storage_evidence import CFG, MONITOR_FIELDS, vectors


def process(death, pid):
    old, signal = death
    if min(old, pid) <= 0 or signal != 9 or old == pid:
        raise ValueError('missing SIGKILL or replacement process')


def lifecycle(n, events, cuts, outbox):
    indices = [i for i, e in enumerate(events) if e == [7]]
    if events[0] != [0, n] or len(indices) != 2 or len(cuts) != 2 or cuts[0][2] != cuts[1][0]:
        raise ValueError('incomplete process history')
    for i, cut in zip(indices, cuts, strict=True):
        process(cut[:2], cut[2])
        if cut[3] != i or cut[4:] != outbox[i-1] or cut[4:] != outbox[i]:
            raise ValueError('outbox changed across process cut')
    return outbox, dict(zip(indices, ('Kill', 'Restart'), strict=True))


def commit(n, events, sample):
    process(sample['death'], sample['pid'])
    rows = sample['rows']
    if (sample['marker'] != ('before:0', 'after:0')[n-1] or sample['request'] != sample['ack']
            or sample['ack'][0] <= 0 or sample['ack'][1:] != [1, 101]
            or rows != [[n-1]*6]*2 + [[1]*6]*2
            or events != [[0,n], [1,*rows[1]], [2,1,n-1], [3,*rows[3]]]):
        raise ValueError('wrong commit cut, receipt or retry')
    return rows, {0: 'Crash', 2: 'Retry'}


def race(n, events, sample):
    revisions = sample['revisions']
    original, current = revisions
    ids = [sample['monitor'], int(sample['instance'])]
    if (not 0 < original < current or min(ids) <= 0 or events[0] != [0,n]
            or [e[0] for e in events] != [0,1,2,4,1,2,3,4,2,1,2,1,2] or len(sample['deaths']) != 2):
        raise ValueError('incomplete monitor race')
    rows, actions = [[0]], {}
    prior = None
    deaths = iter(sample['deaths'])
    for i, (event, disk) in enumerate(zip(events[1:], sample['samples'], strict=True), 1):
        if len(disk) != 9 or disk[:2] != ids or disk[2] != revisions[int(i >= 6)] or disk[-1] <= 0:
            raise ValueError('wrong monitor, instance or revision')
        if event == [4]:
            death = next(deaths)
            process(death, disk[-1])
            if prior[-1] != death[0] or disk[:-1] != prior[:-1]:
                raise ValueError('wrong race restart')
            actions[i] = 'Restart'
        else:
            if prior and disk[-1] != prior[-1]:
                raise ValueError('unexpected process change')
            if event[0] == 2 and (disk != prior or disk[4:8] != event[1:]):
                raise ValueError('status disagrees with disk')
            actions[i] = 'Status' if event[0] == 2 else 'Pair'
        rows.append([revisions.index(r)+1 for r in disk[2:4]] + disk[4:8])
        prior = disk
    return rows, actions


def lease(n, events, samples):
    expiry = [[1,2,1], [2,1,0]]
    if len(events) != 11 or [e[:3] for e in events[3:5]] != (expiry if n == 1 else expiry[::-1]):
        raise ValueError('wrong lease expiry order')
    # The model compresses 60 s to ten ticks but preserves the +/- 1 ns cuts.
    ticks = {0: 0, 60000000100: 10, 120000000100: 20, 120000000106: 26}
    rows, actions = [], {}
    for i, (e, d) in enumerate(zip(events, samples, strict=True)):
        if ([d['head'], d['generation']] != e[4:6] or d['until'] not in ticks
                or [d['receipt'], d['receipt_gen']] != ([1,2] if d['head'] == 2 else [0,0])):
            raise ValueError('wrong lease head or receipt')
        rows.append([d['head'], d['generation'], e[6], ticks[d['until']], d['receipt'], d['receipt_gen']])
        actions[i] = {1:'Claim', 2:'Settle'}[e[1]]
    return rows, actions


def overflow(n, events, samples):
    # Delivery IDs and loss versions share a sequence. Only increments in
    # observed loss contribute to the model's lane-local version.
    versions = {0: 0}
    rows, actions = [], {}
    previous = dict(version=0, lost=0, head=0, token=0, receipt=0, generation=0, until=0, open=[])
    stale = cursor = 0
    for i, (event, d) in enumerate(zip(events, samples, strict=True)):
        op, state, sync, loss, count, following = event
        action = {(0,10000):'Fill', (1,2):'Claim' if sync else 'Old', (2,4):'Ack' if sync else 'Drain',
                  (6,5):'Routes', (7,19):'Delayed', (7,6):'Page', (7,7):'Interrupt'}[op,state]
        actions[i] = action
        version, token, head = d['version'], d['token'], d['head']
        if action in ('Fill', 'Interrupt'):
            delta = d['lost'] - previous['lost']
            if version <= previous['version'] or delta <= 0 or (action == 'Interrupt' and delta != 1):
                raise ValueError('loss did not advance')
            versions[version] = versions[previous['version']] + delta
        elif version != previous['version']:
            raise ValueError('unexpected version change')
        elif d['lost'] != (0 if action == 'Ack' and previous['token'] == version else previous['lost']):
            raise ValueError('wrong loss at settlement or read')
        if action != 'Claim' and token != (0 if action == 'Ack' else previous['token']):
            raise ValueError('unexpected token change')
        if action == 'Interrupt':
            stale = previous['token']
        expected = [0, 0]
        if op == 2:
            expected = [previous['head'], previous['generation']]
        if op == 7:
            # Interrupt retries the previous page, even when it was the tail.
            expected = [previous['request_id'] if action == 'Interrupt' else cursor,
                        stale if action == 'Delayed' else previous['token']]
        if [d['request_id'], d['request_generation']] != expected:
            raise ValueError('wrong settlement, cursor or token')
        receipt = previous['head'] if op == 2 else previous['receipt']
        if (d['receipt'] != receipt or d['receipt_gen'] != int(receipt > 0)
                or d['generation'] != int(head > 0 and action != 'Fill')
                or bool(d['until']) != bool(d['generation']) or (op == 2 and head != 0)
                or (action == 'Claim' and (token != version or head <= version))
                or (action == 'Old' and (not head or head != previous['head'] or token))
                or (op == 7 and any(d[k] != previous[k] for k in ('head','token','until','generation')))):
            raise ValueError('wrong overflow lease or receipt')
        if action not in ('Delayed','Fill'):
            response = previous if op == 2 else d
            if [d['response_id'], d['response_token']] != [str(response['head']), str(response['token'])]:
                raise ValueError('wrong delivery reply identity')
        elif d['response_id'] or d['response_token']:
            raise ValueError('unexpected delivery reply')
        if (op != 6 and state != 19 and loss != d['lost']) or d['routes'] != (['ops-v1'] if op == 6 else []):
            raise ValueError('wrong route or loss')
        if action == 'Fill':
            opened = [3] if i == 0 else list(range(4, 37))
        else:
            opened = previous['open'][1:] if action == 'Interrupt' else previous['open']
        if d['open'] != opened:
            raise ValueError('wrong open incident identities')
        if action == 'Claim':
            cursor = 0
        remaining = [k for k in d['open'] if k > cursor] if action == 'Page' else []
        if (d['incidents'] != list(map(str, remaining[:32])) or count != len(d['incidents'])+len(d['routes'])
                or following != (remaining[31] if len(remaining)>32 else 0)):
            raise ValueError('page does not match ordered open incidents')
        if action == 'Page':
            cursor = following
        rows.append([versions[version], d['lost'], versions[token], len(d['open'])])
        previous = d
    return rows, actions


DISK = {
    'Monitor': r'<<s.seq,s.obs,s.failures,s.missing,s.episode,s.retired,s.first,s.ack,IF s.leased THEN 1 ELSE 0,s.settled,Len(s.queue)>> \o s.queue',
    'MonitorCommit': 's.rows',
    'MonitorLease': '<<s.head,s.gen,s.owner,s.until,Len(s.receipt) \\div 3,IF Len(s.receipt)=0 THEN 0 ELSE s.receipt[3]>>',
    'MonitorOverflow': '<<s.version,s.lost,s.token,s.open>>',
    'MonitorRace': 'IF s.pc="first" THEN <<0>> ELSE <<s.db.rev,s.db.last,s.db.seq,s.db.value,s.db.failures,s.db.open>>',
}


def wrapper(module, digest, events, rows):
    return rf'''---- MODULE MonitorDisk ----
EXTENDS {module}
\* Raw process and SQLite observations: {digest}
VARIABLE cursor
Log == <<{vectors(rows, events)}>>
Start == Init /\ cursor=0
Disk == {DISK[module]}
Match == /\ cursor<Len(Log) /\ Action /\ cursor'=cursor+1
         /\ s'.event=Log[cursor+1][1] /\ Disk'=Log[cursor+1][2]
Step == Match \/ UNCHANGED <<s,cursor>>
Missing == ~(Done /\ cursor=Len(Log))
====
'''


# The wire event and Disk projection constrain the TLC edge. Other identity
# checks use raw samples in Python, not additional modeled state variables.
WIRE_FIELDS = {
    'MonitorCommit.Crash': ['phase'],
    'MonitorCommit.Retry': ['sequence', 'replayed'],
    'MonitorOverflow.Fill': ['entries'],
    'MonitorOverflow.Page': ['count', 'cursor'],
    'MonitorOverflow.Routes': ['count'],
    'MonitorRace.Pair': ['result'],
}
CONTEXT = {
    'Monitor.Kill': 'pid signal replacement',
    'Monitor.Restart': 'pid signal replacement',
    'MonitorCommit.Crash': 'marker pid signal replacement',
    'MonitorCommit.Retry': 'monitor correlation',
    'MonitorOverflow.Fill': 'head open_ids',
    'MonitorOverflow.Old': 'head generation response_id',
    'MonitorOverflow.Drain': 'head request_id request_generation receipt receipt_gen',
    'MonitorOverflow.Routes': 'routes',
    'MonitorOverflow.Claim': 'head generation response_id response_token',
    'MonitorOverflow.Delayed': 'head request_generation',
    'MonitorOverflow.Page': 'head request_id request_generation incidents response_token',
    'MonitorOverflow.Interrupt': 'head request_id request_generation response_token',
    'MonitorOverflow.Ack': 'request_id request_generation receipt receipt_gen response_token',
    'MonitorRace.Pair': 'monitor instance pid',
    'MonitorRace.Status': 'monitor instance pid',
    'MonitorRace.Restart': 'monitor instance pid signal replacement',
}


def cases(dest):
    for stage, size, extract, fields, source in [
        ('', 4, lifecycle, ' '.join(MONITOR_FIELDS),
         'monitor_model_test.go monitorDeath and monitorStorage: stopped and reconnected outbox.'),
        ('Commit', 2, commit, 'runs instances episodes incidents deliveries snapshots',
         'TestMonitorCommit: six SQLite counts in one read transaction.'),
        ('Lease', 2, lease, 'subject generation_requested state head generation owner until receipt receipt_gen',
         'test_monitor_lease_boundary: subject and SQLite head plus monitor_lane_sample after commit or rollback.'),
        ('Overflow', 1, overflow, 'version lost token open',
         'test_sqlite_monitor_overflow_and_resync: monitor_lane_sample and command result on the same edge.'),
        ('Race', 4, race, 'revision last sequence value failures open',
         'TestMonitorRace: monitorRaceDisk at the command boundary.'),
    ]:
        for n in range(1, size+1):
            stem = (stage or 'monitor').lower()+str(n)
            events = json.loads((dest/f'{stem}.json').read_text())
            raw = (dest/f'{stem}.disk.json').read_bytes()
            args = [] if stage else [json.loads((dest/f'outbox{n}.json').read_text())]
            rows, actions = extract(n, events, json.loads(raw), *args)
            module = 'Monitor'+stage
            digest = hashlib.sha256(raw).hexdigest()
            good = wrapper(module, digest, events, rows)
            # Disturb only a consuming disk field, preserving the full wire history.
            bad = [row.copy() for row in rows]
            index = list(actions)[(n-1) % len(actions)]
            bad[index][-1] ^= 1
            yield stem, module, events, rows, actions, fields.split(), source, good, wrapper(module, digest, events, bad)


def match(runner, spec, dest, report):
    trace = spec/'MonitorDisk.tla'
    for stem, *_, good, bad in cases(dest):
        for suffix, text, outcome in [('_disk', good, 'Missing'), ('_reject', bad, None)]:
            key = stem+suffix
            trace.write_text(text)
            (dest/f'{key}.tla').write_text(text)
            report['storage'][key] = bfs(runner, trace, CFG, dest, key, outcome)


def check_edge(module, action, before, after, row, i):
    if module == 'Monitor':
        target = {'Kill': 'conflict', 'Restart': 'retry'}[action]
        if before['pc'] != action.lower() or after != dict(before, pc=target, event=[7]):
            raise ValueError('wrong lifecycle edge')
        disk = [after[k] for k in MONITOR_FIELDS[:8]] + [int(after['leased']), after['settled'], len(after['queue']), *after['queue']]
    elif module == 'MonitorCommit':
        if (before['pc'], after['pc']) != {'Crash': ('start','inspect'), 'Retry': ('retry','verify')}[action]:
            raise ValueError('wrong commit edge')
        disk = after['rows']
    elif module == 'MonitorLease':
        if before['step'] != i or after['step'] != i+1 or after['receipt'] not in ([], [2,2,2]):
            raise ValueError('wrong lease edge')
        disk = [after[k] for k in ('head','gen','owner','until')] + ([1,2] if after['receipt'] else [0,0])
    elif module == 'MonitorOverflow':
        if before['pc'] != ('ack' if action == 'Interrupt' else action.lower()):
            raise ValueError('wrong overflow edge')
        disk = [after[k] for k in ('version','lost','token','open')]
    else:
        if action != 'Pair' and before['db'] != after['db']:
            raise ValueError('status or restart changed race state')
        disk = [after['db'][k] for k in ('rev','last','seq','value','failures','open')]
    if disk != row:
        raise ValueError(f'{module}.{action}: disk differs at edge {i+1}')


def readings(child, dest):
    from real_coverage import checked_control, checked_run, connected
    result = {}
    for stem, module, events, rows, actions, fields, source, good, bad in cases(dest):
        key, control = stem+'_disk', stem+'_reject'
        if not {key, control} <= child['storage'].keys():
            raise ValueError(f'{stem}: missing monitor replay or reject control')
        checked_control(dest, control, 'MonitorDisk', CFG, bad, child['storage'][control])
        checked_run(dest, key, 'MonitorDisk', CFG, 'Missing')
        path = connected(dest, key, 'MonitorDisk', 'Match')
        if ((dest/f'{key}.tla').read_text() != good or child['storage'][key] != dict(invariant='Missing', witness_steps=len(events))
                or [s['cursor'] for s in path] != list(range(len(events)+1))
                or [s['s']['event'] for s in path[1:]] != events or path != connected(dest, stem, 'Trace', 'Match')):
            raise ValueError(f'{stem}: wrong ordered monitor replay')
        for index, action in actions.items():
            check_edge(module, action, path[index]['s'], path[index+1]['s'], rows[index], index)
            op = module+'.'+action
            row = result.setdefault(op, dict(status='covered', fields=fields+WIRE_FIELDS.get(op, []), traces=[],
                                             checked_context=CONTEXT.get(op, '').split(), source=source))
            row['traces'].append(f'{stem}.disk.json / {key}.log.trace.json edge {index+1}')
    return result
