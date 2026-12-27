import unittest

from specular_metrics import metrics


def bfs(n):
    return dict(distinct=n, exhausted=True, depth=2)


class SpecularMetricsTests(unittest.TestCase):
    def test_missing_is_not_zero(self):
        self.assertEqual(metrics({'options': {'mutations': True}}), dict(
            histories=None, steps=None, states=None, mutations=None, negative=None,
            overlap=None, warnings=[]))
        partial = metrics(dict(status='error', histories=0, search=dict(distinct=55, exhausted=False)))
        self.assertEqual(partial['histories'], 0)
        self.assertIsNone(partial['states'])
        self.assertIn('partial', ' '.join(partial['warnings']))

    def test_monitor(self):
        result = metrics(dict(campaign='monitoring', replays=dict(lease=dict(witness_steps=11), race=dict(witness_steps=13)),
                              negative=dict(lease_bad=bfs(4), search=bfs(999), receipt=bfs(8)), search=bfs(417),
                              stages=dict(Lease=bfs(14), Race=bfs(95)), hunts=dict(RunFirst=dict(witness_steps=9)),
                              mutants=dict(lost=dict(witness_steps=20))))
        self.assertEqual(result, dict(histories=2, steps=24, states=526, mutations=2,
                                      negative=2, overlap=None, warnings=[]))
        chat = metrics(dict(campaign='retained', negative=dict(rebroadcast2=bfs(7), boundary2=bfs(2))))
        self.assertEqual((chat['mutations'], chat['negative']), (1, 1))

    def test_simulation(self):
        result = metrics(dict(models=dict(
            first=dict(validated=5, model=bfs(12), hunt=bfs(7), replayed=dict(fault=dict(actions=['bad']))),
            second=dict(validated=2, model=bfs(3), coverage=dict(events={'hit': ['trace']})))))
        self.assertEqual(result['histories'], 7)
        self.assertEqual(result['states'], 22)
        self.assertEqual(result['mutations'], 1)
        self.assertIsNone(result['steps'])  # Event presence does not give multiplicity.
        self.assertIn('Simulation', ' '.join(result['warnings']))

    def test_sampled_transitions_are_not_exhausted_states(self):
        result = metrics(dict(progress=dict(fair=[bfs(11), bfs(23)], starvation=dict(cycle='Progress')),
                              deep_simulation=dict(runs=[dict(depth=20000)], negative_control=dict(invariant='Balance')),
                              cyclic=dict(fair=bfs(7), starvation=dict(cycle='Progress'), runs=[dict(depth=20000)]),
                              executor_replay={'Admission': {}, 'BurstReasons': {}}))
        self.assertEqual(result['states'], 41)
        self.assertEqual(result['mutations'], 5)
        self.assertIsNone(result['steps'])

    def test_executor(self):
        case = dict(replay='TLC stats', actions=dict(write=2, read=4), overlaps=1, cross_thread_pairs=8)
        result = metrics(dict(
            cases=dict(slow=dict(case, exploration=bfs(8)), fast=dict(case, overlaps=2, cross_thread_pairs=2),
                       contended_fast=dict(case, overlaps=8),
                       serial=dict(replay='ok', actions=dict(write=1), overlaps=0, cross_thread_pairs=0)),
            trace_negatives=['bad'], coverage=dict(low_overlap=['slow'], missing=['receive']),
            hunt=dict(safety=bfs(5), liveness=bfs(9), premise=dict(witness_steps=42)), ordinary=bfs(2),
            model_mutations=dict(a=dict(cycle='SocketProgress')), odin_mutations=dict(b=['fast', 'slow']),
            transactions=dict(cases=dict(slow=case), exploration=bfs(6), trace_negatives=['late'],
                              coverage=dict(below_boundary_target=['windows'], no_window_overlap=['slow']),
                              contended=dict(trials=2, replay='ok', full_trace=dict(actions=dict(write=4, read=4))),
                              pairs=dict(trials=4, replay='ok', full_trace=dict(actions=dict(write=4, read=4)),
                                         overlap_ratio=.5, exploration=bfs(3), target_met=False))))
        self.assertEqual(result['histories'], 10)
        self.assertEqual(result['steps'], 35)
        self.assertEqual(result['states'], 33)
        self.assertEqual(result['overlap'], .3)
        self.assertEqual(result['mutations'], 2)
        self.assertEqual(result['negative'], 2)
        for note in ('slow', 'receive', 'transactions.below_boundary_target: windows', 'no_window_overlap', 'missed'):
            self.assertIn(note, ' '.join(result['warnings']))

    def test_cli_families(self):
        result = metrics(dict(histories=3, replay=dict(witness_steps=25), search=bfs(20),
                              client_control='workspace omission detected', negative=dict(reply=bfs(85)),
                              Assets=dict(histories=7, replay=dict(witness_steps=50), search=bfs(60),
                                          mutants=dict(Once=dict(witness_steps=5)), implementation_mutant=bfs(8))))
        self.assertEqual(result, dict(histories=10, steps=75, states=80, mutations=3,
                                      negative=1, overlap=None, warnings=[]))

    def test_browser_controls(self):
        result = metrics(dict(replays=dict(comments=dict(witness_steps=7), lostReplacement=bfs(9)),
                              search=dict(Comments=bfs(11), Files=bfs(13)), client_mutant='detected'))
        self.assertEqual(result, dict(histories=1, steps=7, states=24, mutations=1,
                                      negative=1, overlap=None, warnings=[]))
        mixed = metrics(dict(rejected_trace=bfs(4), mixed=dict(cases=19, replay=dict(witness_steps=52),
                                                               wrongPeer=bfs(99), search=bfs(3))))
        self.assertEqual(mixed['histories'], 19)
        self.assertEqual(mixed['negative'], 2)
        self.assertEqual(mixed['states'], 3)

    def test_batched_replay_without_history_count(self):
        result = metrics(dict(replay=dict(witness_steps=8), negative=dict(bad=bfs(123)), client_mutant=bfs(7)))
        self.assertIsNone(result['histories'])
        self.assertIsNone(result['states'])
        self.assertEqual(result['steps'], 8)
        self.assertEqual(result['mutations'], 1)


if __name__ == '__main__':
    unittest.main()
