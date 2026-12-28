"""Publication, retry and GC barriers. Each Step consumes one observation."""
import json

import durable_upload


def proxy_trace(data):
    return rf'''---- MODULE Proxy_gcTrace ----
EXTENDS ProxyGC
VARIABLE cursor
Log == <<{data}>>
Start == Init /\ cursor=0
Disk == <<Cardinality(s.temps),s.blob,s.grant,Cardinality(s.pending),
          IF Cardinality(s.pending)=0 THEN 0 ELSE s.confirmed,s.posts,
          Cardinality(s.receipts),Cardinality(s.receipts),s.quarantine,s.locks,
          s.blocked,s.replay,IF s.server THEN 1 ELSE 0,IF s.proxy THEN 1 ELSE 0>>
Do(k) == CASE k=1 -> Stage(1)
           [] k=2 -> Rename(1)
           [] k=3 -> Grant(1)
           [] k=4 -> Checkpoint
           [] k=5 -> Commit
           [] k=6 -> Observe
           [] k=7 -> RefuseServer
           [] k=8 -> RefuseProxy
           [] k=9 -> Sweep
           [] k=10 -> Resume
           [] k=11 -> MissingSource
           [] k=12 -> Republish
           [] k=13 -> Retry
           [] k=14 -> Shutdown
           [] k=15 -> FinalSweep
           [] OTHER -> FALSE
Snapshot(row) == CASE row[1]=6 -> <<row[2],row[3],row[4],row[6]>>
                   [] row[1]=10 -> s.snapshot \o <<row[11],row[3],row[10],row[8]>>
                   [] OTHER -> s.snapshot
Step == \/ /\ cursor<Len(Log) /\ Do(Log[cursor+1][1])
           /\ s'.snapshot=Snapshot(Log[cursor+1])
           /\ Disk'=Tail(Log[cursor+1]) /\ cursor'=cursor+1
        \/ UNCHANGED <<s,cursor>>
Missing == ~(s.pc=8 /\ cursor=Len(Log))
====
'''


def rows(folder, stem, schedule, width):
    data = json.loads((folder/f'{stem}.json').read_text())
    if ([r[0] for r in data] != schedule or any(len(r) != width or
            any(type(x) is not int or x < 0 for x in r) for r in data)):
        raise ValueError(f'{stem}: malformed or incomplete barrier sequence')
    return data


def summary(folder, family, key, values):
    matches = [r for r in json.loads((folder/f'{family}.json').read_text()) if r[:2] == key]
    if matches != [key+values]:
        raise ValueError(f'{family} {key}: boundary samples disagree with replay')


PROXY_INITIAL = dict(pc=0, cut=0, peer=0, blob=0, grant=0, temps=[], published=[], granted=[],
                     receipts=[], pending=[], posts=0, confirmed=0, locks=0, quarantine=0,
                     blocked=0, replay=0, snapshot=[], server=True, proxy=True)


def race(folder):
    stem = 'publication4'
    data = rows(folder, stem, [1,2,3,16,2,3,16,6,10,14,15], 17)
    actions = ('Stage(2) Rename(1) Grant(1) RaceCommit(1) Rename(2) Grant(2) RaceCommit(2) '
               'Observe Resume Shutdown FinalSweep').split()
    snapshot = []
    for i, (action, row) in enumerate(zip(actions, data, strict=True)):
        k, temp, blob, grant, count, saved, posts, receipts, files, q, locks, blocked, replay, server, proxy, pm, rm = row
        pending = [n for n in (1,2) if pm & n]
        committed = [n for n in (1,2) if rm & n]
        published = [n for n in (1,2) if i >= 3*n-2]
        granted = [n for n in (1,2) if i >= 3*n-1]
        if (pm+rm != 3 or pm & rm or count != len(pending) or receipts != files or files != len(committed)
                or temp != 2-len(published) or max(server, proxy) > 1):
            raise ValueError(f'{stem}: publisher identity mismatch at {i}')
        if k == 6:
            snapshot = [temp, blob, grant, saved]
        if k == 10:
            snapshot = snapshot + [locks, blob, q, receipts]
        state = dict(pc={6:5,10:7,14:7,15:8}.get(k,1), cut=4 if i >= 7 else 0, peer=2,
                     blob=blob, grant=grant, temps=[n for n in (1,2) if n not in published],
                     published=published, granted=granted, receipts=committed, pending=pending,
                     posts=posts, confirmed=saved, locks=locks, quarantine=q, blocked=blocked,
                     replay=replay, snapshot=snapshot, server=bool(server), proxy=bool(proxy))
        yield action, state, f'{stem}.json[{i}]'
    summary(folder, 'ProxyGC', [4,2], snapshot+[blocked, posts, replay, receipts, count, blob])


