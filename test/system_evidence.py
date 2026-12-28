"""Bind shard probes to consuming replay edges, including executor-side readings."""
import json

from run_browser_recovery import vector


def require(ok, where):
    if not ok:
        raise ValueError(f'inconsistent shard evidence: {where}')


def lane_indices(events, states):
    # TLC can take either lane next. Resolve every Match back to the exact
    # probe index; equal payloads in later rounds are not interchangeable.
    lanes = {'21': [], '40': []}
    for i, event in enumerate(events):
        if event[0] in (0, 11, 12):
            for indices in lanes.values():
                indices.append(i)
        else:
            require(len(event) >= 2 and str(event[1]) in lanes, ('lane', i))
            lanes[str(event[1])].append(i)
    cursor = dict.fromkeys(lanes, 0)
    require(states[0]['cursor'] == cursor and states[0]['s']['event'] == [], 'initial cursors')
    order = []
    for state in states[1:]:
        event = state['s']['event']
        require(event, 'silent system step')
        touched = lanes if event[0] in (0, 11, 12) else [str(event[1])]
        indices = set()
        for shard in touched:
            require(shard in lanes and cursor[shard] < len(lanes[shard]), 'lane overrun')
            indices.add(lanes[shard][cursor[shard]])
            cursor[shard] += 1
        require(len(indices) == 1 and state['cursor'] == cursor, 'lane cursors')
        index = indices.pop()
        require(event == events[index], ('lane event', index))
        order.append(index)
    require(sorted(order) == list(range(len(events))), 'unconsumed system events')
    return order


CONFIG = 'INIT Start\nNEXT ReplayStep\nINVARIANT Missing\n'


def wrapper(module, events):
    log = '<<' + ','.join(map(vector, events)) + '>>'
    expected = rf'''---- MODULE Trace ----
EXTENDS {module}
VARIABLE cursor
Log == {log}
'''
    if module == 'System':
        expected += r'''Start == Init /\ cursor=[i \in Shards |-> 0]
Match == Action /\ Consume(Log,cursor,cursor',s'.event)
ReplayStep == Match \/ UNCHANGED <<s,cursor>>
Missing == ~(Done /\ (\A i \in Shards: cursor[i]=Len(LaneLog(Log,i))))
====
'''
    else:
        expected += rf'''Start == Init /\ cursor=0
Match == /\ cursor<Len(Log) /\ {'Step' if module == 'Load' else 'Action'}
         /\ s'.event=Log[cursor+1] /\ cursor'=cursor+1
ReplayStep == Match \/ UNCHANGED <<s,cursor>>
Missing == ~(Done /\ cursor=Len(Log))
====
'''
    return expected


