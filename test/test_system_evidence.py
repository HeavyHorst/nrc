"""Sensitivity to missing or misattributed readings, without a server or TLC."""
from copy import deepcopy
import json
from pathlib import Path
import tempfile
import unittest

from system_evidence import CONFIG, check_controls, lane_indices, load, readings, shared, system, wrapper


class ShardEvidenceTests(unittest.TestCase):
    def test_legacy_replays_get_no_credit(self):
        for name in ('system', 'shared_shard'):
            self.assertEqual(readings(name, {'replays': {}}, None), {})

    def test_lane_order_not_collector_order(self):
        events = [[0, 2], [8, 40, 2, 2, 2, 0, 1], [8, 21, 2, 2, 2, 0, 1], [12], [15, 40, 3, 3, 3, 0, 1]]
        order = [0, 2, 1, 3, 4]
        states = [dict(cursor={'21': 0, '40': 0}, s=dict(event=[]))]
        for index, (a, b) in zip(order, [(1, 1), (2, 1), (2, 2), (3, 3), (3, 4)], strict=True):
            states.append(dict(cursor={'21': a, '40': b}, s=dict(event=events[index])))
        self.assertEqual(lane_indices(events, states), order)
        with self.assertRaises(ValueError):
            lane_indices(events[:3]+events[4:]+events[3:4], states)
        with self.assertRaises(ValueError):
            lane_indices(events+[events[-1]], states)
        states[2]['cursor']['40'] = 2
        with self.assertRaises(ValueError):
            lane_indices(events, states)

    def test_controls_require_exact_mutation_and_exhaustive_receipt(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        dest = Path(tmp.name)
        events = [[0, 2], [9, 1], [4, 1, 0, 2]]
        controls = {'early2': [events[0], [8, 1, 1, 1], *events[1:]],
                    'truncated2': events[:2], 'leaked': events[:2]+[[4, 1, 2, 3]]}
        child = dict(negative={})
        for label, rows in controls.items():
            base = str(dest/label)
            args = ['java', 'tlc2.TLC', '-dumptrace', 'json', base+'.log.trace.json', '-config', base+'.cfg', 'Trace.tla']
            start = dict(log=base+'.log', receipt=base+'.log.run.json')
            (dest/f'{label}.tla').write_text(wrapper('Shared', rows))
            (dest/f'{label}.cfg').write_text(CONFIG)
            (dest/f'{label}.runner').write_text(json.dumps(start)+'\n'+json.dumps(dict(start, exit_code=0)))
            (dest/f'{label}.log.run.json').write_text(json.dumps(dict(command=args, exit_code=0)))
            (dest/f'{label}.log').write_text('Model checking completed. No error has been found.\n'
                                             '3 distinct states found, 0 states left on queue\n'
                                             'The depth of the complete state graph search is 2.\n')
            child['negative'][label] = dict(distinct=3, depth=2, exhausted=True)

        def check():
            check_controls(dest, child, 'bundle2', 'Shared', events)

        check()
        for suffix, changed in [('tla', None), ('tla', wrapper('Shared', events)), ('cfg', 'INIT Start\n'), ('runner', ''),
                                ('log', 'Model checking completed. No error has been found.\n'), ('log.run.json', None)]:
            file = dest/f'leaked.{suffix}'
            original = file.read_text()
            with self.subTest(suffix=suffix), self.assertRaises((ValueError, RuntimeError)):
                if changed is None:
                    file.unlink()
                else:
                    file.write_text(changed)
                check()
            file.write_text(original)
        child['negative']['leaked']['depth'] += 1
        with self.assertRaises(ValueError):
            check()
        del child['negative']['leaked']
        with self.assertRaises(ValueError):
            check()

    def test_commit_requires_executor_observation_on_the_right_lane(self):
        lane = dict(pc='route', rows=0, ack=0, sent=[], pending=[], received=[], round=0,
                    key=1, stale=False, owner=0, replacement=[])
        states = [dict(run=0, workers=2, lane={'21': lane, '40': lane}, event=[])]
        states.append(dict(states[0], run=1, event=[0, 1]))

        def step(pc, tag, *fields, **changes):
            lanes = states[-1]['lane'].copy()
            lanes[str(s)] = dict(lanes[str(s)], pc=pc, **changes)
            states.append(dict(states[-1], lane=lanes, event=[tag, s, *fields]))

        for s in (40, 21):
            step('send', 1, 2, s%2, owner=s%2)
            step('commit', 2, 1)
            step('reply', 15, 1, 1, 1, 0, 1, pending=[1], rows=1)
            step('observe', 3, 1, 1, ack=1)
            step('observe', 4, 0, 1, pending=[], sent=[1])
            step('snapshot', 5)
            step('list', 6, 1)
            step('send', 7, 1, key=2)
            step('gate', 2, 2)
            step('peer', 8, 2, 2, 2, 0, 0)
        for s in (40, 21):
            step('queued', 2, 3)
            step('quiet', 9)
            step('held', 5)
            step('wait', 6, 1)
        states.append(dict(states[-1], lane={j: dict(x, pc='commit') for j, x in states[-1]['lane'].items()}, event=[12]))
        for r in range(3):
            for s in (40, 21):
                if not r:
                    step('commit', 15, 2, 2, 2, 0, 1, pending=[2], rows=2)
                    step('reply', 15, 3, 3, 3, 0, 1, pending=[2, 3], rows=3)
                for k in (2, 3):
                    cid = 10*r+k
                    if r:
                        step('commit', 2, cid)
                        step('reply', 15, cid, k, 3, 1, 1)
                    step('observe' if k == 3 else 'send' if r else 'reply', 3, cid, k, key=3, ack=k)
                if not r:
                    step('observe', 4, 0, 2, sent=[1, 2], pending=[3])
                    step('observe', 4, 0, 3, sent=[1, 2, 3], pending=[])
                step('snapshot', 5)
                step('list', 6, 3)
                step('done' if r == 2 else 'send', 7, 3, key=2, round=r+1)
        seen = []
        system(1, states, lambda op, *_: seen.append(op))
        self.assertEqual(seen.count('commit'), 6)
        self.assertNotIn('Boundary', seen)
        for field in range(1, 7):
            with self.subTest(field=field), self.assertRaises(ValueError):
                broken = deepcopy(states)
                broken[4]['event'][field] += 1
                system(1, broken, lambda *_: None)
        with self.assertRaises(ValueError):
            system(1, states[:4]+states[5:], lambda *_: None)
        states[4]['lane']['40']['pending'] = []
        with self.assertRaises(ValueError):
            system(1, states, lambda *_: None)

    def test_post_commit_kill_and_retries_need_original_receipts(self):
        zero, ranks = [0]*3, [1, 2, 3]
        states = [dict(pc='start', run=0, round=1, queue=[], pos=1, db=zero, staged=zero, fresh=[],
                       sent=zero, receipt=zero, ack=[[], [], []], frame=1, event=[])]
        sites = dict(queued=[], staged=[], durable=[])

        def step(pc, event, **changes):
            states.append(dict(states[-1], pc=pc, event=event, **changes))

        step('collect', [0, 4], run=4)
        for r, order in enumerate((ranks, [3, 2, 1], [2, 1, 3]), 1):
            for j, w in enumerate(order, 1):
                cid, req = 100*r+w, 20*r+j
                sites['queued'].append([cid, req, 40, j])
                for flag, label in enumerate(('staged', 'durable')):
                    sites[label].append([cid, req, 5 if r == 1 else 1, flag, 2, 1, 4, w, 100+w])
                step('stage' if j == 3 else 'collect', [1, cid], queue=order[:j])
            for j, w in enumerate(order, 1):
                step('cut' if j == 3 else 'stage', [2, w, 5 if r == 1 else 1], pos=j%3+1,
                     staged=ranks[:j]+zero[j:] if r == 1 else ranks, fresh=ranks[:j] if r == 1 else [])
            step('held', [3, int(r == 1)], db=ranks, receipt=ranks)
            step('quiet', [4]+ranks)
            for w in ranks:
                step('boundary' if w == 3 else 'quiet', [9, w], pos=w%3+1)
            if r == 1:
                step('reopen', [5], fresh=[])
                step('list', [4]+ranks)
            else:
                step('reply', [6])
                for w in ranks:
                    ack = states[-1]['ack'].copy()
                    ack[w-1] = [0, 65535, 1, 2*w-1, 1, 2*w, 3, w, 5, w]
                    step('visible' if w == 3 else 'reply', [7, w, 100*r+w]+ack[w-1], pos=w%3+1, ack=ack)
                step('observe', [4]+ranks)
                for w in ranks:
                    step('list' if w == 3 else 'observe', [9, w], pos=w%3+1)
            for w in ranks:
                if w == 3:
                    step('done' if r == 3 else 'collect', [10, w, w], round=r+1, pos=1, queue=[])
                else:
                    step('list', [10, w, w], pos=w+1)
        for rows in sites.values():
            rows.sort()
        seen = []
        shared(4, states, sites, lambda op, *_: seen.append(op))
        self.assertEqual((seen.count('Cut'), seen.count('Boundary')), (1, 2))
        for key, j, field in [('queued', 1, 3), ('staged', 0, 4), ('staged', 1, 1),
                              ('durable', 2, 3), ('durable', 4, 7), ('durable', 7, 8)]:
            with self.subTest(key=key, field=field), self.assertRaises(ValueError):
                broken = deepcopy(sites)
                broken[key][j][field] += 1
                shared(4, states, broken, lambda *_: None)

    def test_ack_does_not_prove_a_credit_return(self):
        states = [dict(a=0, refused=0, ack=0, sent=0, credits=0, peers=[57, 73], rows=[0]*3, check=0, event=[])]
        sites = dict(charged=[], returned=[])

        def step(event, **changes):
            states.append(dict(states[-1], event=event, **changes))

        for first, count in ((1, 32), (33, 32), (65, 32), (97, 16)):
            for n in range(states[-1]['a']+1, min(first+48, 113)):
                used = n-first+1
                sites['charged'].append([n, 100+n, used])
                step([1, n, {57: 1, 73: 2}.get(n, 0), used], a=n, credits=used)
            if first == 1:
                step([2, 57, 1, 48], refused=1)
                step([2, 73, 2, 48], refused=2)
            step([3, first, count], sent=first+count-1)
            for n in range(first, first+count):
                used = states[-1]['credits']-1
                sites['returned'].append([n, 100+n, used])
                w = {57: 1, 73: 2}.get(n, 0)
                rows = states[-1]['rows'].copy()
                rows[w] += 1
                step([4, n, w, rows[w]-1], ack=n, credits=used, rows=rows)
        for i, event in enumerate(([5, 0], [8, 1, 57], [8, 2, 73], [6, 0, 110], [6, 1, 1], [6, 2, 1], [7, 50]), 1):
            step(event, check=i)
        seen = []
        load(states, sites, lambda op, *_: seen.append(op))
        self.assertEqual(seen.count('Collect'), 112)
        for key in sites:
            for field in range(3):
                with self.subTest(key=key, field=field), self.assertRaises(ValueError):
                    broken = deepcopy(sites)
                    broken[key][56][field] += 1
                    load(states, broken, lambda *_: None)
