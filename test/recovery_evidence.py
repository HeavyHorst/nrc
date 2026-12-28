"""Action-local SQLite, browser and storage observations, independent of final Obs."""
import hashlib
import json

from model_hunts import bfs

CFG = 'INIT Start\nNEXT Step\nINVARIANT Missing\n'
LOOKUP = ('Lookup', 'hit id', 'sqlite3_step receipt result or asset sequence floor after allocation on the miss connection')
ASSET = [
    LOOKUP,
    ('Commit', 'rows history receipts', 'SQLite read while the writer is stopped after COMMIT, before SIGKILL'),
    ('Kill', 'recovered prior history', 'reopened shard before retry, after SIGKILL and a lost reply'),
    LOOKUP,
    ('Commit', 'rows history receipts', None),  # read after reply, not a second commit probe
    ('Receive', 'hit id', 'decoded correlated creation or replay reply and entity ID'),
]
COUNTS = 'op tasks assets edges history receipts'
RECOVER = ('Recover', COUNTS, 'sent opcode and reopened SQLite counts after lost COMMIT reply, before retry')
RETRY = ('Retry', COUNTS+' result', 'decoded retry result IDs and SQLite counts before the next write')
WRITES = [RECOVER, RETRY, RETRY] + [RECOVER, RETRY]*8 + [RETRY]
ORIGINAL = [
    ('FirstCreate', 'created files attachments edges pending', 'receipt, rows and journal with first create ACK held'),
    ('FirstLink', 'linked edges files pending', 'receipt, rows and journal with first link ACK held'),
]
REFUSAL = 'confirming HEAD status, journal, frame count and active path at refusal'
HEAD = ('TabHead', 'heads blob', 'per-tab confirming HEAD 200 for the saved blob at fetch resolution before WebSocket.send')
SEND = ('Send', 'sent pending', 'per-tab wrapped create with matching operation ID and unchanged journal at WebSocket.send')
CREATE = ('Create', 'replies created files attachments', 'correlated per-tab create reply matched to SQLite before releasing the next RPC')
RECONCILE = ('Reconcile', 'linking pending edges', 'per-tab wrapped edge and journal at WebSocket.send with no edge yet in SQLite')
LINK = ('Link', 'done linked edges pending', 'per-tab edge reply matched to SQLite and journal after dialog cleanup')
STORAGE = [
    ('Kill', 'files edges attachments pending', 'flushed Chromium slot and stopped shard before collection'),
    ('Sweep', 'blob quarantine attachments', 'active and quarantine paths and SQLite after offline GC'),
    ('Restart', 'blob quarantine pending', 'paths and reopened profile before the first RESUME'),
    ('MissingHead', 'missing pending creates blob', REFUSAL),
    ('LoseRename', 'blob files', 'active content and SQLite after killing CLI and proxy at rename'),
    ('FileRefusal', 'fileFail pending creates blob', REFUSAL),
    ('DirRefusal', 'dirFail pending creates blob', REFUSAL),
    HEAD, SEND, HEAD, SEND,
    ('CLI', 'cli files attachments', 'independent CLI receipt and attachment rows after CLI exit with both sends held'),
    CREATE, RECONCILE, CREATE, RECONCILE, LINK, LINK,
    ('Download', 'download pending', 'GET body equality and shared journal after both tabs closed the dialog'),
    ('RemoveActive', 'blob quarantine', 'path checks after active unlink, before offline restore'),
    ('Restore', 'blob restored attachments', 'restored content, collector result and live references before restart'),
]
TABS = {'heads', 'sent', 'replies', 'linking', 'done'}


def cases(name):
    if name == 'asset_recovery':
        yield 'MC', 'traces/steps.json', ASSET, {'floor': (0, 1), 'atomic': (1, 2), 'hit': (3, 0)}
        yield 'Writes', 'traces/writes.json', WRITES, {'history': (0, 4), 'late': (19, 6)}
    elif name == 'browser_storage':
        yield 'BrowserStorage', 'original.json', ORIGINAL, {'edge': (1, 1)}
        yield 'BrowserStorage', 'steps.json', STORAGE, {'sweep': (1, 1), 'head': (7, 0), 'early': (13, 1), 'restore': (20, 0)}
    else:
        raise ValueError(name)


