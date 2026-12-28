"""Bind live storage reads to individual ProxyGC and Monitor transitions."""
import json

from model_hunts import bfs
from run_browser_recovery import vector


CFG = 'INIT Start\nNEXT Step\nINVARIANT Missing\n'
PROXY = ('Stage Rename Grant Checkpoint Commit Observe RefuseServer RefuseProxy Sweep '
         'Resume MissingSource Republish Retry Shutdown FinalSweep').split()
PROXY_PC = [1, 1, 1, 2, 3, 4, 4, 4, 5, 6, 6, 6, 7, 7, 8]
PROXY_FIELDS = ('temps blob grant pending confirmed posts receipts attachments quarantine '
                'lockRefusals blocked replay server proxy').split()
MONITOR_FIELDS = 'seq obs failures missing episode retired first ack leaseGeneration receiptOrdinal depth queue'.split()
MONITOR_PC = dict(sample='Sample', status='Inspect', initial='Initial', claim='Claim', reclaim='Claim',
                  conflict='Conflict', value='ValueConflict', repeat='Repeat', after='After', other='Other',
                  ackRetry='AckRetry', staleRun='StaleRun', staleAck='StaleAck', closed='Closed',
                  closedStatus='ClosedStatus', retry='Retry', settlement='Replay', survived='Survived',
                  snapshot='Snapshot', drain='Drain', reactivated='Reactivated', opened='Opened',
                  again='Again', active='Active', second='Second', previous='Previous')


def inputs(name, folder):
    if name == 'proxy_gc':
        for cut in (5, 6):
            stem = f'publication{cut}'
            rows = json.loads((folder/f'{stem}.json').read_text())
            schedule = [k for k in range(1, 16) if k not in ((5,) if cut == 5 else (11, 12))]
            if [r[0] for r in rows] != schedule or any(len(r) != 15 for r in rows):
                raise ValueError(f'{stem}: incomplete publication schedule')
            controls = {'blob': (1, 2), 'grant': (2, 3), 'checkpoint': (3, 5)} if cut == 5 else {'receipt': (4, 7)}
            yield stem, 'Proxy_gcTrace', rows, None, controls
    elif name == 'monitoring':
        for n in range(1, 5):
            stem = f'outbox{n}'
            rows = json.loads((folder/f'{stem}.json').read_text())
            events = json.loads((folder/f'monitor{n}.json').read_text())
            if (len(rows) != len(events) or events[0] != [0, n] or events.count([7]) != 2
                    or any(len(row) < 11 or len(row) != 11+row[10] for row in rows)):
                raise ValueError(f'{stem}: incomplete delivery schedule')
            probe, column = [([6,1,2,1,1], 8), ([6,2,4,1,0], 9), ([1,5,1,1,1], 11), ([5,0], 5)][n-1]
            yield stem, 'MonitorTrace', rows, events, {('lease', 'receipt', 'queue', 'retired')[n-1]: (events.index(probe), column)}
    else:
        raise ValueError(name)


def vectors(rows, events):
    if events is None:
        return ','.join(map(vector, rows))
    return ','.join(f'<<{vector(e)},{vector(r)}>>' for e, r in zip(events, rows, strict=True))


def controls(stem, rows, events, changes):
    for field, (i, j) in changes.items():
        bad = [r.copy() for r in rows]
        bad[i][j] ^= 1
        yield stem+'_'+field, vectors(bad, events)


def match(name, runner, spec, output, report, wrapper):
    results = report['storage'] = {}
    for stem, module, rows, events, changes in inputs(name, output):
        trace = spec/f'{module}.tla'
        for key, data in [(stem, vectors(rows, events)), *controls(stem, rows, events, changes)]:
            trace.write_text(wrapper(data))
            (output/f'{key}.tla').write_text(trace.read_text())
            results[key] = bfs(runner, trace, CFG, output, key, 'Missing' if key == stem else None)


