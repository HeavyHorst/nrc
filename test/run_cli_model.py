"""Action-local CLI witnesses. Expected deltas check every TLC field, including
unobserved model bookkeeping. Only explicit samples contribute action credit.
"""
import hashlib
import json
import re

from model_hunts import bfs

CFG = 'INIT Start\nNEXT Step\nINVARIANT Missing\n'
FAMILIES = ('Recovery', 'Assets', 'Tickets', 'MultiFile', 'Retries', 'Combined')
SWEEP = ('Offline attachment_gc_sweep moved the confirmed bytes from active storage into a complete '
         'single-file batch; the unlocked journal and SQLite rows stayed unchanged without a receipt.')


def literal(value):
    if type(value) is bool:
        return str(value).upper()
    if isinstance(value, list):
        return '{'+','.join(map(str, value))+'}'
    if type(value) is not int:
        raise ValueError('invalid CLI observation')
    return str(value)


class Path:
    def __init__(self, family, dest):
        self.family, self.dest = family, dest
        self.module = 'Cli'+family+'Trace'
        self.edges, self.states, self.credit, self.digests = [], [], {}, {}
        self.remaining = []

    def start(self, filename, **initial):
        if self.remaining:
            raise ValueError(f'extra samples in {self.file}')
        self.file = filename+'.json'
        raw = (self.dest/self.file).read_bytes()
        self.digests[self.file] = hashlib.sha256(raw).hexdigest()
        self.remaining = list(enumerate(json.loads(raw)))
        if self.states:
            self.edges.append(("s'=Initial", {}))
        self.states.append(initial)

    def take(self, event):
        if not self.remaining:
            raise ValueError(f'{self.file}: missing {event}')
        i, (name, *values) = self.remaining.pop(0)
        if name != event or any(type(v) is not int or v < 0 for v in values):
            raise ValueError(f'{self.file}[{i}]: expected {event}')
        self.ref = f'{self.file}[{i}]'
        return values

    def sweep(self):
        # Validate both complete filesystem inventories independently of the
        # model flags, including the exact operation and confirmed content.
        task = self.family == 'Recovery'
        operation = '0123456789abcdef'*2 if task else f'{210:032x}'
        body = b'\0CLI recovery\xff' if task else ('File '+operation).encode()
        file = 'att_'+hashlib.sha256(body).hexdigest()[:32]
        batch = '.quarantine/batch-1800000000000000000/'
        manifest = f'nrc-attachment-quarantine-v1\ncreated_unix_ns=1800000000000000000\n{file}\t{len(body)}\n'
        if not self.remaining or not self.remaining[0][1]:
            raise ValueError('missing GC sample')
        pair = self.remaining[0][1].pop()
        if not isinstance(pair, list) or len(pair) != 2 or not all(isinstance(s, dict) for s in pair):
            raise ValueError('missing GC inventories')
        before, after = pair
        same = dict(operation=operation, confirmed=file)
        for key in ('journal', 'database'):
            digest = before.get(key)
            if not isinstance(digest, str) or not re.fullmatch('[0-9a-f]{64}', digest):
                raise ValueError('bad GC digest')
            same[key] = digest
        if (before != {**same, file: body.hex()} or after != {**same, batch+file: body.hex(),
                batch+'manifest.v1': manifest.encode().hex(), batch+'complete': b'ok\n'.hex()}):
            raise ValueError('wrong GC movement or changed checkpoint/database')
        return dict(blob=int(file in after) if task else file in after, removed=int(batch+file in after))

    def step(self, op, sample=None, source=None, **delta):
        self.states.append(dict(self.states[-1], **delta))
        self.edges.append((op, sample or {}))
        if source:
            key = self.family+'.'+op.split('(')[0]
            entry = self.credit.setdefault(key, dict(status='covered', fields=list(sample), source=source, traces=[]))
            entry['fields'] = [field for field in entry['fields'] if field in sample]
            entry['traces'].append(self.ref)

    def wrapper(self, fault=None):
        cases = []
        for i, (op, sample) in enumerate(self.edges):
            guard = f'i={i} -> {op}'
            for field, value in sample.items():
                if fault == (i, field):
                    value = not value if type(value) is bool else value ^ 1
                guard += rf" /\ s'.{field}={literal(value)}"
            cases.append(guard)
        body = '\n           [] '.join(cases)
        return rf'''---- MODULE {self.module} ----
EXTENDS {self.family}
VARIABLE i
Start == Init /\ i=0
Match == CASE {body}
           [] OTHER -> FALSE
Step == (Match /\ i'=i+1) \/ UNCHANGED <<s,i>>
Missing == i#{len(self.edges)}
====
'''

    def runs(self):
        if self.remaining:
            raise ValueError(f'extra samples in {self.file}')
        refs = [ref for entry in self.credit.values() for ref in entry['traces']]
        if len(refs) != len(set(refs)):
            raise ValueError(f'{self.family}: reused a CLI reading for multiple actions')
        stem = 'journal_'+self.family
        yield stem, self.wrapper(), 'Missing'
        for field in self.controls:
            index = next(i for i, (_, sample) in enumerate(self.edges) if sample.get(field))
            yield stem+'_'+field, self.wrapper((index, field)), None
        for index, (op, sample) in enumerate(self.edges):
            if op in ('Quarantine', 'Remove'):
                for field in ('blob', 'removed'):
                    yield stem+'_'+op+'_'+field, self.wrapper((index, field)), None

    def verify(self, states):
        expected = [dict(i=i, s=s) for i, s in enumerate(self.states)]
        # JSON equality preserves bool/int distinctions, unlike Python ==.
        if json.dumps(states, sort_keys=True) != json.dumps(expected, sort_keys=True):
            raise ValueError(f'{self.family}: different or incomplete CLI replay')
        for i, (op, sample) in enumerate(self.edges, 1):
            observed = {key: states[i]['s'][key] for key in sample}
            if json.dumps(observed, sort_keys=True) != json.dumps(sample, sort_keys=True):
                raise ValueError(f'{self.family}: observations disagree with {op} at {i}')


