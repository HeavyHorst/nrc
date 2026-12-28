"""Bind worker, executor and read-only SQLite readings to consuming Match edges."""
import json

from run_browser_recovery import vector


def require(ok, where):
    if not ok:
        raise ValueError(f'inconsistent maintenance evidence: {where}')


CFG = 'INIT Start\nNEXT ReplayStep\nINVARIANT Missing\n'
MIB = 1 << 20


def admission_rows(dest):
    # Only the fixed workers count. A Refill in the historical lasso is
    # unreachable after successful synchronous admission on the first release.
    result = {}
    for log, capacity, reserves in [('slot_worker', 48, [0]), ('byte_worker', 2, [0, MIB])]:
        lines = [line.split()[1:] for line in (dest/f'{log}.log').read_text().splitlines()
                 if line.startswith('CREDIT ')]
        require(len(lines) == 4*len(reserves), log)
        for i, reserve in enumerate(reserves):
            part = lines[i*4:i*4+4]
            require([row[0] for row in part] == ['Init', 'Tick', 'Release', 'Drain'], 'admission ordering')
            rows = [list(map(int, row[1:])) for row in part]
            base = rows[0][3]
            require(base > 3, 'empty envelope')
            budget = (96 if capacity == 48 else 2)*(base+3)+reserve
            limits = [reserve, 48 if capacity == 48 else 8, budget, base]
            full = capacity*(base+3)
            require(rows == [limits+[capacity, full, capacity, 0, 0, 0, capacity, 0],
                             limits+[capacity, full, capacity, 1, 0, 8, capacity, 1],
                             limits+[capacity-1, full-base-3, capacity-1, 1, 0, 8, capacity, 1],
                             limits+[capacity, full-3, capacity, 0, 1, 7, capacity+1, 1]], log)
            result[f'{log}_{i}'] = [[r[4], r[7], r[8]] for r in rows[1:]]
    return result


def admission_wrapper(stem, events):
    pressure = 'TRUE' if stem.startswith('byte') else 'FALSE'
    cfg = CFG+f'CONSTANTS BytePressure = {pressure} FrameReserve = FALSE RetryOnRelease = TRUE\n'
    log = '<<' + ','.join(map(vector, events)) + '>>'
    return cfg, rf'''---- MODULE AdmissionTrace ----
EXTENDS Admission, Sequences
VARIABLE cursor
Log == {log}
Start == Init /\ cursor=0
Match == /\ cursor<Len(Log) /\ Next /\ cursor'=cursor+1
         /\ Log[cursor+1]= <<used', IF phase' \in {{"retry","drain"}} THEN 1 ELSE 0,
                              IF phase'="admitted" THEN 1 ELSE 0>>
ReplayStep == Match \/ UNCHANGED <<used,phase,cursor>>
Missing == ~(phase="admitted" /\ cursor=Len(Log))
====
'''


def admission(child, dest):
    from real_coverage import checked_control, checked_run, connected
    matches = child['admission_matches']
    result = {}
    for stem, rows in admission_rows(dest).items():
        cfg, text = admission_wrapper(stem, rows)
        checked_run(dest, stem, 'AdmissionTrace', cfg, 'Missing')
        states = connected(dest, stem, 'AdmissionTrace', 'Match')
        require(matches[stem] == dict(invariant='Missing', witness_steps=3)
                and (dest/f'{stem}.tla').read_text() == text
                and states == [dict(cursor=i, phase=phase, used=n) for i, (phase, n) in enumerate(zip(
                    ['tick', 'drain', 'retry', 'admitted'], [rows[0][0]]+[r[0] for r in rows]))], stem)
        _, control = admission_wrapper(stem, rows[:-1]+[rows[1]])
        checked_control(dest, stem+'_late', 'AdmissionTrace', cfg, control, matches[stem+'_late'])
        log, section = stem.rsplit('_', 1)
        for i, action in enumerate(['Tick', 'Drain', 'Tick']):
            row = result.setdefault('Admission.'+action, dict(status='covered', traces=[],
                fields='writer_in_flight writer_charged_bytes monitor_retry monitor_pending monitor_budget next_request'.split(),
                source='Worker credits before and after refusal, final release and synchronous retry, with slot and byte limits.'))
            row['traces'].extend([f'{log}.log.CREDIT[{4*int(section)+i+1}]', f'{stem}.log.trace.json.action[{i}]'])
    return result


