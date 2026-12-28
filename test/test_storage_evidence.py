import unittest

from storage_evidence import outbox, proven, publication


class StorageEvidenceTests(unittest.TestCase):
    def test_legacy_finals_do_not_prove_transitions(self):
        for name in ('proxy_gc', 'monitoring'):
            self.assertEqual(proven(name, {'status': 'passed'}, None), {})

    def test_grant_must_be_visible_on_its_own_edge(self):
        stage = dict(pc=1, peer=1, cut=0, snapshot=[], published=[], granted=[], temps=[1], pending=[1],
                     receipts=[], blob=0, grant=0, confirmed=0, posts=1, quarantine=0,
                     locks=0, blocked=0, replay=0, server=True, proxy=True)
        rename = dict(stage, published=[1], temps=[], blob=1)
        grant = dict(rename, granted=[1], grant=1)
        states = [dict(pc=0, peer=0, cut=0, snapshot=[]), stage, rename, grant]
        rows = [[1, 1, 0, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0, 1, 1],
                [2, 0, 1, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0, 1, 1],
                [3, 0, 1, 1, 1, 0, 1, 0, 0, 0, 0, 0, 0, 1, 1]]
        self.assertEqual(list(publication('publication5', rows, states))[-1], (2, 'ProxyGC.Grant'))
        for index, column in ((0, 1), (1, 2), (1, 3), (2, 3)):
            bad = [row.copy() for row in rows]
            bad[index][column] ^= 1
            with self.assertRaises(ValueError):
                list(publication('publication5', bad, states))

    def test_observe_and_resume_snapshot_only_corruption(self):
        observed = dict(pc=4, peer=1, cut=5, published=[1], granted=[1], temps=[], pending=[1],
                        receipts=[], blob=1, grant=1, confirmed=1, posts=1, quarantine=0,
                        locks=0, blocked=0, replay=0, server=True, proxy=True, snapshot=[0, 1, 1, 1])
        resumed = dict(observed, pc=6, blob=0, quarantine=1, locks=2, snapshot=[0, 1, 1, 1, 2, 0, 1, 0])
        states = [dict(pc=0, peer=0, cut=0, snapshot=[]), observed, resumed]
        rows = [[6, 0, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 1, 1],
                [10, 0, 0, 1, 1, 1, 1, 0, 0, 1, 2, 0, 0, 1, 1]]
        self.assertEqual(list(publication('publication5', rows, states)),
                         [(0, 'ProxyGC.Observe'), (1, 'ProxyGC.Resume')])
        for index in (1, 2):
            for column in range(len(states[index]['snapshot'])):
                bad = states.copy()
                bad[index] = dict(states[index], snapshot=states[index]['snapshot'].copy())
                bad[index]['snapshot'][column] ^= 1
                with self.assertRaisesRegex(ValueError, 'wrong snapshot'):
                    list(publication('publication5', rows, bad))

    def test_dispatch_same_pc_and_identical_replay_reply(self):
        # Isolate attribution and observation checks. TLC checks reachability.
        events = [[0, 2], [6, 2, 9, 0, 0], [6, 2, 4, 1, 0], [6, 2, 4, 1, 0]]
        leased = dict(pc='race', scenario=2, seq=5, obs=1, failures=2, missing=0,
                      episode=1, retired=0, first=1, ack=0, queue=[1], leased=True,
                      settled=0, dispatch='wrong', event=events[0])
        settled = dict(leased, pc='settlement', dispatch='receipt', queue=[], leased=False,
                       settled=1, event=events[2])
        states = [dict(pc='start'), leased, dict(leased, dispatch='settle', event=events[1]),
                  settled, dict(settled, pc='done')]
        rows = [[5, 1, 2, 0, 1, 0, 1, 0, 1, 0, 1, 1]]*2 + [[5, 1, 2, 0, 1, 0, 1, 0, 0, 1, 0]]*2
        self.assertEqual(list(outbox('outbox2', rows, events, states)),
                         [(1, 'Monitor.Wrong'), (2, 'Monitor.Settle'), (3, 'Monitor.Replay')])
        for index, column in ((1, 8), (1, 11), (2, 9), (3, 9)):
            bad = [row.copy() for row in rows]
            bad[index][column] ^= 1
            with self.assertRaises(ValueError):
                list(outbox('outbox2', bad, events, states))