def staging(folder, cut):
    stem = f'staging{cut}'
    data = rows(folder, stem, list(range(1,9)), 4)
    log = []
    actions = [f'Recover({cut})', 'PreviewStep', 'Partial', 'Stop', 'Sweep', 'Age', 'Purge', 'Repeat']
    for i, (pc, src, q, eligible) in enumerate(data):
        if eligible != int(pc >= 6):
            raise ValueError(f'{stem}: wrong retention observation')
        if pc not in (4,6):
            log = log + ([src] if pc == 1 else [src,q])
        state = dict(pc=pc, cut=cut, peer=cut-1, src=src, q=q, eligible=bool(eligible), log=log)
        yield actions[i], state, f'{stem}.json[{i}]'
    summary(folder, 'Staging', [cut,cut-1], log)


def collector(folder, cut, peer):
    stem = f'collector{cut}'
    data = rows(folder, stem, [1]*cut+[2,3,3,4], 5)
    log = []
    for i, (k, active, q, temp, refused) in enumerate(data):
        pc = [1,1,1,2,3,3,4][i] if k == 1 else 5+i-cut
        if k == 2:
            log = [active,q,temp]
        if k == 3:
            log = log + [refused,active,q]
        state = dict(pc=pc, cut=cut, peer=peer, active=active, q=q, temp=temp, blocked=refused,
                     again=refused if k == 4 else 0, log=log)
        yield ['Prepare','Stop','Retry(s.pc=6)','Repeat'][k-1], state, f'{stem}.json[{i}]'
    summary(folder, 'GCCrashes', [cut,peer], log+[refused])


RETRY_INITIAL = dict(pc=0, cut=0, peer=0, round=1, snapshot=[], blob=0, grant=0, saved=0,
                     pending=1, posts=1, staged=0, receipt=0, writes=0, replay=0, locks=0,
                     quarantine=0, blocked=0, synced=False, refusals=0)