def controls(stem, rows):
    # Rebuild each fault from the verified probe, not the archived TLA log.
    def replace(index, *replacement):
        return rows[:index]+list(replacement)+rows[index+1:]

    if stem == 'load':
        yield 'load_early_refusal', replace(rows.index([2, 57, 1, 48]), [2, 57, 1, 47])
        yield 'load_missing_retry', replace(rows.index([1, 73, 2, 41]))
        i = rows.index([4, 73, 2, 0])
        delayed = replace(i)
        delayed.insert(delayed.index([3, 97, 16])+1, rows[i])
        yield 'load_late_peer', delayed
        yield 'load_foreign_ack', replace(i, [4, 73, 1, 0])
        yield 'load_suffix', rows+[rows[i]]
        return
    case = int(stem[-1])
    if stem.startswith('bundle'):
        i = rows.index([9, 1])
        yield f'early{case}', rows[:i]+[[8, 1, 1, 1]]+rows[i:]
        yield f'truncated{case}', rows[:-1]
        if case == 1:
            i = rows.index([8, 3, 3, 3])
            yield 'foreign', replace(i, [8, 2, 3, 3])
            yield 'suffix', rows+[rows[i]]
            yield 'suppressed', replace(i)
        elif case == 2:
            yield 'leaked', replace(rows.index([4, 1, 0, 2]), [4, 1, 2, 3])
        else:
            yield f'partial{case}', replace(rows.index([5])+1, [4, 1, 0, 0])
        return
    i = rows.index([4, 21, 0, 3])
    yield f'foreign{case}', replace(i, [4, 40, 0, 3])
    yield f'missing{case}', replace(i)
    if case == 1:
        i = rows.index([15, 40, 2, 2, 2, 0, 1])
        early = replace(i)
        early.insert(early.index([9, 40])+1, rows[i])
        yield 'early', early
        yield 'suffix', rows+[[4, 21, 0, 3]]
    elif case == 2:
        yield 'stale', replace(rows.index([13, 40]), [3, 40, 2, 2])
        lost = [[tag, shard, 0, 2] for tag in (4, 14) for shard in (21, 40)]
        require(all(rows.count(event) == 1 for event in lost), 'suppressed deliveries')
        yield 'suppressed', [event for event in rows if event not in lost]
    else:
        for shard in (40, 21):
            n = 2 if (case, shard) in ((3, 40), (4, 21)) else 1
            i = rows.index([6, shard, n], rows.index([11, 3])+1)
            require(rows[i+1] == [7, shard, n], 'restart page')
            yield f'recovery{case}_{shard}', rows[:i]+[[tag, shard, 3-n] for tag in (6, 7)]+rows[i+2:]
        yield f'duplicate{case}', replace(len(rows)-1, [7, 21, 4])


def check_controls(dest, child, stem, module, events):
    from real_coverage import checked_control

    for label, changed in controls(stem, events):
        group = 'negative'
        if label == 'suppressed':
            group = 'implementation_mutants'
            mutant = dest/'mutant'/f'{stem}.json'
            require(mutant.is_file() and json.loads(mutant.read_text()) == changed, 'suppressed probe')
        stats = child.get(group, {}).get(label)
        require(isinstance(stats, dict) and changed != events and (dest/f'{label}.tla').is_file(), label)
        checked_control(dest, label, 'Trace', CONFIG, wrapper(module, changed), stats)


def path(dest, stem, evidence, module, events):
    from real_coverage import checked_run, connected

    checked_run(dest, stem, 'Trace', CONFIG, 'Missing')
    states = connected(dest, stem, 'Trace', 'Match')
    require((dest/f'{stem}.tla').read_text() == wrapper(module, events) and evidence.get('invariant') == 'Missing'
            and evidence.get('witness_steps') == len(events) == len(states)-1, stem)
    if module == 'System':
        order = lane_indices(events, states)
    else:
        for i, state in enumerate(states):
            require(state['cursor'] == i and state['s']['event'] == (events[i-1] if i else []), (stem, i))
        order = range(len(events))
    return [state['s'] for state in states], order


