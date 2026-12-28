"""Matcher sensitivity: leave every projected event and model edge intact."""
from copy import deepcopy
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from maintenance_evidence import MIB, admission_rows, flow, ledger, maintenance_run, pressure, stream_chunks


class MaintenanceEvidenceTests(unittest.TestCase):
    def test_admission_requires_pre_retry_bytes_and_pending(self):
        with TemporaryDirectory() as folder:
            root = Path(folder)
            for stem, count, reserves in [('slot_worker', 48, [0]), ('byte_worker', 2, [0, MIB])]:
                rows = []
                for reserve in reserves:
                    budget = (96 if count == 48 else 2)*1003 + reserve
                    limits = [reserve, 48 if count == 48 else 8, budget, 1000]
                    for name, n, retry, pending, left in [('Init', count, 0, 0, 0), ('Tick', count, 1, 0, 8),
                                                        ('Release', count-1, 1, 0, 8), ('Drain', count, 0, 1, 7)]:
                        row = limits+[n, n*1003-3*pending, n, retry, pending, left, count+pending, retry+pending]
                        rows.append('CREDIT '+name+' '+' '.join(map(str, row)))
                (root/f'{stem}.log').write_text('\n'.join(rows))
            self.assertEqual(admission_rows(root)['byte_worker_1'], [[2, 1, 0], [1, 1, 0], [2, 0, 1]])
            for field in (5, 6, 7, 8, 9):
                with self.subTest(field=field), self.assertRaises(ValueError):
                    changed = rows.copy()
                    release = changed[6].split()
                    release[2+field] = '99'
                    changed[6] = ' '.join(release)
                    (root/'byte_worker.log').write_text('\n'.join(changed))
                    admission_rows(root)

    def test_equal_chunks_require_separate_ordered_returns_and_release_bytes(self):
        sites = dict(chunk=[[1, 8, 1, 1, 800], [2, 8, 1, 1, 800], [3, 8, 1, 0, 90]],
                     releasedchunk=[[1, 8, 1, 800], [2, 8, 1, 800], [3, 8, 0, 90]])
        stream_chunks(sites, 8, False)
        for key in sites:
            for change in ('drop', 'duplicate', 'swap', 'bytes', 'final'):
                with self.subTest(site=key, change=change), self.assertRaises(ValueError):
                    broken = deepcopy(sites)
                    rows = broken[key]
                    if change == 'drop':
                        rows.pop(1)
                    elif change == 'duplicate':
                        rows[1] = rows[0]
                    elif change == 'swap':
                        rows[0], rows[1] = rows[1], rows[0]
                    elif change == 'bytes':
                        rows[1][-1] += 1
                    else:
                        rows[-1][-2] = 1
                    stream_chunks(broken, 8, False)

    def test_stream_kill_needs_live_credit_held_stream_and_recovery(self):
        limits = [64, 16, 16*MIB, 6*MIB, MIB, 1000]
        sites = dict(ledgerrow=[], batch=[[8, 0, 8, 1, MIB+1100, 0, 341, 0]],
                     page=[[1, 0, 0, 0, 0, 0]], published=[[1, 1, 0, 0, 0, 1, 1, 7]],
                     chunk=[[1, 8, 1, 1, MIB-5]], releasedchunk=[[1, 8, 1, MIB-5]],
                     returned=[], started=[], empty=[], stopping=[],
                     read=[[501, 0]], restart=[[45, 46]], kill=[[45, 9]], snapshot=[[0, 0], [0, 1]])
        total = 0
        for i, op in enumerate([3, 2, 1, 2, 4, 4]):
            charge = {1: 1000, 2: 1200, 3: MIB+1100, 4: MIB+1050}[op]
            total += -charge if i == 5 else charge
            sites['ledgerrow'].append([i+1, 2 if i == 5 else 1, min(12, 8+i), op, 0, 0, int(op == 4), charge,
                                       4 if i == 5 else i+1, min(4, i+1), total, total-(charge if i == 4 else 0), *limits])
        states = [dict(mode=0, held=False, queued=0, read=False, cut=False, final=False, started=False,
                       writes=0, stale=0, drained=False, delivered=False, restarted=False, event=[])]
        for event, changes in [([0, 3], dict(mode=3)), ([1], dict(held=True)), ([2], dict(queued=1)),
                               ([3], dict(queued=2)), ([4], dict(queued=3)), ([5], dict(read=True)),
                               ([6, 3], dict(cut=True)), ([10, 0, 0], dict(held=False, queued=0, restarted=True)),
                               ([11], dict(stale=1))]:
            states.append(dict(states[-1], event=event, **changes))
        seen = []
        flow(3, states, sites, lambda op, *_: seen.append(op))
        self.assertEqual(seen, ['Chunk', 'Queue', 'Queue', 'Queue', 'Read', 'Restart', 'Recover'])
        for key, row, col in [('ledgerrow', 2, 11), ('ledgerrow', 4, 6), ('ledgerrow', 4, 9), ('ledgerrow', 5, 2),
                              ('batch', 0, 4), ('chunk', 0, 1), ('kill', 0, 1), ('published', 0, 7), ('snapshot', 1, 1)]:
            with self.subTest(key=key, row=row, col=col), self.assertRaises(ValueError):
                broken = deepcopy(sites)
                broken[key][row][col] += 1
                flow(3, states, broken, lambda *_: None)

    def test_byte_refusal_must_exceed_writer_not_port_limit(self):
        limits = [64, 16, 16*MIB, 6*MIB, MIB, 1000]
        cost = MIB+120000
        rows = [[i, 1, i, 3, 0, i, 0, cost, i, i, i*cost, i*cost, *limits] for i in range(1, 9)]
        rows.append([9, 4, 9, 3, 0, 10, 0, 10*MIB-8*cost, 8, 8, 8*cost, 8*cost, *limits])
        with self.assertRaisesRegex(ValueError, 'byte refusal'):
            ledger(dict(ledgerrow=rows), [])

    def test_rotation_needs_publication_and_matching_commit(self):
        zero = [0, 0, 0]
        sizes = [321, 257, 193]
        states = [dict(pc='start', run=0, size=zero, stale=zero, cursor=zero, next=1, budget=8,
                       tick=1, jobs=0, graphs=0, index=1, round=0, event=[])]
        sites = dict(queued=[], durable=[], published=[])

        def step(pc, event, **changes):
            states.append(dict(states[-1], pc=pc, event=event, **changes))

        step('seed', [0, 4], run=4, size=sizes)
        for k in range(3):
            step('scan' if k == 2 else 'seed', [1, k, 0, 0], index=(k+1)%3+1)
        for i, k in enumerate([0, 1, 2]*4+[0, 1, 0]):
            req = 80+i
            start = states[-1]['cursor'][k]
            cursor, stale = states[-1]['cursor'].copy(), states[-1]['stale'].copy()
            stale[k] = min(start+64, sizes[k])
            cursor[k] = 0 if stale[k] == sizes[k] else stale[k]
            end = [cursor[k], sizes[k] if cursor[k] else 0, 1+i//8, 7-i%8]
            step('finish' if i == 14 else 'scan', [2, k, start, sizes[k] if start else 0, *end],
                 jobs=i+1, next=(k+1)%3+1, tick=end[2], budget=end[3], cursor=cursor, stale=stale)
            sites['published'].append([i+1, req, k, *end[:2], k+1, *end[2:]])
            sites['durable'].append([req, k, 1, 0, 1, stale[k], 0])
        for k in range(3):
            step('done' if k == 2 else 'finish', [1, k, sizes[k], 0], index=(k+1)%3+1)

        def check(readings):
            seen = []
            maintenance_run(4, states, readings, lambda op, *_: seen.append(op))
            return seen

        self.assertEqual(check(None), ['Audit']*6)
        self.assertEqual(check(sites).count('Scan'), 15)
        for key, field in [('published', 3), ('published', 5), ('published', 6), ('published', 7),
                           ('durable', 0), ('durable', 4), ('durable', 5)]:
            with self.subTest(key=key, field=field), self.assertRaisesRegex(ValueError, 'committed page'):
                broken = deepcopy(sites)
                broken[key][8][field] += 1
                check(broken)

    def test_pressure_needs_actual_fifo_credits(self):
        states = [dict(used=0, admitted=0, refused=0, sent=0, collected=0, acks=0,
                       pages=0, drained=False, event=[])]
        groups = [[1, 32, 0], [33, 32, 17], [65, 32, 0], [97, 16, 0]]
        sites = dict(credit=[], group=groups, drained=[[112]], snapshot=[[1, 111]])

        def step(event, **changes):
            s = dict(states[-1], event=event, **changes)
            states.append(s)
            if event[0] not in (4, 7):
                n = 49 if event[0] == 2 else event[1]
                sites['credit'].append([len(sites['credit'])+1, event[0], 100+n, 0 if n == 49 else n, s['used']])

        for start, count, pos in groups:
            for n in range(states[-1]['admitted']+1, min(start+48, 113)):
                step([1, n, n-start+1], used=n-start+1, admitted=n)
            if start == 1:
                step([2, 48, 48], refused=1)
            step([4, start, count, pos], sent=start+count-1)
            for n in range(start, start+count):
                left = states[-1]['used']-1
                if n == 49:
                    step([6, n, left], pages=1, collected=n, used=left)
                else:
                    ack = states[-1]['acks']
                    step([5, n, ack], acks=ack+1, collected=n, used=left)
                if n == 1:
                    step([3, 49, 48], admitted=49, used=48)
        step([7, 111, 0], drained=True)
        seen = []
        pressure(states, sites, lambda op, *_: seen.append(op))
        self.assertEqual(set(seen), {'Admit', 'Refuse', 'Dispatch', 'Collect', 'Drain'})
        for key, row, col in [('credit', 48, 4), ('credit', 49, 2), ('credit', 50, 0),
                              ('group', 1, 2), ('snapshot', 0, 1)]:
            with self.subTest(key=key, row=row), self.assertRaises(ValueError):
                broken = deepcopy(sites)
                broken[key][row][col] += 1
                pressure(states, broken, lambda *_: None)