def wrapper(module, events):
    log = '<<' + ','.join(map(vector, events)) + '>>'
    return rf'''---- MODULE Trace ----
EXTENDS {module}
VARIABLE cursor
Log == {log}
Start == Init /\ cursor=0
Match == /\ cursor<Len(Log) /\ Step /\ s'.event=Log[cursor+1] /\ cursor'=cursor+1
ReplayStep == Match \/ UNCHANGED <<s,cursor>>
Missing == ~(Done /\ cursor=Len(Log))
====
'''


def path(dest, stem, evidence, module, events):
    from real_coverage import checked_run, connected
    checked_run(dest, stem, 'Trace', CFG, 'Missing')
    states = connected(dest, stem, 'Trace', 'Match')
    expected = wrapper(module, events)
    require((dest/f'{stem}.tla').read_text() == expected and evidence.get('invariant') == 'Missing'
            and evidence.get('witness_steps') == len(events) == len(states)-1, stem)
    for i, state in enumerate(states):
        require(set(state) == {'cursor', 's'} and state['cursor'] == i
                and state['s']['event'] == (events[i-1] if i else []), (stem, i))
    return [state['s'] for state in states]


def maintenance_run(run, states, sites, record):
    zero = [0, 0, 0]
    size = [321, 257, 193] if run == 4 else [65, 0, 0]
    initial = dict(pc='start', run=0, size=zero, stale=zero, cursor=zero, next=1, budget=8,
                   tick=1, jobs=0, graphs=0, index=1, round=0, event=[])
    require(states[0] == initial and states[1] == dict(initial, pc='seed', run=run, size=size, event=[0, run])
            and states[-1]['pc'] == 'done', 'maintenance endpoints')
    if sites is not None:
        queued, durable, published = (sites[k] for k in ('queued', 'durable', 'published'))
        require(len(queued) == (0 if run == 4 else 3) and len(published) == [0, 2, 2, 1, 15][run]
                and len(sites.get('scanned', [])) == [0, 1, 2, 1, 0][run]
                and len(durable) == (15 if run == 4 else int(run != 2)), 'site counts')
    for i, (a, b) in enumerate(zip(states[1:], states[2:]), 1):
        pc, e, j = a['pc'], b['event'], a['index']-1
        expected = dict(a, event=e)
        if pc in ('seed', 'finish'):
            last = run != 4 or j == 2
            target = 'done' if pc == 'finish' else 'scan' if run == 4 else 'queue'
            require(e == [1, j, a['stale'][j], a['graphs']], 'audit')
            expected.update(pc=target if last else pc, index=1 if last else j+2)
            record('Audit', i, 'shard stale graphs', 'snapshot.py: ordered instance freshness and graph/receipt counts at seed and finish.')
        elif pc in ('uncommitted', 'committed', 'reopen', 'drained', 'retried'):
            target = {'uncommitted': 'kill' if run == 2 else 'commit',
                      'committed': 'kill' if run == 3 else 'ack', 'reopen': 'scan'}.get(pc, 'retry')
            require(e == [1, 0, a['stale'][0], a['graphs']], 'inspect')
            expected.update(pc=target, round=a['round']+int(target == 'retry'))
            record('Inspect', i, 'shard stale graphs', 'snapshot.py: independent SQLite read transaction at barrier, reopen or retry.')
        elif pc == 'queue':
            require(e == [4, j], 'queue')
            expected.update(pc='before' if j == 2 else pc, index=1 if j == 2 else j+2)
            if sites is not None:
                first = queued[0][1]
                require(first > 0 and queued[j] == [j+1, first+j, 0, [7, 0, 9][j]], 'queue membership')
                record('Queue', i, 'writer_in_flight request_id shard operation_id[15]',
                       'executor_linux.submit after successful push, with both writers and timer held before grouping.', f'queued[{j}]')
        elif pc == 'before':
            require(e == [5, 0], 'barrier')
            expected.update(pc='uncommitted')
        elif pc == 'commit':
            require(e == [5, 1], 'commit')
            expected.update(pc='committed', stale=[64, 0, 0], graphs=2)
            if sites is not None:
                require(durable == [[queued[0][1], 0, 3, 0, 1, b['stale'][0], b['graphs']]], 'group commit')
                record('Commit', i, 'request_id shard count rc autocommit stale graphs',
                       'execute_group immediately after commit: SQLite autocommit, stale and edge SELECTs before any callback.', 'durable[0]')
        elif pc == 'kill':
            require(e == [6], 'kill')
            expected.update(pc='reopen', cursor=zero)
            if sites is not None:
                (old, sig, new), = sites['kill']
                require(old > 0 and new > 0 and old != new and sig == 9 and sites['reset'] == [[*zero, 0, 0]], 'kill/reset')
                record('Kill', i, 'pid signal monitor_cursors monitor_through in_flight',
                       'SIGKILL wait status and replacement worker_db_attach before resubmission.', 'kill[0]', 'reset[0]')
        elif pc in ('ack', 'retry'):
            rank = j+1
            require(e == [3, j, (200 if a['round'] == 2 else 100)+rank, rank], 'reply')
            expected.update(pc=pc if not j else ['scan', 'retried', 'finish'][a['round']],
                            index=2-j, graphs=max(rank, a['graphs']))
            # A result alone cannot prove a graph write after rollback.
            if a['graphs'] == b['graphs']:
                record('Reply', i, 'CorrelationID EntityID', 'maintenance_model_test.go: decoded transaction result and edge ID on already committed graphs.')
        elif pc == 'scan':
            pending = [k % 3 for k in range(a['next']-1, a['next']+2) if a['stale'][k % 3] < size[k % 3]]
            k = pending[0]
            stale, cursor = a['stale'].copy(), a['cursor'].copy()
            # In the uncut mixed group the first Scan publishes an already
            # committed page. Reopened runs skip the durable stale prefix.
            offset = cursor[k] if run == 1 else stale[k]
            stale[k] = min(size[k], offset+64)
            cursor[k] = stale[k] if stale[k] < size[k] else 0
            tick, budget = (a['tick'], a['budget']-1) if a['budget'] else (a['tick']+1, 7)
            require(e == [2, k, a['cursor'][k], size[k] if a['cursor'][k] else 0, cursor[k],
                          size[k] if cursor[k] else 0, tick, budget], 'page')
            expected.update(pc='scan' if stale != size else 'finish' if run == 4 else 'drained',
                            cursor=cursor, stale=stale, budget=budget, tick=tick, jobs=a['jobs']+1, next=(k+1)%3+1)
            if sites is not None:
                n = a['jobs']
                req = published[n][1]
                require(req > (published[n-1][1] if n else 0)
                        and published[n] == [n+1, req, k, *e[4:6], k+1, tick, budget], 'committed page and published cursor')
                if run == 4:
                    require(durable[n] == [req, k, 1, 0, 1, stale[k], 0], 'committed page')
                    ref = f'durable[{n}]'
                elif run == 1 and n == 0:
                    require(req == queued[1][1] and durable[0][5] == stale[k], 'mixed publication')
                    ref = 'durable[0]'
                else:
                    idx = n-int(run == 1)
                    require(sites['scanned'][idx] == [req, stale[k]], 'standalone publication')
                    ref = f'scanned[{idx}]'
                record('Scan', i, 'request_id shard monitor_cursor monitor_through monitor_shard tick monitor_budget stale',
                       'execute_group post-commit stale SELECT joined to worker cursor publication before resubmit.',
                       f'published[{n}]', ref)
        else:
            raise ValueError(f'unexpected maintenance phase {pc}')
        require(b == expected, (run, i, pc))