def system(run, states, record):
    lane = dict(pc='route', rows=0, ack=0, sent=[], pending=[], received=[], round=0, key=1,
                stale=False, owner=0, replacement=[])
    initial = dict(run=0, workers=2, lane={'21': lane, '40': lane}, event=[])
    require(states[0] == initial and states[1] == dict(initial, run=run, event=[0, run])
            and all(x['pc'] == 'done' for x in states[-1]['lane'].values()), 'system endpoints')
    for i, (a, b) in enumerate(zip(states[1:], states[2:]), 1):
        e, lanes, workers = b['event'], a['lane'], a['workers']
        if e[0] in (11, 12):
            crash = run >= 3
            next_lanes = {j: dict(x, pc='route', pending=[]) if crash else dict(x, pc='commit') for j, x in lanes.items()}
            require(all(x['pc'] == 'wait' for x in lanes.values()) and workers == 2
                    and b == dict(a, workers=3 if crash else 2, lane=next_lanes, event=[11, 3] if crash else [12]), 'boundary')
            # Releasing the harness barriers alone is not a product observation.
            if crash:
                record('Boundary', i, 'signal TotalThreads', 'SIGKILL wait status and a new stats request on the restarted server before routing either lane.')
            continue
        shard = e[1]
        require(shard in (21, 40), 'shard')
        x = lanes[str(shard)]
        pc, k, n, r = x['pc'], x['key'], x['rows'], x['round']
        cid = 10*r+k
        y = x.copy()
        if pc == 'route':
            require(e == [1, shard, workers, shard % workers], 'owner')
            y.update(pc='send' if workers == 2 else 'snapshot', owner=e[3])
            record(pc, i, 'shard TotalThreads ThreadID', 'Decoded stats response on the workspace primary.')
        elif pc in ('send', 'peer'):
            if pc == 'peer':
                require(all(l['pc'] in ('peer', 'queued', 'quiet', 'held', 'disconnect', 'wait') for l in lanes.values()), 'peer gate')
            else:
                require(all(l['round'] >= r for l in lanes.values()), 'send round')
            require(e == [2, shard, 3 if pc == 'peer' else cid], 'send')
            y.update(pc='queued' if pc == 'peer' else 'gate' if cid == 2 else 'commit')
            record(pc, i, 'shard CorrelationID', 'Successful CreateTask socket write with operation key and round-specific correlation.')
        elif pc == 'gate':
            cut = int(run == 2 or (run, shard) in ((3, 40), (4, 21)))
            require(e == [8, shard, cid, k, n+1, 0, cut], 'gate')
            y.update(pc='peer', rows=n+cut, pending=[k] if cut else [])
            record(pc, i, 'shard correlation operation_id rows replayed autocommit', 'execute_group: task, history and receipt counts on the writer at the held cut. Only autocommit exposes the staged row.')
        elif pc == 'queued':
            require(e == [9, shard], 'queued')
            y.update(pc='quiet')
            record(pc, i, 'shard', 'worker_db_submit after successful peer admission while the primary is held.')
        elif pc == 'quiet':
            require(e == [5, shard], 'quiet')
            y.update(pc='held')
            record(pc, i, 'shard', 'Matched FIFO pong timestamps on both writers and subscriber, no early frames.')
        elif pc in ('held', 'snapshot'):
            require(e == [6, shard, n], 'snapshot')
            y.update(pc='list' if pc == 'snapshot' else 'disconnect' if run == 2 else 'wait')
            record(pc, i, 'shard rows', 'systemRows: read-only SQLite transaction matching tasks, history and operation receipts by ID.')
        elif pc == 'disconnect':
            require(e == [10, shard], 'disconnect')
            y.update(pc='wait', stale=True)
            record(pc, i, 'shard stale', 'worker_db_drain found the saved handle absent; replacement connected and subscribed before release.')
        elif pc == 'commit':
            # Key 2's post-commit gate already consumed its durable marker.
            # In that case only the peer marker remains before the replies.
            target = n+1 if cid == 2 else k
            replay = target <= n
            require(e == [15, shard, 10*r+target, target, max(target, n), int(replay), 1]
                    and target <= n+1 and (not replay or r > 0), 'commit marker')
            y.update(pc='commit' if cid == target == 2 else 'reply', rows=e[4],
                     pending=x['pending'] if replay else x['pending']+[target])
            if not replay:
                record(pc, i, 'shard correlation operation_id rows replayed autocommit', 'Retrieval of a unique lane-local execute_group marker: matching post-COMMIT task/history/receipt counts and fresh result. No cross-lane commit order.')
        elif pc == 'reply':
            require(e == ([13, shard] if x['stale'] else [3, shard, cid, k]), 'reply')
            y.update(pc=('reply' if not r else 'send') if k == 2 else 'observe', key=3 if k == 2 else k,
                     stale=False, ack=x['ack'] if x['stale'] else k, replacement=x['pending'] if run == 2 and k == 3 else [])
            if not x['stale'] and not y['replacement']:
                record(pc, i, 'shard CorrelationID key', 'Decoded TaskCreated ACK and task identity; no inferred replacement deliveries.')
        elif pc == 'observe':
            if x['replacement'] or x['pending']:
                queue, delivered, tag = ('replacement', 'received', 14) if x['replacement'] else ('pending', 'sent', 4)
                require(e == [tag, shard, 0, x[queue][0]], 'delivery')
                y[queue], y[delivered] = x[queue][1:], x[delivered]+[e[3]]
                record(pc, i, 'recipient shard CorrelationID key', 'TaskCreated decoded on the replacement or original subscriber before the matching pong.')
            else:
                require(e == [5, shard], 'fence')
                y.update(pc='snapshot')
        elif pc == 'list':
            require(e == [7, shard, n], 'list')
            y.update(pc='done' if r == 2 else 'send', round=0 if k == 1 else r+1, key=2)
            record(pc, i, 'shard rows', 'Correlated task page on the subscriber, checked against SQL and all known task identities.')
        else:
            raise ValueError(f'unexpected lane phase {pc}')
        require(b == dict(a, lane={**lanes, str(shard): y}, event=e), (run, i, pc))