def project(plan, raw):
    rows = []
    for (action, fields, _), sample in zip(plan, raw, strict=True):
        if not isinstance(sample, list) or len(sample) < len(fields.split()) or any(type(n) is not int or n < 0 for n in sample):
            raise ValueError(f'invalid {action} reading')
        row = sample.copy()
        if action == 'Retry':
            row[6:] = [row[6:]]
        if fields.split()[0] in TABS:
            if row[0] not in (1, 2):
                raise ValueError('unknown tab')
            if action in ('TabHead', 'Send', 'Reconcile'):
                if row.pop(1) != {'TabHead': 200, 'Send': 30, 'Reconcile': 40}[action]:
                    raise ValueError('wrong HEAD or gated frame')
            # Only the sampled schedule releases tab 1 before tab 2 for both writes.
            if action in ('Create', 'Link') and row.pop() != row[0]-1:
                raise ValueError(f'wrong {action} replay flag')
        if action in ('MissingHead', 'FileRefusal', 'DirRefusal'):
            row[0] = int(row[0] == (404 if action == 'MissingHead' else 500))
        if len(row) != len(fields.split()):
            raise ValueError(f'incomplete {action} reading')
        rows.append(row)
    return rows


def wrapper(model, plan, rows):
    # Each branch uses the named production model action, not a free choice
    # of Next matching a possibly unchanged projection. The tab number is
    # measured at the RPC boundary, not chosen by TLC.
    guards = []
    for i, ((action, fields, _), row) in enumerate(zip(plan, rows, strict=True)):
        terms = [f'i = {i}', action]
        for key, value in zip(fields.split(), row, strict=True):
            if key in TABS:
                terms[1] += f'({value})'
            elif key == 'result':
                terms.append("s'.result = <<"+','.join(map(str, value))+'>>')
            elif model == 'Writes' and key == 'receipts':
                terms.append(f"Len(s'.receipts) = {value}")
            else:
                terms.append(f"s'.{key} = {value}")
        guards.append('('+' /\\ '.join(terms)+')')
    body = '\n              \\/ '.join(guards)
    keyed = ' /\\ s.keyed' if model == 'MC' else ''
    return rf'''---- MODULE RecoverySteps ----
EXTENDS {model}
VARIABLE i
Start == Init /\ i = 0{keyed}
Step == /\ i' \in {{i,i+1}}
        /\ IF i' = i THEN UNCHANGED s ELSE
              \/ {body}
Missing == i # {len(rows)}
====
'''


def runs(name, dest):
    for model, path, plan, faults in cases(name):
        raw = (dest/path).read_bytes()
        rows = project(plan, json.loads(raw))
        stem = 'local_'+(dest/path).stem
        digest = hashlib.sha256(raw).hexdigest()
        yield stem, wrapper(model, plan, rows), digest, (model, path, plan, rows)
        if plan == STORAGE:
            # Move the first send ahead of its response without changing either observation.
            order = list(zip(plan, rows, strict=True))
            i = plan.index(HEAD)
            order[i:i+2] = reversed(order[i:i+2])
            yield stem+'_send_before_head', wrapper(model, *zip(*order)), digest, None
        for label, (i, j) in faults.items():
            bad = [row.copy() for row in rows]
            if isinstance(bad[i][j], list):
                bad[i][j] = [bad[i][j][0] ^ 1]
            elif plan[i] == HEAD:
                bad[i][j] = 3-bad[i][j]  # both confirmations now belong to the same tab
            else:
                bad[i][j] ^= 1
            yield stem+'_'+label, wrapper(model, plan, bad), digest, None


def match(name, runner, spec, dest):
    result = {}
    module = spec/'RecoverySteps.tla'
    for stem, text, digest, baseline in runs(name, dest):
        module.write_text(text)
        (dest/(stem+'.tla')).write_text(text)
        result[stem] = dict(bfs(runner, module, CFG, dest, stem, 'Missing' if baseline else None), sha256=digest)
    return result