def recovery(p):
    initial = dict(pc=1, cut=0, peer=0, posts=0, checkpoint=0, pending=1, live=1, rev=1,
                   files=0, receipts=0, removed=0, blob=0, before=0, writes=0, result=0, foreign=0, wrongScope=False)
    p.start('journal', **initial)
    revisions = sorted({row[3] for _, row in p.remaining})

    def disk(event):
        pending, saved, rev, live, files, receipts, *extra = p.take(event)
        if not rev or (extra and event not in ('storeUpload', 'refused')) or (not pending and saved):
            raise ValueError('bad task journal')
        row = dict(pending=pending, rev=revisions.index(rev)+1, live=live, files=files, receipts=receipts)
        if pending:
            row.update(checkpoint=saved)
        if event == 'refused':
            if extra != [1, 0]:
                raise ValueError('expected one foreign handshake without a write attempt')
            row.update(foreign=extra[0])
        if event == 'storeUpload':
            posts, size = extra
            if size != len(b'\0CLI recovery\xff'):
                raise ValueError('bad HTTP body')
            row.update(posts=posts, blob=int(size > 0))
        return row

    p.step('Publish', disk('storeUpload'), 'Proxy storeUpload grant and blob readback before HTTP delivery.', pc=2, posts=1, blob=1)
    p.step('Checkpoint', disk('request'), 'Checksummed upload checkpoint at first guarded frame.', pc=3, checkpoint=1)
    p.step('Forward', pc=4)
    # No barrier between the original commit and TaskUpdated. Only Reply
    # consumes heldAck; Execute is sampled on the distinct replay path below.
    p.step('Execute', pc=5, receipts=1, writes=1, files=1, rev=2, result=1)
    p.step('Reply', disk('heldAck'), 'TaskUpdated held before delivery with pending journal and committed receipt.', pc=6)
    p.step('Crash', disk('killed'), 'Journal and SQLite after CLI SIGKILL.', pc=7, cut=6, before=1, result=0)
    p.step('Peer(1)', disk('edited'), 'Task revision and attachment at peer edit ACK.', peer=1, rev=3)
    p.step('Resume(FALSE)', disk('head'), 'Retry holds journal flock during confirmed upload HEAD.', pc=3)
    p.step('Forward', disk('wire'), 'Byte-identical guarded retry at WebSocket proxy before forwarding.', pc=4)
    p.step('Execute', dict(disk('ack'), result=2), 'Decoded task operation replay and unchanged SQLite state before delivery.', pc=6, result=2)
    p.step('Finish', disk('returned'), 'Pending path and receipt after confirmed retry exit.', pc=8, pending=0)
    p.start('offline', **initial)
    revisions = sorted({row[3] for _, row in p.remaining})
    p.step('Publish', pc=2, posts=1, blob=1)
    p.step('Checkpoint', pc=3, checkpoint=1)
    p.step('Crash', disk('crash'), pc=7, cut=3)
    p.step('Discard', disk('discard'), 'Explicit discard of the crashed journal in an isolated home before retry.', pc=9, pending=0)
    p.start('quarantine', **initial)
    revisions = sorted({row[3] for _, row in p.remaining})
    p.step('Publish', pc=2, posts=1, blob=1)
    p.step('Checkpoint', pc=3, checkpoint=1)
    crash = disk('crash')
    p.step('Crash', crash, pc=7, cut=3)
    refused = disk('refused')
    if refused != dict(crash, foreign=1):
        raise ValueError('scope refusal changed the journal or task')
    p.step('Resume(TRUE)', refused, foreign=1)
    moved = p.sweep()
    after = disk('quarantine')
    if crash != after or after != dict(pending=1, checkpoint=1, rev=1, live=1, files=0, receipts=0):
        raise ValueError('offline journal changed')
    p.step('Quarantine', dict(after, **moved), SWEEP, removed=1, blob=0)
    p.controls = ('checkpoint', 'receipts', 'rev', 'pending', 'result', 'foreign')


