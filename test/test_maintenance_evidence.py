"""Matcher sensitivity: leave every projected event and model edge intact."""
from copy import deepcopy
import unittest

from maintenance_evidence import maintenance_run, pressure


class MaintenanceEvidenceTests(unittest.TestCase):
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