def publication(stem, rows, states):
    if states[0]['pc'] != 0 or states[0]['peer'] != 0 or states[0]['cut'] != 0 or states[0]['snapshot'] != []:
        raise ValueError(f'{stem}: wrong initial state')
    snapshot = []
    for i, (row, s) in enumerate(zip(rows, states[1:], strict=True)):
        k = row[0]
        if k == 6:  # Observe: temporary names, blob, grant, journal confirmation.
            snapshot = [row[1], row[2], row[3], row[5]]
        elif k == 10:  # Resume: append refused locks, live blob, quarantine, receipts.
            snapshot.extend([row[10], row[2], row[9], row[7]])
        if s['snapshot'] != snapshot:
            raise ValueError(f'{stem}: wrong snapshot at publication edge {i}')
        receipts = len(s['receipts'])
        disk = [len(s['temps']), s['blob'], s['grant'], len(s['pending']), s['confirmed'] if s['pending'] else 0,
                s['posts'], receipts, receipts, s['quarantine'], s['locks'], s['blocked'], s['replay'],
                int(s['server']), int(s['proxy'])]
        if (row[1:] != disk or s['pc'] != PROXY_PC[k-1] or s['peer'] != 1
                or s['cut'] != (int(stem[-1]) if k >= 6 else 0)
                or s['published'] != ([1] if k >= 2 else []) or s['granted'] != ([1] if k >= 3 else [])):
            raise ValueError(f'{stem}: wrong publication edge {i}')
        yield i, 'ProxyGC.'+PROXY[k-1]


def outbox(stem, rows, events, states):
    if states[0]['pc'] != 'start' or states[-1]['pc'] != 'done':
        raise ValueError(f'{stem}: incomplete monitor path')
    for i, (row, event, s) in enumerate(zip(rows, events, states[1:], strict=True)):
        before = states[i]
        disk = [s[k] for k in MONITOR_FIELDS[:8]] + [int(s['leased']), s['settled'], len(s['queue']), *s['queue']]
        if row != disk or s['event'] != event or s['scenario'] != events[0][1]:
            raise ValueError(f'{stem}: wrong outbox edge {i}')
        # Dispatch can interleave with the operator at the same pc. Neither
        # the scenario selector nor process lifecycle is a storage reading.
        if event[0] in (0, 7):
            continue
        pc = before['pc']
        if event[:2] == [6, 2]:
            action = {'wrong': 'Wrong', 'settle': 'Settle'}[before['dispatch']] if pc != 'settlement' else 'Replay'
        elif pc == 'race':
            action = 'Ack' if event[0] == 4 else 'Close'
        else:
            action = MONITOR_PC[pc]
        yield i, 'Monitor.'+action


def proven(name, child, dest):
    from real_coverage import application_path, checked_run, connected

    if 'storage' not in child:  # Older archives have no per-transition captures.
        return {}
    results = child['storage']
    readings = {}
    for stem, module, rows, events, changes in inputs(name, dest):
        data = vectors(rows, events)
        path = application_path(dest, stem, results[stem], module, data)
        if [node['cursor'] for node in path] != list(range(len(rows)+1)):
            raise ValueError(f'{stem}: skipped or silent action')
        states = [node['s'] for node in path]
        if events is None:
            edges = publication(stem, rows, states)
            fields = PROXY_FIELDS
            source = 'test/e2e/proxy_gc_test.go sample: verified bytes, pending checksum, POST log, SQLite counts, refusal outputs and process checks at publication and retry barriers.'
        else:
            original = 'monitor'+stem[-1]
            checked_run(dest, original, 'Trace', CFG, 'Missing')
            if path != connected(dest, original, 'Trace', 'Match'):
                raise ValueError(f'{stem}: storage and scheduled wire paths disagree')
            edges = outbox(stem, rows, events, states)
            fields = MONITOR_FIELDS
            source = 'test/e2e/monitor_model_test.go monitorStorage: SQLite read transaction after each reply before the next command, including ordered webhook bodies, lease and settlement receipt.'
        wrapper = (dest/f'{stem}.tla').read_text()
        for key, bad in controls(stem, rows, events, changes):
            log = checked_run(dest, key, module, CFG, None)
            if (results[key].get('exhausted') is not True or '0 states left on queue' not in log
                    or (dest/f'{key}.tla').read_text() != wrapper.replace(data, bad)):
                raise ValueError(f'{key}: wrong storage negative control')
        for index, action in edges:
            reading = readings.setdefault(action, dict(status='covered', traces=[], fields=fields, source=source))
            reading['traces'].append(f'{stem}.json[{index}]')
    return readings
