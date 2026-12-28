"""Bind live storage reads to individual ProxyGC and Monitor transitions."""
import json

from model_hunts import bfs
from run_browser_recovery import vector


CFG = 'INIT Start\nNEXT Step\nINVARIANT Missing\n'
PROXY = ('Stage Rename Grant Checkpoint Commit Observe RefuseServer RefuseProxy Sweep '
         'Resume MissingSource Republish Retry Shutdown FinalSweep').split()
PROXY_PC = [1, 1, 1, 2, 3, 4, 4, 4, 5, 6, 6, 6, 7, 7, 8]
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
    if name == 'proxy_gc':
        from run_proxy_gc_model import histories, projections
        for family in histories(output):
            for key, module, text, edges in projections(*family):
                trace = spec/f'{module}.tla'
                trace.write_text(text)
                (output/f'{key}.tla').write_text(text)
                results[key] = bfs(runner, trace, CFG, output, key, 'Missing' if edges else None)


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


PROBES = {
    'DurableUpload': {
        'BeginUpload': ('directory names', 'durable_upload.py visible: checked blob and grant bytes before starting the handler'),
        'Retry': ('directory names', 'durable_upload.py visible: rechecked both paths in the same directory before the retry'),
        'Success': ('syscall target result', 'durable_upload.py observation: successful write, fsync or rename return on the checked path'),
        'Fail': ('syscall target errno', 'durable_upload.py observation: failed syscall on the checked path with injected errno or EFBIG'),
        'Reply': ('names status fileID', 'durable_upload.py observation: recorded HTTP status and file ID, checked against stdout and post-request bytes'),
    },
    'GCCrashes': {
        'Prepare': ('active q temp', 'gc_crashes.py observe: byte-checked active, batch and restore staging at each SIGSTOP'),
        'Stop': ('active q temp', 'gc_crashes.py observe: separate snapshot after SIGKILL'),
        'Retry': ('blocked active q temp', 'gc_crashes.py history: retry exit and bytes after young or expired sweep'),
        'Repeat': ('again active q temp', 'gc_crashes.py history: third collector exit and unchanged file inventory'),
    },
    'Staging': {
        'Recover': ('src q', 'verified initial staging names and bytes'),
        'PreviewStep': ('src q', 'unchanged byte masks after dry run'),
        'Partial': ('src q', 'byte masks while stopped at the first rename'),
        'Stop': ('src q', 'reread both masks after killing the collector'),
        'Sweep': ('src q', 'bytes and retained first name after restarted collector'),
        'Purge': ('src q', 'verified absence after expiry sweep'),
        'Repeat': ('src q', 'reread both paths after a second expiry sweep'),
    },
    'StorageRetry': {
        'Rename': ('temps blob syncCalls', 'blob bytes and returned root Sync'),
        'Grant': ('grant syncCalls', 'workspace marker bytes and grant/parent Sync returns'),
        'Publish': ('posts blob grant confirmed staged syncCalls', 'publication Sync returns, journal checksum and pre-COMMIT writer receipt query'),
        'LoseRename': ('posts blob syncCalls', 'replacement temp file Sync only; visible bytes before directory Sync'),
        'Refuse': ('syncCalls refusals confirmed posts receipts', 'injected file or directory EIO, failed HEAD, unchanged checkpoint and SQLite counts'),
        'Confirm': ('syncCalls staged confirmed blob', 'successful HEAD file and root Sync returns and pre-COMMIT writer receipt query'),
        'Commit': ('receipts attachments', 'WAL copy after COMMIT before reply'),
        'KillServer': ('lockRefusals server receipts', 'GC storage refusal and WAL copy after server exit'),
        'KillProxy': ('lockRefusals proxy', 'GC attachment lock refusal and proxy exit'),
        'Sweep': ('blob quarantine receipts', 'verified active and quarantined bytes and WAL after offline GC'),
        'Restart': ('confirmed posts receipts quarantine blob server proxy', 'restart checks, pending journal and live file inventory'),
        'MissingSource': ('blocked confirmed posts receipts', 'missing source error with unchanged journal and no new POST or receipt'),
        'Restore': ('posts blob syncCalls', 'file and parent Sync returns and verified bytes before resubmission'),
        'Finish': ('replay pending receipts attachments', 'CLI replay flag, journal removal and matching SQLite effects'),
    },
    'ProxyGC': {
        'Stage': ('temps pending posts', 'verified temp bytes, pending checksums and POST log'),
        'Rename': ('temps blob', 'verified temp removal and visible blob bytes'),
        'Grant': ('grant', 'exact workspace marker bytes at publisher barrier'),
        'RaceCommit': ('receiptMask pendingMask attachments', 'individual SQLite operation IDs and remaining writer journals at each CLI exit'),
        'Checkpoint': ('pending confirmed', 'pending checksum and confirmed upload before submission'),
        'Commit': ('receipts attachments', 'WAL copy after COMMIT before reply'),
        'Observe': ('temps blob grant pending', 'reread publication and journal after interrupted or completed writers'),
        'RefuseServer': ('lockRefusals server', 'GC storage refusal and server exit'),
        'RefuseProxy': ('lockRefusals proxy', 'GC attachment lock refusal and proxy exit'),
        'Sweep': ('blob quarantine receipts', 'verified active and quarantine bytes and WAL after GC'),
        'Resume': ('server proxy blob quarantine receipts', 'live processes, verified file bytes and SQLite receipt count'),
        'MissingSource': ('blocked pending confirmed posts', 'missing source refusal and unchanged journal and POST count'),
        'Republish': ('posts blob grant confirmed', 'replacement bytes and checkpoint before resubmission'),
        'Retry': ('replay receipts attachments pending', 'CLI replay flag, SQLite effects and journal removal'),
        'Shutdown': ('server proxy', 'both processes exited'),
        'FinalSweep': ('blob grant receipts attachments', 'verified publication and WAL copy after offline sweep'),
    },
}