def pressure(states, sites, record):
    require(states[0] == dict(used=0, admitted=0, refused=0, sent=0, collected=0, acks=0,
                              pages=0, drained=False, event=[]) and states[-1]['drained'], 'pressure endpoints')
    credits, groups = sites['credit'], sites['group']
    require(len(credits) == 225 and len(groups) == 4, 'pressure site counts')
    requests = []
    seq = group = 0
    for i, (a, b) in enumerate(zip(states, states[1:])):
        e = b['event']
        op, n, used = e[0], a['admitted'], a['used']
        expected = dict(a, event=e)
        require(not a['drained'], 'after drain')
        if op == 4:
            start = a['sent']+1
            count = min(32, used)
            pos = 50-start if start <= 49 < start+count else 0
            require(a['refused'] and a['sent'] == a['collected'] and (used == 48 or n == 112)
                    and e[1:] == groups[group] == [start, count, pos], 'dispatch')
            expected.update(sent=a['sent']+count)
            record('Dispatch', i, 'first count timer_position',
                   'execute_group before commit: first writer ordinal, member count and timer position.', f'group[{group}]')
            group += 1
        elif op == 7:
            require(e == [7, a['acks'], used] == [7, 111, 0] and sites['drained'] == [[a['collected']]]
                    and sites['snapshot'] == [[a['pages'], a['acks']]] == [[1, 111]], 'drain')
            expected.update(drained=True)
            record('Drain', i, 'released writer_in_flight stale receipts',
                   'Last release and zero writer count; snapshot.py checked receipt count and stale instance.',
                   'drained[0]', f'ledgerrow[{seq-1}]', 'snapshot[0]')
        else:
            ordinal, kind, req, writer, actual = credits[seq]
            require(ordinal == seq+1 and kind == op and req > 0, 'credit order')
            if op in (1, 3):
                retry = n == 48 and a['collected'] == 1
                require(used < 48 and (retry or a['sent'] == a['collected']) and n < 112
                        and e == [3 if retry else 1, n+1, used+1] and writer == (0 if retry else n+1)
                        and (not requests or req > requests[-1]), 'admission')
                requests.append(req)
                expected.update(admitted=n+1, used=used+1)
                action, source = 'Admit', 'submit after push: actual writer or timer identity and charged slots.'
            elif op == 2:
                require(e == [2, n, used] == [2, 48, 48] and not a['refused'] and writer == 0
                        and req == credits[seq+2][2], 'refusal')
                expected.update(refused=1)
                action, source = 'Refuse', 'submit rejection defer: Worker_Limit at writer_slots; same request ID on retry.'
            else:
                rank = a['collected']+1
                timer = rank == 49
                require(rank <= a['sent'] and req == requests[rank-1] and writer == (0 if timer else rank)
                        and e == [6 if timer else 5, rank, used-1 if timer else a['acks']], 'release')
                expected.update(collected=rank, used=used-1, pages=a['pages']+timer, acks=a['acks']+(not timer))
                action, source = 'Collect', 'release_completion after slot decrement, matched by request ID to admission and timer page or decoded task ACK.'
            require(actual == expected['used'], 'writer credit')
            fields = 'request_id operation_id[14] writer_in_flight writer_charged_bytes '
            record(action, i, fields+('requested_bytes' if op == 2 else 'charge'), source,
                   f'credit[{seq}]', f'ledgerrow[{seq}]', *(['published[0]'] if op == 6 else []))
            seq += 1
        require(b == expected, ('pressure', i))
    require(seq == len(credits) and group == len(groups), 'unused pressure observations')