def load(states, sites, record):
    peers = [57, 73]
    require(states[0] == dict(a=0, refused=0, ack=0, sent=0, credits=0, peers=peers, rows=[0]*3, check=0, event=[])
            and states[-1]['check'] == 7 and len(sites['charged']) == len(sites['returned']) == 112, 'load endpoints')
    for i, (a, b) in enumerate(zip(states, states[1:])):
        e, used, sent, ack = b['event'], a['credits'], a['sent'], a['ack']
        expected = dict(a, event=e)
        if e[0] in (1, 4):
            j = a['a'] if e[0] == 1 else ack
            n = j+1
            w = peers.index(n)+1 if n in peers else 0
            req = sites['charged'][j][1]
            require(req > (sites['charged'][j-1][1] if j else 0), 'load request order')
            if e[0] == 1:
                require(ack == sent and used < 48 and e == [1, n, w, used+1]
                        and sites['charged'][j] == [n, req, used+1], 'charge')
                expected.update(a=n, credits=used+1)
                record('Admit', i, 'operation_id request_id writer_in_flight', 'submit after successful writer push.', f'charged[{j}]')
            else:
                rows = a['rows'].copy()
                require(ack < sent and e == [4, n, w, rows[w]] and sites['returned'][j] == [n, req, used-1], 'release')
                rows[w] += 1
                expected.update(ack=n, credits=used-1, rows=rows)
                record('Collect', i, 'operation_id request_id writer_in_flight OrderIndex', 'release_completion after slot decrement joined to admission and correlated ACK by operation ordinal.', f'charged[{j}]', f'returned[{j}]')
        elif e[0] == 2:
            w = a['refused']+1
            require(ack == sent and used == 48 and w <= 2 and e == [2, peers[w-1], w, used], 'refusal')
            expected.update(refused=w)
            record('Refuse', i, 'operation_id workspace writer_in_flight', 'Worker_Limit at writer_slots and matching db_worker_overloaded response.')
        elif e[0] == 3:
            require(ack == sent and a['refused'] == 2 and used and (used == 48 or a['a'] == 112)
                    and e == [3, sent+1, min(32, used)], 'dispatch')
            expected.update(sent=sent+e[2])
            record('Dispatch', i, 'first count', 'execute_group checked every operation ID in the FIFO group before commit.')
        else:
            j = a['check']
            audit = [[5, 0], [8, 1, 57], [8, 2, 73], [6, 0, 110], [6, 1, 1], [6, 2, 1], [7, 50]]
            require(ack == 112 and j < 7 and e == audit[j], 'load audit')
            expected.update(check=j+1)
            if e[0] == 6:
                record('Audit', i, 'workspace rows', 'Correlated task lists checked against ordered ACKs for each workspace.')
        require(b == expected, ('load', i))