def retry(folder, cut, peer):
    stem = 'retry-'+['temp','blob','grant'][cut-1]+'-'+['before','after'][peer-1]
    schedule = list(range(1,cut+1))+[16,17,7,8,9,10,18,19,20,21]+([5] if peer == 2 else [])
    schedule += [7,8,9,10]+([11,12] if peer == 1 else [])+[13]
    data = rows(folder, stem, schedule, 18)
    names = {2:'Rename',3:'Grant',16:'LoseHTTP',17:'Publish',18:'LoseRename',19:'Refuse',20:'Refuse',
             21:'Confirm',5:'Commit',7:'KillServer',8:'KillProxy',9:'Sweep',10:'Restart',
             11:'MissingSource',12:'Restore',13:'Finish'}
    pcs = {1:0,2:0,3:0,16:1,17:2,18:9,19:9,20:10,21:2,5:3,7:4,8:5,9:6,11:7,12:7,13:8}
    snapshot, round_no, branch, synced = [], 1, 0, False
    # Digits are returned calls, in order: blob, root, grant, grant parent,
    # access parent, HEAD file; 7/8 are the injected file/directory errors.
    calls = {1:1, 2:2, 3:3452, 17:123452, 18:1, 19:7, 20:68, 21:62, 12:123452, 13:62 if peer == 2 else 0}
    for i, row in enumerate(data):
        k, temp, blob, grant, pending, saved, posts, receipt, files, q, locks, blocked, replay, server, proxy, code, staged, refusals = row
        if (code != calls.get(k,0) or temp != int(i == 0 or cut == 1 and i < schedule.index(9))
                or server != int(k not in (7,8,9,16)) or proxy != int(k not in (8,9,16,18,19,20))
                or (not pending and saved)):
            raise ValueError(f'{stem}: wrong process, temp or sync boundary {i}')
        synced = bool(blob and (synced or code in (123452,62)))
        if k == 16:
            snapshot = [temp,blob,grant,saved]
        if k == 7 and round_no == 2:
            branch = peer
        if k == 10:
            snapshot = snapshot + ([saved,posts,receipt,q] if round_no == 1 else [saved,locks,blob,q,receipt])
            round_no += 1
        if k == 21:
            snapshot = snapshot + [blob,posts,saved,refusals]
        state = dict(pc=pcs.get(k,1 if round_no == 2 else 7), cut=cut if snapshot else 0, peer=branch,
                     round=round_no, snapshot=snapshot, blob=blob, grant=grant, saved=saved if pending else data[i-1][5],
                     pending=pending, posts=posts, staged=staged, receipt=receipt, writes=files,
                     replay=replay, locks=locks, quarantine=q, blocked=blocked,
                     synced=synced, refusals=refusals)
        if i == 0:
            if state != RETRY_INITIAL:
                raise ValueError(f'{stem}: invalid in-flight upload')
            continue
        yield names[k], state, f'{stem}.json[{i}]'
    summary(folder, 'StorageRetry', [cut,peer], snapshot+[blocked,posts,replay,receipt,pending,blob])


UPLOAD_INITIAL = dict(pc=0, cut=0, peer=0, op=1, done=[], mask=0, names=0, stable=0, failed=False, ack=0, log=[])


def upload(folder, cut, peer, directories):
    label = f'baseline-{cut}-{peer}'
    state = UPLOAD_INITIAL
    directory, previous = None, 0
    if peer >= 4:
        seed, initial, _, _, directory, _ = durable_upload.observation(folder/f'{label}-seed.trace')
        if initial != 0 or seed != [1023,1,3,0]:
            raise ValueError(f'{label}: missing reuse seed')
        previous = seed[2]
    values = []
    for attempt, suffix in enumerate(('', '-retry'), 1):
        trace = folder/f'{label}{suffix}.trace'
        result, initial, successful, failed, root, refs = durable_upload.observation(trace, *(() if suffix else (cut,peer)))
        if (not root.is_absolute() or '..' in root.parts or (directory is not None and root != directory)
                or (not suffix and root in directories) or initial != previous):
            raise ValueError(f'{trace}: changed directory, reused schedule or discontinuous names')
        directories.add(root)
        directory, previous = root, result[2]
        mask, ack, names, partial = result
        if partial != (3 if peer == 3 and not suffix else 0):
            raise ValueError(f'{trace}: wrong short write')
        values.extend(result[:3] if suffix else result)
        ops = successful+failed+[11]
        state = dict(state, pc=attempt, cut=cut, peer=peer, names=initial, op=ops[0], done=[], mask=0,
                     stable=state['stable'] if suffix else initial, failed=False,
                     log=state['log']+[values[3]] if suffix else [])
        yield 'Retry' if suffix else f'BeginUpload({cut},{peer})', state, trace.with_suffix('.disk.json').name+'[0:2]'
        for op, following in zip(ops, ops[1:]):
            if op in failed:
                state = dict(state, failed=True, op=following)
                action = 'Fail'
            else:
                done = state['done']+[op]
                stable = state['stable']
                if {2,4,6,8,9,10}.issubset(done):
                    stable = 3
                elif {2,4}.issubset(done):
                    stable = max(1,stable)
                state = dict(state, op=following, done=done, mask=state['mask']+(1 << (op-1)),
                             names={3:1,7:3}.get(op,state['names']), stable=stable)
                action = 'Success'
            yield action, state, refs[op]
        state = dict(state, pc=8 if suffix else 3, ack=ack, names=names, log=state['log']+[mask,ack,names])
        yield 'Reply', state, trace.with_suffix('.disk.json').name+'[2:5]'
    summary(folder, 'DurableUpload', [cut,peer], values)