def ledger(sites, batches, held=0):
    """Recompute the exact live set separately from the coarse TLA charge classes."""
    rows = sites['ledgerrow']
    base = rows[0][-1]
    live, writers = {}, []
    last = rows[0][2]-1
    for index, row in enumerate(rows, 1):
        seq, kind, req, op, hi, lo, lane, charge, slots, used, total, charged, *limits = row
        require(seq == index and limits == [64, 16, 16*MIB, 6*MIB, MIB, base] and 0 < base <= 4096
                and lane == int(op == 4) and req > 0 and op in (1, 2, 3, 4), 'ledger identity/limits')
        require((op == 1 and charge == base) or (op == 2 and base < charge <= 4096)
                or (op in (3, 4) and MIB+base <= charge <= MIB+131072+4096), 'charge class')
        if kind == 2:
            require(live.pop(req, None) == row[3:8], 'unmatched final release')
        else:
            require(req == last+1, 'request frontier')
            if kind == 1:
                last = req
                live[req] = row[3:8]
                if not lane:
                    writers.append(row)
            elif kind == 3:
                require(used == 48 and op == 1, 'slot refusal')
            else:
                require(kind == 4 and op == 3 and used < 48 and charged+charge > 10*MIB
                        and total+charge <= 16*MIB, 'byte refusal')
        outstanding = [r for r in live.values() if r[3] == 0]
        require(slots == len(live) <= 64 and used == len(outstanding) <= 48
                and total == sum(r[4] for r in live.values()) <= 16*MIB
                and charged == sum(r[4] for r in outstanding) <= 10*MIB, 'live credit totals')
    require(len(live) == held, 'unreleased credits')
    pos = 0
    for count, stale, tasks in batches:
        group = writers[pos:pos+count]
        size = sum(r[7] for r in group)
        require(len(group) == count and sites['batch'][pos:pos+count] == [
            [group[0][2], j, row[2], count, size, stale, tasks, 0] for j, row in enumerate(group)], 'batch membership')
        pos += count
    require(pos == len(sites['batch']) == len(writers)-(held-1 if held else 0), 'batch count')
    timer, = [r[2] for r in writers if r[3] == 1]
    published, = sites['published']
    require(sites['page'] == [[1, 0, 0, 0, 0, 0]] and published == [1, 1 if held else timer, 0, 0, 0, 1, 1, 7],
            'timer cursor and budget')
    return rows