def witness_states(model, plan):
    # Independent frame conditions for the specific schedules sampled here.
    # Only the raw readings below earn credit, not these model-only fields.
    if model == 'MC':
        s = dict(phase='lookup', keyed=True, crashes=0, rows=0, receipts=0, history=0,
                 id=0, hit=0, recovered=0, prior=0)
        yield s
        for action, _, _ in plan:
            if action == 'Lookup':
                s = dict(s, phase='pending', hit=s['receipts'], id=s['receipts'] or s['rows']+1)
            elif action == 'Commit':
                s = dict(s, phase='committed', rows=s['id'], history=s['history']+1-s['hit'], receipts=s['id'])
            elif action == 'Kill':
                s = dict(s, phase='lookup', crashes=1, recovered=s['rows'], prior=s['receipts'], id=0, hit=0)
            else:
                s = dict(s, phase='done')
            yield s
    elif model == 'Writes':
        ops = [27, 30, 40, 41, 31, 32, 21, 23, 22]
        s = dict(tasks=0, assets=0, edges=0, history=0, receipts=[], op=0, result=[])
        yield s
        for i, (action, _, _) in enumerate(plan):
            if action == 'Recover':
                op = ops[len(s['receipts'])]
                ids = [1, 2, 1, 1] if op == 27 else [2]
                s = dict(s, op=op, result=[], receipts=s['receipts']+[ids],
                         tasks=s['tasks']+2*(op == 27)-(op == 22),
                         assets=s['assets']+(op in (27, 30))-(op == 32),
                         edges=s['edges']+(op in (27, 40))-(op == 41),
                         history=s['history']+(4 if op == 27 else 1))
            else:
                # The late retry targets the deleted comment, not the last receipt.
                index = 1 if i == len(plan)-1 else -1
                s = dict(s, op=30 if index == 1 else s['op'], result=s['receipts'][index])
            yield s
    elif model == 'BrowserStorage':
        s = dict(pc=0, cut=0, peer=0, snapshot=[], pending=1, blob=1, quarantine=0, synced=True,
                 missing=0, fileFail=0, dirFail=0, creates=0, links=0, created=0, linked=0,
                 files=0, edges=0, attachments=0, cli=0, beforeCreate=0, beforeLink=0,
                 heads=[], sent=[], replies=[], linking=[], done=[], download=0, restored=0)
        yield s
        # The original prefix stops at the withheld link ACK. The longer
        # witness starts before create, with the CLI ahead of both releases.
        updates = {
            'FirstCreate': dict(creates=1, created=1, files=1, attachments=1),
            'FirstLink': dict(links=1, linked=1, edges=1),
            'Kill': dict(pc=1, cut=1, snapshot=[0, 0, 1]),
            'Sweep': dict(pc=2, blob=0, quarantine=1, synced=False),
            'Restart': dict(pc=3, snapshot=[0, 0, 1, 0, 1]),
            'MissingHead': dict(missing=1), 'LoseRename': dict(pc=4, blob=1),
            'FileRefusal': dict(fileFail=1), 'DirRefusal': dict(pc=5, dirFail=1),
            'TabHead': dict(synced=True), 'Send': {},
            'CLI': dict(cli=1, peer=1, files=1, attachments=1),
            'Create': dict(created=1, beforeCreate=1, files=2, attachments=2), 'Reconcile': {},
            'Link': dict(linked=1, edges=1, beforeLink=1, pending=0),
            'Download': dict(pc=6, download=1), 'RemoveActive': dict(pc=7, blob=0, synced=False),
            'Restore': dict(pc=8, blob=1, restored=1, synced=True),
        }
        for action, fields, _ in plan:
            s = dict(s, **updates[action])
            key = fields.split()[0]
            if key in TABS:
                # Each pair of gates is visited in tab order in the sampled run.
                s[key] = s[key]+[len(s[key])+1]
                s['creates'], s['links'] = len(s['sent']), len(s['linking'])
            yield s
    else:
        raise ValueError(model)


def readings(name, child, dest):
    from real_coverage import checked_control, checked_run, connected
    result = {}
    for stem, text, digest, baseline in runs(name, dest):
        block = child['recovery_evidence'][stem]
        if block['sha256'] != digest:
            raise ValueError(f'{stem}: changed samples')
        if not baseline:
            stats = {k: v for k, v in block.items() if k != 'sha256'}
            checked_control(dest, stem, 'RecoverySteps', CFG, text, stats)
            continue
        if (dest/(stem+'.tla')).read_text() != text:
            raise ValueError(f'{stem}: changed samples or matcher')
        checked_run(dest, stem, 'RecoverySteps', CFG, 'Missing')
        model, path, plan, rows = baseline
        states = connected(dest, stem, 'RecoverySteps', 'Step')
        if block.get('invariant') != 'Missing' or block.get('witness_steps') != len(plan) or len(states) != len(plan)+1:
            raise ValueError(f'{stem}: incomplete witness')
        for i, expected in enumerate(witness_states(model, plan)):
            # JSON comparison also distinguishes booleans from numeric IDs,
            # including those nested inside receipt lists and tab sets.
            if json.dumps(states[i], sort_keys=True) != json.dumps(dict(i=i, s=expected), sort_keys=True):
                raise ValueError(f'{stem}: wrong {model} witness state {i}')
        for i, ((action, fields, source), row) in enumerate(zip(plan, rows, strict=True)):
            before, after = states[i]['s'], states[i+1]['s']
            for key, value in zip(fields.split(), row, strict=True):
                actual = after[key]
                if key in TABS:
                    if value in before[key] or set(actual) != set(before[key]) | {value}:
                        raise ValueError(f'{stem}: wrong tab at {action}')
                    continue
                if model == 'Writes' and key == 'receipts':
                    actual = len(actual)
                if actual != value or type(actual) != type(value):
                    raise ValueError(f'{stem}: wrong {key} after {action}')
            if source:
                entry = result.setdefault(model+'.'+action, dict(status='covered', fields=fields.split(), source=source, traces=[]))
                entry['traces'].append(f'{path}[{i}]')
    return result