def shared(run, states, sites, record):
    zero = [0]*3
    initial = dict(pc='start', run=0, round=1, queue=[], pos=1, db=zero, staged=zero, fresh=[],
                   sent=zero, receipt=zero, ack=[[], [], []], frame=1, event=[])
    require(states[0] == initial and states[1] == dict(initial, pc='collect', run=run, event=[0, run])
            and states[-1]['pc'] == 'done', 'bundle endpoints')
    queued, staged, durable = (sites[k] for k in ('queued', 'staged', 'durable'))
    require(len(queued) == len(staged) == 9 and len(durable) == (6 if run == 3 else 9), 'bundle samples')
    originals = zero.copy()
    for i, (a, b) in enumerate(zip(states[1:], states[2:]), 1):
        pc, e, r, pos = a['pc'], b['event'], a['round'], a['pos']
        expected = dict(a, event=e)
        base = (r-1)*3
        after = r == 1 and run >= 4
        crash = r == 1 and run >= 3
        if pc == 'collect':
            order = ([1, 2, 3], [3, 2, 1], [2, 1, 3])[r-1]
            w = order[len(a['queue'])]
            j = base+w-1
            cid, req, shard, used = queued[j]
            require(e == [1, cid] and cid == 100*r+w and shard == 40 and used == len(a['queue'])+1
                    and req == queued[base+order[0]-1][1]+used-1 and req > 0, 'worker admission')
            expected.update(pc='stage' if used == 3 else pc, queue=a['queue']+[w])
            record('Collect', i, 'correlation request_id shard writer_in_flight', 'worker_db_submit after successful admission with the executor held before collecting followers.', f'queued[{j}]')
        elif pc == 'stage':
            w = a['queue'][pos-1]
            j = base+w-1
            ranks = a['staged'].copy()
            fresh = not ranks[w-1] and not (r == 1 and run in (2, 5) and w == 2)
            if fresh:
                ranks[w-1] = sum(bool(n) for n in ranks)+1
                originals[w-1] = 100*r+w
            present = int(bool(ranks[w-1]))
            frames = 5 if fresh else 1
            require(e == [2, w, frames] and staged[j] == queued[j][:2]+[
                frames, 0, 2*present, present, 4*present, ranks[w-1], originals[w-1]], 'savepoint')
            expected.update(pc='cut' if pos == 3 else pc, pos=pos%3+1, staged=ranks,
                            fresh=sorted(a['fresh']+[w]) if fresh else a['fresh'])
            record('Stage', i, 'request_id count autocommit tasks edges history asset_id original_correlation',
                   'execute_group after each savepoint, before taking the next job: workspace SQL rows, receipt and output frame count.', f'queued[{j}]', f'staged[{j}]')
        elif pc in ('cut', 'boundary'):
            if pc == 'cut':
                require(e == [3, int(after)], 'cut')
                expected.update(pc='held')
            elif crash:
                require(e == [5], 'crash')
                expected.update(pc='reopen', staged=a['db'], fresh=[])
                if not after:
                    originals = zero.copy()
            else:
                require(e == [6], 'release')
                expected.update(pc='reply')
            # Count only actual commits, never a barrier release or the
            # unobserved rollback inside the killed process.
            if (pc == 'cut' and after) or (pc == 'boundary' and not crash):
                start = base-(3 if run == 3 else 0)
                refs = []
                for w in range(3):
                    row = staged[base+w].copy()
                    row[3] = 1
                    require(durable[start+w] == row, 'committed workspace')
                    refs.append(f'durable[{start+w}]')
                expected.update(db=a['staged'], receipt=a['staged'])
                record(pc.title(), i, 'request_id autocommit tasks edges history asset_id original_correlation',
                       'execute_group immediately after COMMIT: all three workspace SELECTs and original receipt correlations before callbacks.', *refs)
        elif pc in ('held', 'reopen', 'visible'):
            require(e == [4]+a['db'], 'graph snapshot')
            expected.update(pc={'held': 'quiet', 'reopen': 'list', 'visible': 'observe'}[pc])
            record('Snapshot', i, 'asset_ids', 'snapshot.py: independent SQLite graph, sequence, history and receipt validation across all workspaces.')
        else:
            j = pos-1
            n = a['db'][j]
            expected.update(pos=pos%3+1)
            if pc == 'quiet':
                require(e == [9, pos], 'quiet')
                expected.update(pc='boundary' if pos == 3 else pc)
                record('Quiet', i, 'workspace', 'Matching FIFO pongs from writer and observer while the group is held, no early frames.')
            elif pc == 'reply':
                reply = [0, 65535, 1, 2*n-1, 1, 2*n, 3, n, 5, n] if n else [1, 3]
                require(e == [7, pos, 100*r+pos]+reply, 'transaction reply')
                ack = a['ack'].copy()
                ack[j] = reply
                expected.update(pc='visible' if pos == 3 else pc, ack=ack)
                record('Reply', i, 'workspace CorrelationID Status FailedOperation Results', 'Decoded transaction result with typed entity IDs or failing edge index.')
            elif pc == 'observe':
                frame = a['frame']
                if pos in a['fresh'] and frame <= 4:
                    require(e == [8, pos, [1, 1, 2, 3][frame-1], [2*n-1, 2*n, n, n][frame-1]], 'broadcast')
                    sent = a['sent'].copy()
                    sent[j] += 1
                    expected.update(pos=pos, frame=frame+1, sent=sent)
                    record('Observe', i, 'workspace kind EntityID', 'Decoded task, asset and edge broadcasts on the matching observer before its pong.')
                else:
                    require(e == [9, pos], 'bundle fence')
                    expected.update(pc='list' if pos == 3 else pc, frame=1)
            elif pc == 'list':
                require(e == [10, pos, n], 'workspace read')
                if pos == 3:
                    expected.update(pc='done' if r == 3 else 'collect', round=r+1, queue=[], fresh=[])
                record('Read', i, 'workspace asset_id', 'Correlated task, asset and edge lists checked against the full durable graph.')
            else:
                raise ValueError(f'unexpected bundle phase {pc}')
        require(b == expected, (run, i, pc))