def pressure_ledger(sites):
    rows = ledger(sites, [(32, 0, 32), (32, 1, 63), (32, 1, 95), (16, 1, 111)])
    require(len(rows) == len(sites['credit']), 'pressure ledger length')
    for row, (seq, kind, req, writer, used) in zip(rows, sites['credit']):
        require(row[:7] == [seq, {1: 1, 2: 3, 3: 1, 5: 2, 6: 2}[kind], req,
                            2 if writer else 1, writer, 201 if writer else 0, 0]
                and row[9] == used, 'pressure ledger join')


def blend(states, sites, record, events, peak):
    rows = ledger(sites, [(32, 0, 264), (17, 1, 280), (1, 1, 310)])
    initial = dict(n=0, bytes=0, refused=False, timer=False, read=False, stillFull=False, retried=False,
                   sent=0, collected=0, tasks=0, page=0, extra=False, done=False, event=[])
    require(states[0] == initial and len(rows) == 105 and len(sites['acks']) == 49
            and len(sites['dispatch']) == 2, 'blend endpoints')
    writers = []
    seq = 0
    for i, (a, b) in enumerate(zip(states, states[1:])):
        e, op = b['event'], b['event'][0]
        n = a['n']+1
        expected = dict(a, event=e)
        refs = []
        if op == 6:
            first = a['sent']+1
            count = min(32, a['n']-a['sent'])
            require(a['stillFull'] and a['sent'] == a['collected'] and count > 0
                    and e == [6, first, count, count if first+count == 50 else 0], 'blend dispatch')
            expected.update(sent=a['sent']+count)
            group = a['sent']//32
            require(sites['dispatch'][group] == [first, writers[first-1], count, e[3], sites['batch'][first-1][4]],
                    'pre-commit blend group')
            refs.append(f'dispatch[{group}]')
            fields = 'first request_id count timer_position bytes'
            source = 'execute_group before COMMIT: first writer ordinal and request ID, member count, timer position and group bytes.'
            action = 'Dispatch'
        elif op == 10:
            require(a['extra'] and not a['done'] and e == [10], 'blend audit')
            expected.update(done=True)
            action = None  # Controller check, not an implementation transition.
        else:
            row = rows[seq]
            fields = 'request_id operation lane in_flight writer_in_flight charged_bytes writer_charged_bytes '
            fields += 'requested_bytes' if op in (2, 3, 11) else 'charge'
            refs.append(f'ledgerrow[{seq}]')
            seq += 1
            if op == 1:
                large = 2 <= n <= 9
                cost = 1144 if large else 2
                require(n <= 48 and (n != 10 or a['refused']) and e == [1, n, cost]
                        and events[i] == [1, n, row[11]] and row[1] == 1
                        and row[3:6] == ([3, 0, n] if large else [2, n, 201])
                        and (not large or row[7] >= MIB+120000), 'blend writer')
                writers.append(row[2])
                expected.update(n=n, bytes=a['bytes']+cost)
                action = 'Admit'
                source = 'submit after push: charged bytes and writer slots for a small create or large transaction.'
            elif op == 2:
                require(n == 10 and not a['refused'] and e == [2] and row[1] == 4
                        and row[3:6] == [3, 0, 10], 'blend reject')
                refused = row[3:8]
                expected.update(refused=True)
                action = 'Reject'
                source = 'submit rejection: transaction demand exceeds remaining writer bytes while port bytes and slots suffice.'
            elif op in (3, 11):
                require(n == 49 and e == [op] and a['timer'] == a['read'] == (op == 11)
                        and not a['stillFull'] and row[1] == 3 and row[11] == peak, 'timer refusal')
                expected.update(timer=True, stillFull=op == 11)
                action = 'Tick' if op == 3 else 'StillFull'
                source = 'submit rejection: timer hit the writer slot limit '+('on tick.' if op == 3 else 'after read release.')
            elif op == 4:
                require(a['timer'] and not a['read'] and e == [4] and row[1] == 1 and row[3] == 4
                        and row[8:10] == [49, 48] and rows[seq][1:3] == [2, row[2]]
                        and sites['read'] == [[101, 0]], 'reserved read')
                refs.extend([f'ledgerrow[{seq}]', 'read[0]'])
                seq += 1
                expected.update(read=True)
                action = 'Read'
                source = 'Read lane admission and release at full writer occupancy, plus the decoded empty task page.'
            elif op == 5:
                require(a['collected'] == 1 and not a['retried'] and e == [5] and row[1] == row[3] == 1
                        and row[9] == 48, 'timer retry')
                writers.append(row[2])
                expected.update(retried=True, n=n, bytes=a['bytes']+2)
                action = 'Retry'
                source = 'submit after the first writer release and before the second: timer charged the released slot.'
                refs.insert(0, f'ledgerrow[{seq-2}]')
            elif op in (7, 8):
                rank = a['collected']+1
                require(rank <= a['sent'] and (rank != 2 or a['retried']) and row[1:3] == [2, writers[rank-1]]
                        and e == ([8] if rank == 49 else [7, rank]), 'blend release')
                large = 2 <= rank <= 9
                count = 0 if rank == 49 else 30 if large else 1
                if count:
                    require(sites['acks'][rank-1] == [rank, a['tasks']+1, count], 'task ACK')
                    refs.append(f'acks[{rank-1}]')
                else:
                    refs.append('published[0]')
                expected.update(collected=rank, bytes=a['bytes']-(1144 if large else 2),
                                tasks=a['tasks']+count, page=int(rank == 49))
                action = 'Collect'
                source = 'release_completion credit decrement joined to a decoded task result or timer cursor publication.'
            else:
                require(a['collected'] == 49 and not a['extra'] and e == [9] and row[1] == 1
                        and row[3:8] == refused and rows[seq][1:3] == [2, row[2]]
                        and sites['acks'][48] == [10, a['tasks']+1, 30], 'client retry')
                refs.extend([f'ledgerrow[{seq}]', 'batch[49]', 'acks[48]'])
                seq += 1
                expected.update(extra=True, tasks=a['tasks']+30)
                action = 'Extra'
                source = 'Retried transaction admission and release, committed batch and decoded 30-operation result.'
        require(b == expected, ('blend', i))
        if action:
            record(action, i, fields, source, *refs)
    require(states[-1]['done'] and seq == len(rows), 'incomplete blend')