def records(p):
    ticket = p.family == 'Tickets'
    p.start(p.family+'Steps', pc=0, kind=0, cut=0, peer=0, live=0, child=0, before=0,
            receipts=0, writes=0, result=0, pending=1)
    last = 0

    def read(event, locked):
        nonlocal last
        pending, saved, lock, receipts, children, rev = p.take(event)
        if saved or lock != locked or not rev or (event == 'edited' and rev <= last) or rev < last:
            raise ValueError('wrong record lock or revision')
        last = rev
        return dict(pending=pending, receipts=receipts, child=children)

    execute = 'Execute(Refusal,s.kind#1)' if ticket else 'Execute(Refusal,s.kind=3)'
    p.step('Prepare(2,TRUE)', read('wire', 1), 'Guarded frame and checksummed operation under flock before forwarding.', pc=1, kind=2, live=1)
    p.step(execute, dict(read('fresh', 1), result=1), 'Operation-specific SQLite receipt and child delta at held fresh and replay ACKs.',
           pc=2, result=1, receipts=1, writes=1, child=int(ticket))
    p.step('Lose', read('lost', 0), pc=3, cut=2, before=1)
    p.step('Peer(1)', dict(read('edited', 0), peer=1), 'Peer edit ACK, changed revision and verified target payload.', peer=1)
    p.step('Retry', read('wire', 1), 'Identical retry frame with the original pending ID under flock.', pc=4)
    p.step(execute, dict(read('replay', 1), result=2), 'Decoded replay at held receipt.', pc=2, result=2)
    p.step('Finish', read('exit', 0), 'Journal removal, unlocked home and operation receipt at retry exit.', pc=8, pending=0)
    p.controls = ('pending', 'receipts')


def multifile(p):
    def read(event, locked):
        pending, saved, lock, a, b, mask, receipts, files = p.take(event)
        if lock != locked or mask > 3 or not pending and saved:
            raise ValueError('wrong multi-file journal')
        row = dict(pending=pending, a=a, b=b, blobs=[i+1 for i in range(2) if mask & (1 << i)], receipts=receipts, files=files)
        if pending:
            row.update(saved=saved)
        return row

    for fault in (1, 2):
        p.start(f'MultiFile{fault}Steps', pc=1, cut=0, fault=0, saved=0, atLoss=0, a=0, b=0,
                blobs=[], blocked=0, receipts=0, files=0, pending=1)
        p.step('SaveA', read('storeUpload', 1), 'First proxy storeUpload and verified blob before HTTP delivery.', pc=2, a=1, blobs=[1])
        p.step('Checkpoint', read('blocked', 1), 'Confirmed prefix under flock at next POST and at create frame.', pc=3, saved=1)
        p.step('Kill', read('killed', 0), 'SIGKILL released flock with the first checkpoint intact.', pc=6, cut=3, atLoss=1)
        if fault == 1:
            p.step('Fault(1)', read('changed', 0), pc=7, fault=1)
            p.step('Refuse', dict(read('refused', 0), blocked=1), 'Source digest refusal with no further POST, write or receipt.', blocked=1)
        else:
            p.step('Fault(2)', read('removed', 0), pc=7, fault=2, blobs=[])
            if read('postfirst.bin', 1) != dict(pending=1, saved=1, a=1, b=0, blobs=[], receipts=0, files=0):
                raise ValueError('wrong restore prefix')
            p.step('Restore', read('savedfirst.bin', 1), 'CLI republishes missing first content under lock without advancing checkpoint.', a=2, blobs=[1])
        p.step('Resume', read('postsecond.bin', 1), 'Verified second multipart body with exactly one confirmed upload.', pc=3)
        p.step('SaveB', read('savedsecond.bin', 1), 'Second proxy storeUpload and both blobs before HTTP delivery.', pc=4, b=1, blobs=[1, 2])
        p.step('Checkpoint', read('wire', 1), 'Both files confirmed before task create.', pc=5, saved=2)
        ack = read('ack', 1)
        held = p.ref
        exit_row = read('exit', 0)
        if ack.pop('pending') != 1 or ack.pop('saved') != 2 or dict(ack, pending=0) != exit_row:
            raise ValueError('task ACK not followed by cleanup')
        p.step('Commit', exit_row, 'SQLite receipt and both attachments at held create ACK, then journal unlink.', pc=8, receipts=1, files=2, pending=0)
        p.credit['MultiFile.Commit']['traces'].insert(-1, held)
    p.controls = ('saved', 'files')