def histories(folder):
    directories = set()
    yield 'DurableUpload', UPLOAD_INITIAL, [upload(folder,*key,directories) for key in sorted(durable_upload.contract()[0])], {
        'mask':'Success', 'failed':'Fail', 'ack':'Reply'}
    yield 'GCCrashes', dict(pc=0, cut=0, peer=0, active=3, q=0, temp=0, blocked=0, again=0, log=[]), [
        collector(folder,*key) for key in ((2,0),(4,1),(7,1))], {'active':'Prepare', 'blocked':'Retry(s.pc=6)', 'again':'Repeat'}
    yield 'Staging', dict(pc=0, cut=0, peer=0, src=0, q=0, eligible=False, log=[]), [
        staging(folder,k) for k in (1,2)], {'src':'Partial','q':'Purge'}
    yield 'StorageRetry', RETRY_INITIAL, [retry(folder,k,p) for k in (1,2,3) for p in (1,2)], {
        'synced':'Refuse', 'staged':'Confirm', 'quarantine':'Sweep', 'replay':'Finish'}
    yield 'ProxyGC', PROXY_INITIAL, [race(folder)], {'receipts':'RaceCommit(1)', 'pending':'RaceCommit(2)'}


def record(state):
    def literal(key, value):
        if type(value) is bool:
            return str(value).upper()
        if type(value) is int and value >= 0:
            return str(value)
        if type(value) is list and all(type(x) is int and x >= 0 for x in value):
            items = ','.join(map(str,value))
            return '<<'+items+'>>' if key in ('snapshot','log') else '{'+items+'}'
        raise ValueError((key,value))
    return '['+', '.join(key+' |-> '+literal(key,value) for key,value in state.items())+']'


def projections(family, initial, histories, changes):
    # Only a completed schedule may reset. No reset or setup cursor is credited.
    edges = []
    for history in histories:
        if edges:
            edges.append(('',initial,None))
        edges.extend(history)
        if edges[-1][1]['pc'] != 8:
            raise ValueError(f'{family}: incomplete observation')
    operators = list(dict.fromkeys(a for a,_,_ in edges if a))
    branches = '\n    [] '.join(f'n={i} -> {a}' for i,a in enumerate(operators,1))
    log = [f'<<{operators.index(a)+1 if a else 0},{record(s)}>>' for a,s,_ in edges]
    stem = family+'Edges'
    module = stem+'Trace'

    def wrapper(values):
        data = ',\n'.join(values)
        return rf'''---- MODULE {module} ----
EXTENDS {family}
VARIABLE cursor
Readings == <<{data}>>
Start == Init /\ cursor=0
Do(n) == CASE n=0 -> /\ s.pc=8 /\ s'=Initial
    [] {branches}
    [] OTHER -> FALSE
Step == \/ /\ cursor<Len(Readings)
           /\ Do(Readings[cursor+1][1])
           /\ s'=Readings[cursor+1][2] /\ cursor'=cursor+1
        \/ UNCHANGED <<s,cursor>>
Missing == ~(s.pc=8 /\ cursor=Len(Readings))
====
'''

    yield stem,module,wrapper(log),edges
    for field,action in changes.items():
        index = next(i for i,(a,_,_) in enumerate(edges) if a == action)
        state = edges[index][1]
        value = state[field]
        wrong = [2] if type(value) is list else not value if type(value) is bool else value ^ 1
        bad = log.copy()
        bad[index] = bad[index].replace(record(state),record(dict(state, **{field:wrong})))
        yield stem+'_'+field,module,wrapper(bad),None