def readings(name, child, dest):
    require(name in ('system', 'shared_shard'), name)
    if 'system_readings' not in child:
        return {}  # Old archives allowed silent commits and lack the SQL samples.
    require(child['system_readings'] == 1, 'version')
    runs = ({f'system{i}': 'System' for i in range(1, 5)} if name == 'system' else
            {**{f'bundle{i}': 'Shared' for i in range(1, 6)}, 'load': 'Load'})
    result = {}
    require(child['replays'].keys() == runs.keys(), 'replay inventory')
    for stem, module in runs.items():
        events = json.loads((dest/f'{stem}.json').read_text())
        states, order = path(dest, stem, child['replays'][stem], module, events)
        check_controls(dest, child, stem, module, events)

        def record(action, index, fields, source, *refs):
            row = result.setdefault(module+'.'+action, dict(status='covered', fields=fields.split(), source=source, traces=[]))
            row['traces'].append(f'{stem}.json[{order[index]}]')
            row['traces'].extend(f'{stem}-sites.json.{ref}' for ref in refs)

        if module == 'System':
            system(int(stem[-1]), states, record)
            continue
        file = dest/f'{stem}-sites.json'
        require(file.is_file(), stem)
        sites = json.loads(file.read_text())
        keys = {'charged', 'returned'} if module == 'Load' else {'queued', 'staged', 'durable'}
        require(isinstance(sites, dict) and sites.keys() == keys, stem)
        for rows in sites.values():
            for row in rows:
                vector(row)
        if module == 'Load':
            load(states, sites, record)
        else:
            shared(int(stem[-1]), states, sites, record)
    return result