def stream_chunks(sites, request, killed):
    chunks = sites['chunk']
    require(len(chunks) == len(sites['releasedchunk']) and (len(chunks) == 1 if killed else len(chunks) >= 2),
            'stream chunk count')
    for i, (chunk, released) in enumerate(zip(chunks, sites['releasedchunk']), 1):
        more = int(killed or i < len(chunks))
        require(len(chunk) == 5 and chunk[:4] == [i, request, 1, more] and 0 < chunk[4] <= MIB
                and released == [i, request, more, chunk[4]], 'stream chunk order or bytes')


def flow(mode, states, sites, record):
    killed = mode == 3
    batches = [(1, 0, 341)] + ([] if killed else [(3, 1, 343)])
    rows = ledger(sites, batches, 4 if killed else 0)
    require([r[1] for r in rows] == [1]*5+[2]*(1 if killed else 5)
            and [r[3] for r in rows[:5]] == [3, 2, 1, 2, 4]
            and [r[2] for r in rows[5:]] == [rows[4][2]]+([] if killed else [r[2] for r in rows[:4]])
            and sites['read'] == [[501, 0]], 'stream credits')
    stream_chunks(sites, rows[0][2], killed)
    (old, new), = sites['restart']
    require(old > 0 and new > 0 and old != new and sites.get('kill', []) == ([[old, 9]] if killed else [])
            and sites['stopping'] == ([[1, 4, 1]] if mode == 2 else [])
            and sites['returned'] == ([] if killed else [[0]])
            and sites['started'] == ([] if killed else [[rows[1][2], 0]])
            and sites['empty'] == ([] if killed else [[0]*6])
            and sites['snapshot'] == ([[0, 0], [0, 1]] if killed else [[2, 1]]), 'stream lifecycle')
    delivery = [[1, 342], [2, 343]]+[[0, i] for i in range(1, 342)] if mode == 1 else []
    require(sorted(sites.get('delivery', [])) == sorted(delivery), 'stream deliveries')
    current = dict(mode=0, held=False, queued=0, read=False, cut=False, final=False, started=False,
                   writes=0, stale=0, drained=False, delivered=False, restarted=False, event=[])
    require(states[0] == current, 'flow init')
    index = 0

    def step(event, action, fields, refs, source='', **changes):
        nonlocal index
        current.update(event=event, **changes)
        require(states[index+1] == current, ('flow', mode, index))
        if action:
            record(action, index, fields, source, *refs)
        index += 1

    step([0, mode], None, '', [], mode=mode)
    step([1], 'Chunk', 'ordinal request_id streaming more bytes', ['chunk[0]', 'releasedchunk[0]', 'ledgerrow[0]'],
         'First intermediate executor return queue pop joined to the worker release by ordinal, request and bytes.', held=True)
    for i in range(1, 4):
        step([i+1], 'Queue', 'request_id operation writer_in_flight writer_charged_bytes', [f'ledgerrow[{i}]'],
             'submit after push: two creates and a maintenance request behind the held stream.', queued=i)
    step([5], 'Read', 'lane in_flight writer_in_flight CorrelationID tasks', ['ledgerrow[4]', 'ledgerrow[5]', 'read[0]'],
         'Read lane admission, release and decoded task page with the stream and three queued writes still charged.', read=True)
    # Only graceful shutdown samples the worker transition. The external kill
    # and live gate are validated as schedule boundaries, not credited here.
    step([6, mode], 'Cut' if mode == 2 else None, 'stopping writer_in_flight monitor_pending',
         ['stopping[0]'], 'worker_db_begin_shutdown immediately after setting stopping while the stream is held.', cut=True)
    if not killed:
        step([7], 'Return', 'ordinal request_id streaming more bytes writer_in_flight', ['chunk', 'releasedchunk', 'ledgerrow[6]', 'returned[0]'],
             'Final worker release and executor spool return, including the streaming count after decrement.', held=False, final=True)
        step([13], 'StartGroup', 'request_id streaming', ['started[0]'],
             'execute_group entry before BEGIN: first queued writer and outstanding spool count.', started=True)
        step([8], 'Commit', 'request_id count bytes stale tasks status', ['batch[1]', 'batch[2]', 'batch[3]'],
             'execute_group after COMMIT: member request IDs and statuses, group bytes and SQLite task and stale counts.',
             queued=0, writes=2, stale=1)
        step([12], 'Drain', 'in_flight charged_bytes monitor_pending pending', ['empty[0]'],
             'worker_db_release after the last group completion: empty port and pending map.', drained=True)
        if mode == 1:
            step([9], 'Deliver', 'CorrelationID TaskID', ['delivery'],
                 'Decoded small-writer acknowledgments and all subscriber task updates.', delivered=True)
    step([10, *sites['snapshot'][0]], 'Restart', 'pid tasks stale', ['restart[0]', 'snapshot[0]'],
         'Original and replacement process IDs and read-only SQLite counts on reopen.', held=False, queued=0, restarted=True)
    if killed:
        step([11], 'Recover', 'request_id monitor_cursor monitor_budget stale', ['published[0]', 'page[0]', 'snapshot[1]'],
             'Replacement worker cursor publication and independent stale count after recovery.', stale=1)
    require(index+1 == len(states), 'flow suffix')