def proxy_sample(readings, action, trace):
    family, operator = action.split('.')
    fields, source = PROBES[family][operator]
    if family in ('Staging','StorageRetry','ProxyGC'):
        source = 'test/e2e/proxy_gc_test.go '+('observe' if family == 'Staging' else 'sample')+': '+source
    if 'syncCalls' in fields:
        source += '; proxy_test.go.in measuredSync, ordered returns in column 15 (zero-based)'
    item = readings.setdefault(action, dict(status='covered', traces=[], fields=fields.split(), source=source))
    item['traces'].append(trace)


def proxy_readings(dest, results, readings, family, initial, histories, changes):
    from real_coverage import checked_control, checked_run, connected, EXCLUDED
    from run_proxy_gc_model import projections
    for key, module, text, edges in projections(family, initial, histories, changes):
        if edges is None:
            checked_control(dest, key, module, CFG, text, results[key])
            continue
        checked_run(dest, key, module, CFG, 'Missing')
        path = connected(dest, key, module, 'Step')
        expected = [dict(cursor=0, s=initial)]+[dict(cursor=i, s=s) for i,(_,s,_) in enumerate(edges,1)]
        if ((dest/f'{key}.tla').read_text() != text or results[key] != dict(invariant='Missing', witness_steps=len(edges))
                or json.dumps(path,sort_keys=True) != json.dumps(expected,sort_keys=True)):
            raise ValueError(f'{key}: wrong wrapper or incomplete storage witness')
        for operator, _, trace in edges:
            action = family+'.'+operator.split('(')[0]
            if not operator or action in EXCLUDED:
                continue
            proxy_sample(readings, action, trace)


def proven(name, child, dest):
    from real_coverage import application_path, checked_run, checked_control, connected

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
            from run_proxy_gc_model import PROXY_INITIAL
            if states[0] != PROXY_INITIAL:
                raise ValueError(f'{stem}: changed initial publication')
            for row, state in zip(rows, states[1:], strict=True):
                if (state.keys() != PROXY_INITIAL.keys() or state['temps'] != [1]*row[1]
                        or state['receipts'] != [1]*row[7] or state['pending'] != [1]*row[4]
                        or state['confirmed'] != int(row[0] >= 4)):
                    raise ValueError(f'{stem}: wrong publication identities or confirmation')
            edges = publication(stem, rows, states)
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
            checked_control(dest, key, module, CFG, wrapper.replace(data, bad), results[key])
        for index, action in edges:
            if events is None:
                proxy_sample(readings, action, f'{stem}.json[{index}]')
                continue
            reading = readings.setdefault(action, dict(status='covered', traces=[], fields=fields, source=source))
            reading['traces'].append(f'{stem}.json[{index}]')
    if name == 'proxy_gc':
        from run_proxy_gc_model import histories
        for family in histories(dest):
            proxy_readings(dest, results, readings, *family)
    return readings
