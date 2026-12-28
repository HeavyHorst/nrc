"""Bind worker, executor and read-only SQLite readings to consuming Match edges."""
import json

from run_browser_recovery import vector


def require(ok, where):
    if not ok:
        raise ValueError(f'inconsistent maintenance evidence: {where}')


def path(dest, stem, evidence, module):
    # Like application_path, but this wrapper uses NEXT ReplayStep (Step is
    # already the imported production model's action disjunction).
    from real_coverage import checked_run, connected

    checked_run(dest, stem, 'Trace', 'INIT Start\nNEXT ReplayStep\nINVARIANT Missing\n', 'Missing')
    states = connected(dest, stem, 'Trace', 'Match')
    events = json.loads((dest/f'{stem}.json').read_text())
    log = '<<' + ','.join(map(vector, events)) + '>>'
    expected = rf'''---- MODULE Trace ----
EXTENDS {module}
VARIABLE cursor
Log == {log}
Start == Init /\ cursor=0
Match == /\ cursor<Len(Log) /\ Step /\ s'.event=Log[cursor+1] /\ cursor'=cursor+1
ReplayStep == Match \/ UNCHANGED <<s,cursor>>
Missing == ~(Done /\ cursor=Len(Log))
====
'''
    require((dest/f'{stem}.tla').read_text() == expected and evidence.get('invariant') == 'Missing'
            and evidence.get('witness_steps') == len(events) == len(states)-1, stem)
    for i, state in enumerate(states):
        require(state['cursor'] == i and state['s']['event'] == (events[i-1] if i else []), (stem, i))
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
        require(len(queued) == (0 if run == 4 else 3) and len(published) == (15 if run == 4 else 0)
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
                record('Queue', i, 'writer_in_flight request_id shard operation_id',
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
            if sites is not None and run == 4:
                n = a['jobs']
                req = published[n][1]
                require(req > (published[n-1][1] if n else 0)
                        and published[n] == [n+1, req, k, *e[4:6], k+1, tick, budget]
                        and durable[n] == [req, k, 1, 0, 1, stale[k], 0], 'committed page and published cursor')
                record('Scan', i, 'request_id shard monitor_cursor monitor_through monitor_shard tick monitor_budget stale',
                       'execute_group post-commit stale SELECT joined by request ID to worker cursor publication before resubmit. Only three shards are due.',
                       f'published[{n}]', f'durable[{n}]')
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
            record('Dispatch', i, 'first count timer_position', 'execute_group: actual FIFO batch and timer position before commit.', f'group[{group}]')
            group += 1
        elif op == 7:
            require(e == [7, a['acks'], used] == [7, 111, 0] and sites['drained'] == [[a['collected']]]
                    and sites['snapshot'] == [[a['pages'], a['acks']]] == [[1, 111]], 'drain')
            expected.update(drained=True)
            record('Drain', i, 'released writer_in_flight stale receipts', 'Final zero-credit release and snapshot.py validated tasks/receipts and stale instance.', 'drained[0]', 'snapshot[0]')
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
            record(action, i, 'request_id operation_id writer_in_flight', source, f'credit[{seq}]')
            seq += 1
        require(b == expected, ('pressure', i))
    require(seq == len(credits) and group == len(groups), 'unused pressure observations')


def maintenance(child, dest):
    result = {}
    for stem in ('maintenance1', 'maintenance2', 'maintenance3', 'maintenance4', 'pressure'):
        module = 'Pressure' if stem == 'pressure' else 'Maintenance'
        states = path(dest, stem, child['replays'][stem], module)
        sites = None
        if 'maintenance_readings' in child:
            file = dest/f'{stem}-sites.json'
            require(child['maintenance_readings'] == 1 and file.is_file(), stem)
            sites = json.loads(file.read_text())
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
        elif sites is not None:
            pressure(states, sites, record)
    return result