def controls(child, dest, stem, module, rows):
    """Rebuild each negative projection from the accepted log, not the report."""
    from real_coverage import checked_control

    def check(name, changed, group='negative'):
        checked_control(dest, name, 'Trace', CFG, wrapper(module, changed), child[group][name])

    if module == 'Flow':
        check(stem+'_partial', rows[:-1])
        if stem == 'flow3':
            check(stem+'_ghost', rows[:-2]+[[10, 2, 1], [11]])
        else:
            i = rows.index([7])
            check(stem+'_early', rows[:i]+[[13], [7]]+rows[i+2:])
            check(stem+'_early_commit', rows[:i+1]+[[8], [13]]+rows[i+3:])
    elif module == 'Blend':
        i = rows.index([4])
        check('blend_early_read', rows[:i-1]+[[4], [3]]+rows[i+1:])
        check('blend_early_refusal', rows[:i]+[[11], [4]]+rows[i+2:])
        for name, event in [('bytes', [2]), ('read', [4]), ('retry', [5]), ('client', [9])]:
            check('blend_'+name, [r for r in rows if r != event])
    elif module == 'Pressure':
        i = rows.index([2, 48, 48])
        check('pressure_early_refusal', rows[:i]+[[2, 48, 47]]+rows[i+1:])
        check('pressure_missing_refusal', rows[:i]+rows[i+1:])
        i = rows.index([3, 49, 48])
        check('pressure_missing_retry', rows[:i]+rows[i+1:])
        check('pressure_late_retry', rows[:i]+[rows[i+1], [3, 49, 47]]+rows[i+2:])
        i = rows.index([6, 49, 31])
        check('pressure_early_dispatch', rows[:i]+[rows[i+1], rows[i]]+rows[i+2:])
        check('pressure_suffix', rows+[rows[i]])
    else:
        case = stem[-1]
        check('truncated'+case, rows[:-1])
        check('suffix'+case, rows+[rows[-1]])
        if case == '4':
            check('overtake', rows[:12]+[rows[13][:-2]+rows[12][-2:], rows[12][:-2]+rows[13][-2:]]+rows[14:])
            check('cursor', rows[:7]+[[2, 0, 0, 0]+rows[7][4:]]+rows[8:])
            short = rows[:4]+[r[:-2]+[i//7+1, 6-i%7] for i, r in enumerate(rows[4:-3])]+rows[-3:]
            require(json.loads((dest/'mutant/maintenance4.json').read_text()) == short, 'seven-job tick')
            check('short_tick', short, 'implementation_mutants')
        else:
            i = rows.index([5, 0])+1
            check('early'+case, rows[:i]+[[1, 0, 64, 0]]+rows[i+1:])
            check('duplicate'+case, rows[:-1]+[[1, 0, 65, 3]])
            if case != '1':
                i = rows.index([6])+1
                check('partial'+case, rows[:i]+[[1, 0, 0, 2]]+rows[i+1:])


def maintenance(child, dest):
    result = admission(child, dest)
    require(child['maintenance_readings'] == 1, 'missing readings')
    for stem in ('maintenance1', 'maintenance2', 'maintenance3', 'maintenance4', 'pressure', 'blend', 'flow1', 'flow2', 'flow3'):
        module = stem.rstrip('1234').capitalize()
        events = json.loads((dest/f'{stem}.json').read_text())
        projected = [[1, e[1], 1144 if 2 <= e[1] <= 9 else 2] if module == 'Blend' and e[0] == 1 else e for e in events]
        states = path(dest, stem, child['replays'][stem], module, projected)
        controls(child, dest, stem, module, projected)
        sites = json.loads((dest/f'{stem}-sites.json').read_text())
        require(isinstance(sites, dict), stem)
        for rows in sites.values():
            for row in rows:
                vector(row)

        def record(action, index, fields, source, *refs):
            row = result.setdefault(module+'.'+action, dict(status='covered', fields=fields.split(), source=source, traces=[]))
            row['traces'].append(f'{stem}.json[{index}]')
            row['traces'].extend(f'{stem}-sites.json.{ref}' for ref in refs)

        if module == 'Maintenance':
            maintenance_run(int(stem[-1]), states, sites, record)
        elif module == 'Pressure':
            pressure_ledger(sites)
            pressure(states, sites, record)
        elif module == 'Blend':
            blend(states, sites, record, events, child['blend_writer_bytes'])
        else:
            flow(int(stem[-1]), states, sites, record)
    return result
