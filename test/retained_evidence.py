"""Join retained replay edges to process-local worker observations, not later pages."""
import json

from run_browser_recovery import vector


DAY = 86_400_000_000_000
SHORT = 300_000_000_000


def require(ok, where):
    if not ok:
        raise ValueError(f'inconsistent retained evidence: {where}')


def worker_sites(run, archive):
    """Keep worker order independent of Go collection order and JSON key order."""
    require(isinstance(archive, list) and len(archive) == (4 if run == 5 else 3 if run >= 6 else 2), 'process count')
    sites = []
    for generation, process in enumerate(archive):
        require(isinstance(process, dict), 'worker sites')
        for values in process.values():
            vector(values)
            require(len(values) >= 4 and values[:2] == [run, generation], 'scenario or generation')
        ordered = sorted(process.items(), key=lambda pair: pair[1][2])
        require([v[2] for _, v in ordered] == list(range(1, len(process)+1)), 'worker ordinals')
        sites.append({key: values[3:] for key, values in ordered})
    return sites


def replay(run, states, events, archive, result):
    from real_coverage import same_state

    dm = run >= 6
    first = 1 if dm else 41
    sites = worker_sites(run, archive)
    require(sites[0].get('open-0') == [0, 0, 0, 0, DAY], 'initial shard')
    state = dict(pc='start', run=0, pending=[], rows=[], synced=0, acked=[], sealed=0,
                 reading=False, broadcasts=0, alice=0, bob=0, left=False, floor=0, event=[])
    require(same_state(states[0], dict(cursor=0, s=state)), 'Init')
    cursor = generation = 0
    seen = [['open-0']] + [[] for _ in sites[1:]]

    for step, actual in enumerate(states[1:], 1):
        pc, rows = state['pc'], state['rows']
        n = len(rows)
        refs = []

        def site(name, *values):
            require(sites[generation].get(name) == list(values), (run, generation, pc, name))
            seen[generation].append(name)
            refs.append(f'sites{run}.json[{generation}].{name}')

        def record(action, fields, source):
            row = result.setdefault('Retained.'+action, dict(status='covered', fields=fields.split(),
                                                           source=source, traces=[]))
            row['traces'].extend(refs)
            if event:
                row['traces'].append(f'chat{run}.json[{cursor}]')

        def advance(target, *values, **changes):
            nonlocal event, expected
            event = list(values)
            expected = dict(state, pc=target, event=event, **changes)

        def ack(target, cid, seq, **changes):
            advance(target, 1, cid, seq, acked=sorted(set(state['acked']) | {seq}), **changes)

        def append_sites(cid, seq, msg):
            # The E2E segment limit forces one physical WAL record per generation.
            site(f'stage-{seq}', cid, msg, 1, 1, seq-1)
            site(f'result-{cid}', seq, msg, 1, int(cid == 12 and run in (6, 7)), 0)
            site(f'write-{seq}', 1, 0, 0, 0, 1)
            site(f'sync-{seq}', 1, 1, 0)

        event = expected = None
        if actual['s']['sealed'] != state['sealed']:
            k = state['sealed']+1
            require(run == 5 and not state['reading'] and k <= 4 and k < n, 'seal guard')
            advance(pc, sealed=k)
            site(f'seal-{k}', k, k)
            record('Seal', 'first_seq last_seq segments', 'Go seal barrier joined to the published descriptor and prefix length.')
        elif pc == 'start':
            advance('pair' if dm else 'stage', 0, run, run=run)
        elif pc in ('pair', 'rejoin'):
            advance('stage' if pc == 'pair' else 'dmPage', 6, alice=1, bob=1)
            site('membership-61', 1, 1, int(pc == 'pair'))
            record('Pair', 'alice bob online', 'worker_db_publish_dm_memberships: both user indexes before DMStarted.')
        elif pc == 'stage':
            advance({1: 'exit', 4: 'follow'}.get(run, 'write'), pending=[first])
            site('stage-1', 11, first, 1, 1, 0)
            record('Stage', 'correlation_id client_message_id buffered_record_count pending_appends high_water',
                   'retained_message_try_stage_append after pending-dedup registration.')
        elif pc == 'follow':
            advance('write', 17)
            site('follow-15', 1, 1, 41, 1, 2)
            record('Follow', 'sequence duplicate client_message_id buffered_record_count pending_appends',
                   'retained_message_queue_append after adding the duplicate follower to the held primary.')
        elif pc == 'write':
            advance('sync', *([16] if run == 3 else []), pending=[], rows=[first])
            site('result-11', 1, first, 1, 0, 0)
            if run == 4:
                site('result-15', 1, 41, 0, 0, 0)
            site('write-1', 1, 0, 0, 0, 1)
            if run == 3:
                site('due-1', 1, 0)
            record('Write', 'high_water client_message_id record_count durable_record_count pending_appends buffered_record_count pending_bytes',
                   'retained_message_write_complete after publication and batch clear, joined to finish_retained_send by sequence.')
        elif pc == 'sync':
            advance({2: 'exit', 4: 'follower'}.get(run, 'ack'), synced=1)
            if run == 3:
                site('resumed-1', 1, 0)
            site('sync-1', 1, 1, 0)
            record('Sync', 'high_water snapshot.record_count durable_record_count pending_bytes',
                   'retained_message_fsync_complete after successful completion, before crash gate and outbox release.')
        elif pc == 'exit':
            advance('restart', 4, 80+run)
            site(f'exit-{80+run}', state['synced'], len(state['pending']), state['synced'])
        elif pc == 'follower':
            ack('ack', 15, 1)
        elif pc == 'ack':
            ack({3: 'restart', 4: 'followerPage', 5: 'append', 7: 'peer'}.get(run, 'hold'), 11, 1)
        elif pc in ('append', 'fourth', 'fresh', 'peer'):
            seq = n+1
            cid, msg = (19, 55) if seq == 5 else (10+seq, seq)
            target = {2: 'append', 3: 'read', 4: 'index', 5: 'shrink'}[seq]
            if dm:
                require(not state['reading'], 'peer reader guard')
                target = 'deny' if state['left'] else 'read'
            else:
                require(state['sealed'] == n-1, 'append seal barrier')
            ack(target, cid, seq, rows=rows+[msg], synced=seq, pending=[])
            append_sites(cid, seq, msg)
            record('Peer' if dm else 'AppendRoom', 'ClientReqID AssignedSeq client_message_id sender held high_water record_count durable_record_count pending_appends',
                   'Staging, published result, cleared batch and completed fsync for this sequence joined to the decoded ACK.')
        elif pc == 'hold':
            advance('read', 12, pending=[2])
            site('hold-12', 2, int(run == 6), 1)
            record('Hold', 'client_message_id sender pinned', 'Admitted DM context held after connection pin, before queueing.')
        elif pc == 'read':
            require(dm or state['sealed'] == 2, 'pin guard')
            advance('leave' if dm else 'blocked', 13, reading=True)
            site('pin-52', 1, n, n if dm else 2)
            record('Pin', 'async_readers high_water messages', 'retained_history_finish at the held reader barrier.')
        elif pc == 'blocked':
            advance('release', 18)
            site('block-52', 1, 2, 1)
            record('Block', 'async_readers segments rotation_pending', 'Rotation guard returned with pending work and a live reader.')
        elif pc == 'release':
            advance('fourth', 2, 3, 3, 2, 2, 1, 41, reading=False)
            site('release-52', 1, 0)
            record('Release', 'holds_store_reader async_readers HighWaterSeq Sequence ClientMessageID',
                   'destroy_retained_history_context after unpin and the correlated exclusive page.')
        elif pc == 'index':
            require(state['sealed'] == 3, 'index guard')
            advance('restart', 5)
            record('Index', 'sealed-3', 'Go wait for sealed-3 after publication of the third descriptor.')
        elif pc == 'leave':
            advance('deny' if run == 7 else 'peer', 7, alice=0, left=True, reading=False)
            site('membership-62', 0, 1, 1)
            site('release-52', 1, 0)
            record('Leave', 'alice bob CorrelationID holds_store_reader async_readers',
                   'Membership publication and held reader release before resuming any held writer and sending DMLeft.')
        elif pc == 'deny':
            advance('restart', 14)
            record('Deny', 'CorrelationID OriginOpcode ErrorMessage',
                   'Go receives the outstanding denial and checks new read, send and subscribe denials on departed devices.')
        elif pc in ('restart', 'offline', 'adopted', 'expand'):
            generation += 1
            target = {'restart': 'list' if dm else 'page', 'offline': 'rejoin', 'adopted': 'config', 'expand': 'long'}[pc]
            advance(target, 3, pending=[], rows=rows[:state['synced']])
            high = state['synced']
            sealed = (1 if dm else 3 if run == 5 and generation == 1 else 0)
            if high:
                site(f'recovered-{high}', rows[high-1])
            site('open-0', high, int(high > 0), 0, sealed, SHORT if pc == 'adopted' else DAY)
            action = {'restart': 'Restart', 'offline': 'Offline', 'adopted': 'Reopen', 'expand': 'Expand'}[pc]
            # Only one-row or empty shards expose every recovered ID directly.
            if pc != 'restart' or high <= 1:
                record(action, 'high_water durable_record_count pending_appends segments retention',
                       'Go process restart, active WAL scan and initialized shard before new requests.')
        elif pc in ('list', 'partner'):
            if pc == 'list':
                advance('partner', 8, 0)
            else:
                advance('offline', 15, 1)
            record(pc.title(), 'CorrelationID Entries', 'Decoded DMList for the requesting principal after restart.')
        elif pc in ('other', 'retry'):
            cid = 22 if pc == 'other' else 21
            hit = 41 in rows
            ack('otherPage' if pc == 'other' else 'conflict', cid, 1, rows=rows if hit else [41],
                synced=n if hit else 1, broadcasts=int(not hit))
            if hit:
                site(f'result-{cid}', 1, 41, 0, 0, 0)
                record('Retry', 'ClientReqID AssignedSeq client_message_id Duplicate',
                       'finish_retained_send duplicate result joined to its ACK; no fresh retry inferred from later broadcasts.')
            else:
                append_sites(cid, 1, 41)
        elif pc == 'conflict':
            advance('verify', 9)
            record('Conflict', 'CorrelationID OriginOpcode ErrorMessage', 'Go ACK reader checks the exact ID-conflict response to request 23.')
        elif pc == 'broadcasts':
            advance('fresh' if run == 5 else 'done', 19, state['broadcasts'])
            record('Observe', 'broadcasts', 'Separate subscriber counts checked messages up to the correlated page barrier.')
        elif pc == 'shrink':
            require(state['sealed'] == 4, 'shrink guard')
            advance('snapshot', 20, reading=True)
            site('pin-53', 1, 5, 5)
            site('block-53', 1, 4, 0)
            record('Shrink', 'async_readers high_water messages remove_count lifecycle_in_flight',
                   'Pinned expiry reader and maintenance candidate count before the reader guard.')
        elif pc == 'expire':
            advance('adopted', 21, floor=4)
            site('expire-4', 4, 0, 0, 5)
            record('Expire', 'last_seq removed segments async_readers high_water',
                   'Message_Retain adoption: last removed descriptor, removed count and remaining prefix.')
        elif pc == 'config':
            advance('short', 10)
            site('config-51', SHORT)
            record('Config', 'retention', 'Active store retention at retained_history_finish before the five-minute history response.')
        else:
            target = {'before': 'restart', 'followerPage': 'before', 'otherPage': 'retry',
                      'page': 'other' if run == 4 else 'retry', 'verify': 'observer', 'observer': 'broadcasts',
                      'short': 'expand', 'long': 'done', 'dmPage': 'done', 'snapshot': 'expire'}
            require(pc in target, pc)
            page = [v for k in range(n, state['floor'], -1) for v in (k, rows[k-1])]
            advance(target[pc], 2, 0, state['synced'], *page, reading=False)
            if pc == 'snapshot':
                site('release-53', 1, 0)
                record('Snapshot', 'holds_store_reader async_readers HighWaterSeq Sequence ClientMessageID',
                       'Released expiry reader and its correlated pre-cleanup page.')
        if event:
            require(cursor < len(events) and event == events[cursor], (run, pc, 'event'))
            cursor += 1
        require(same_state(actual, dict(cursor=cursor, s=expected)), (run, step, pc))
        state = expected
    require(state['pc'] == 'done' and cursor == len(events), 'incomplete replay')
    if dm:
        # The DM run can stop before the asynchronous seal callback is delivered.
        if run == 7 or 'seal-1' in sites[0]:
            require(sites[0].get('seal-1') == [1, 1], 'DM seal')
            seen[0].append('seal-1')
    for process, expected in zip(sites, seen):
        # Seal publication races the next WAL write. The Go probe waits for
        # both before proceeding, not necessarily for the ACK first on the worker.
        order = list(process)
        for key in expected:
            if not key.startswith('seal-'):
                continue
            k = int(key[5:])
            after = {1: 'sync-1', 2: 'sync-2', 3: 'release-52', 4: 'result-21'}[k]
            before = {1: 'stage-3', 2: 'pin-52', 4: 'pin-53'}.get(k)
            if dm:
                after, before = ('sync-1', 'pin-52') if run == 7 else ('release-52', None)
            require(order.index(after) < order.index(key) and (before not in order or order.index(key) < order.index(before)), key)
        # Run 4 submits the two duplicate requests concurrently on separate sockets.
        if run == 4 and order[-2:] == ['result-21', 'result-22']:
            order[-2:] = ['result-22', 'result-21']
        require([k for k in order if not k.startswith('seal-')] == [k for k in expected if not k.startswith('seal-')]
                and set(order) == set(expected), (run, 'worker order', order, expected))


def readings(child, dest):
    from real_coverage import application_path

    if 'retained_evidence' not in child:
        return {}
    require(child['retained_evidence'] == {'version': 2, 'runs': 8}, 'version')
    require(child['replays'].keys() == {f'chat{i}' for i in range(1, 9)}, 'replay inventory')
    result = {}
    for run in range(1, 9):
        stem = f'chat{run}'
        events = json.loads((dest/f'{stem}.json').read_text())
        states = application_path(dest, stem, child['replays'][stem], 'Trace', ','.join(map(vector, events)))
        sites = json.loads((dest/f'sites{run}.json').read_text())
        replay(run, states, events, sites, result)
    return result