def retries(p):
    combined = p.family == 'Combined'

    def read(event, locked):
        pending, saved, lock, posts, active, busy, *db = p.take(event)
        if (lock != locked or active not in (0, 1) or pending != int(not event.startswith('exit'))
                or (not pending and saved) or (combined and active != 1)):
            raise ValueError(f'bad {event} journal or lock')
        row = dict(posts=posts, busy=busy)
        if pending:
            row.update(saved=saved)
        if event == 'serverKilled':
            if db:
                raise ValueError('premature reopen')
        else:
            receipt, files = db
            if files != receipt:
                raise ValueError('split File commit')
            row.update(receipt=receipt)
        if not combined:
            row.update(blob=bool(active), pending=[0] if pending else [])
            if event in ('owner', 'submit0', 'probe', 'fresh', 'replay', 'exit0'):
                row.update(owners=[0] if lock else [])
            else:
                row.update(locked=bool(lock))
        return row

    for cut in ((4, 5) if combined else (1, 3)):
        common = dict(pc=0, cut=0, peer=0, busy=0, saved=0, receipt=0, writes=0, snapshots=[],
                      ready=[], replied=[], fresh=0, replay=0, pending=[0])
        if combined:
            p.start(f'Retry{cut}Steps', **common, first=0, posts=1, dead=[], staged=0, cleaned=[])
            for event, lock, posts, saved, busy in [('post', 1, 1, 0, 0), ('cliKilled', 0, 1, 0, 0),
                                                    ('wire', 1, 2, 1, 0), ('busy', 1, 2, 1, 1)]:
                if read(event, lock) != dict(posts=posts, saved=saved, busy=busy, receipt=0):
                    raise ValueError('wrong combined interruption')
            p.step('Interrupt(2)', read('cliKilled', 0), 'Interrupted confirmed retry after competing lock refusal and SIGKILL.',
                   pc=1, first=2, posts=2, saved=1, busy=1)
            begin = read('precommit', 1) if cut == 4 else None
            p.step('Begin', begin, 'Stopped before COMMIT with pending checkpoint and no visible receipt.' if begin else None,
                   pc=2, snapshots=[1, 2], staged=1)
            prior = cut-4
            if prior:
                p.step('Commit', read('committed', 1), 'Post-COMMIT stop with File and receipt visible before ACK.',
                       pc=3, staged=0, receipt=1, writes=1)
            p.step('Kill(0)', read('cliKilled', 0), 'Confirmed SIGKILLs in CLI then server order; flock and checkpoint at each kill.', pc=4, dead=[0], cut=cut)
            p.step('Kill(1)', read('serverKilled', 0), 'Server SIGKILL before SQLite reopen.', dead=[0, 1], staged=0)
            reopened = read('reopened', 0)
            home = p.ref
            if read('copy', 0) != reopened:
                raise ValueError('wrong copied journal')
            p.step('Restart', dict(reopened, pending=[0, 1]), 'Reopened SQLite and checksummed journals in both homes.',
                   pc=5, snapshots=[1, 2, 1, prior, 2], pending=[0, 1])
            p.credit['Combined.Restart']['traces'].insert(-1, home)
            for i in range(2):
                p.step(f'Submit({i})', read(f'submit{i}', 1), 'Client-specific held frame and failed same-home lock contender.',
                       pc=5+i, ready=list(range(i+1)), busy=2+i)
            for i in range(2):
                p.step(f'Apply({i})', read('replay' if prior or i else 'fresh', 1),
                       'Individually released request, decoded held ACK and matching durable receipt.',
                       pc=6+i, replied=list(range(i+1)), receipt=1, writes=1, fresh=1-prior, replay=i+prior)
            for i in range(2):
                p.step(f'Cleanup({i})', read(f'exit{i}', 0), 'Same-home lock refusal then isolated ACK release, unlink and unlocked journal.',
                       pc=7+i, pending=[1] if not i else [], cleaned=list(range(i+1)), busy=4+i)
            continue

        p.start(f'Retry{cut}Steps', **common, posts=0, round=0, second=0, locked=False, blob=False,
                removed=0, owners=[], confirmed=[], checked=[])
        p.step('Acquire', read('post', 1), 'Flock held with pending operation at HTTP body publication.', pc=1, locked=True, posts=1, blob=True)
        killed = 'SIGKILL releases flock without removing the checksummed entry.'
        p.step('Kill', read('cliKilled', 0), killed, pc=0, locked=False, round=1)
        p.step('Acquire', pc=1, locked=True, posts=2)
        p.step('Checkpoint', read('wire', 1), 'Confirmed file under flock at held operation frame.', pc=2, saved=1)
        compete = 'Real competing retry refused by the lock with unchanged journal and traffic.'
        p.step('Compete', read('busy', 1), compete, busy=1)
        p.step('Kill', read('cliKilled', 0), killed, pc=0, locked=False, round=2, cut=2, snapshots=[[1, 0, 2]])
        prior = int(cut == 3)
        if not prior:
            moved = p.sweep()
            after = read('removed', 0)
            if after != dict(posts=2, busy=1, saved=1, receipt=0, blob=moved['blob'], pending=[0], locked=False):
                raise ValueError('unexpected state after File sweep')
            p.step('Remove', dict(after, **moved), SWEEP, removed=1, blob=False)
            p.step('Acquire', read('post', 1), 'Lock during republish.', pc=1, locked=True, posts=3, blob=True)
        else:
            p.step('Acquire', pc=2, locked=True)
            p.step('Forward', read('ack', 1), 'Forwarded retry with File receipt visible at held server ACK.', pc=3, receipt=1, writes=1)
        p.step('Compete', read('busy', 1), compete, busy=2)
        p.step('Kill', read('cliKilled', 0), killed, pc=4, locked=False, round=3, second=cut, snapshots=[[1, 0, 2], [1, prior, 3-prior]])
        p.step('Rendezvous(0)', read('owner', 1), 'Sole retry owner holds flock during confirmed upload HEAD before submission.', pc=5, owners=[0])
        p.step('Submit(0)', read('submit0', 1), 'Identical frame at rendezvous with durable confirmed file.', ready=[0], confirmed=[0])
        p.step('Probe(0)', read('probe', 1), compete, checked=[0], busy=3)
        p.step('Execute(0)', read('replay' if prior else 'fresh', 1), 'Decoded File ACK and operation-specific SQLite receipt before delivery.',
               ready=[], replied=[0], checked=[], receipt=1, writes=1, fresh=1-prior, replay=prior)
        p.step('Probe(0)', read('probe', 1), compete, checked=[0], busy=4)
        p.step('Cleanup(0)', read('exit0', 0), 'Journal unlinked and flock released after held ACK delivery.',
               pc=8, replied=[], pending=[], owners=[])
    p.controls = ('saved', 'busy', 'receipt') if combined else ('locked', 'saved', 'receipt')


def plan(family, dest):
    path = Path(family, dest)
    dict(Recovery=recovery, Assets=records, Tickets=records, MultiFile=multifile, Retries=retries, Combined=retries)[family](path)
    return path


def match(runner, spec, dest):
    result = {}
    for family in FAMILIES:
        path = plan(family, dest)
        block = result[family] = dict(sha256=path.digests)
        module = spec/(path.module+'.tla')
        for stem, source, violation in path.runs():
            module.write_text(source)
            (dest/(stem+'.tla')).write_text(source)
            block[stem] = bfs(runner, module, CFG, dest, stem, violation)
    readings(result, dest)
    return result


def readings(result, dest):
    from real_coverage import checked_control, checked_run, connected
    credit = {}
    for family in FAMILIES:
        path = plan(family, dest)
        block = result[family]
        if block['sha256'] != path.digests:
            raise ValueError(f'{family}: changed CLI traces')
        runs = list(path.runs())
        if block.keys() != {'sha256', *(stem for stem, _, _ in runs)}:
            raise ValueError(f'{family}: changed CLI replay controls')
        for stem, source, violation in runs:
            if violation is None:
                checked_control(dest, stem, path.module, CFG, source, block[stem])
                continue
            checked_run(dest, stem, path.module, CFG, violation)
            if (block[stem] != dict(invariant=violation, witness_steps=len(path.edges))
                    or (dest/(stem+'.tla')).read_text() != source):
                raise ValueError(f'{family}: changed CLI wrapper or statistics')
            path.verify(connected(dest, stem, path.module, 'Step'))
        credit.update(path.credit)
    return credit
