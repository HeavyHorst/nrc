from copy import deepcopy
import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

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
        model = dict(linux=[])
        report = dict(models=dict(lifecycle=model))
        self.assertIn('Simulation only', ' '.join(metrics(report)['warnings']))
        model['linux'].append('close')
        self.assertIn('Linux', ' '.join(metrics(report)['warnings']))
        self.assertNotIn('Simulation only', ' '.join(metrics(report)['warnings']))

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

    def test_sql_windows_do_not_pool_controlled_and_free_evidence(self):
        full = dict(actions=dict(execute=40), overlaps=40, cross_thread_pairs=400)
        free = dict(trials=10, replay='ok', schedule='free', races=[{}], cross_thread_pairs=40, full_trace=full)
        waves = dict(free, schedule='controlled', races=[{}]*10, target_met=True)
        result = metrics(dict(transactions=dict(windows=free, two_waves=waves)))
        self.assertEqual((result['histories'], result['steps'], result['overlap']), (20, 80, None))
        notes = ' '.join(result['warnings'])
        self.assertIn('windows (free): 1/40', notes)
        self.assertIn('two_waves (controlled): 10/40', notes)
        self.assertIn('400 pairs including different rounds', notes)

    def test_sql_waves_require_both_orders_in_each_wave(self):
        from run_executor_model import competing_windows, window_target
        writer = dict(point_start=1, point_stop=3)
        self.assertFalse(competing_windows(writer, dict(point_start=3, point_stop=4)))
        self.assertTrue(competing_windows(writer, dict(point_start=2, point_stop=4)))
        targets = ('3-1', '2-4')
        outcomes = {key: dict(snapshot_first=3, commit_first=1) for key in targets}
        batch = dict(trials=10, pair_outcomes=outcomes, within_round_ratio=.2)
        self.assertTrue(window_target(batch, targets))
        self.assertFalse(window_target(dict(batch, within_round_ratio=.175), targets))
        outcomes['2-4'] = dict(snapshot_first=4)
        self.assertFalse(window_target(batch, targets))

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


class WaveArchiveTests(unittest.TestCase):
    """Two trials cover one reset and both orders in each wave, without TLC."""

    def setUp(self):
        from run_executor_model import window_evidence
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.dest = Path(temp.name)
        self.primary = self.dest/'transactions/two_waves'
        self.alternate = self.primary/'alternate_windows'
        self.stats = '11 states generated, 10 distinct states found, 0 states left on queue.'
        orders = [[1, 3, 4, 2], [3, 1, 2, 4]]
        self.logs = self.archive(self.primary, orders)
        self.batch, _ = window_evidence(self.logs, 10, orders, self.stats)
        self.archive(self.alternate, [[1, 3, 2, 4], orders[1]])

    def archive(self, folder, orders):
        from run_executor_model import HUNTS, ROOT, sensitivity
        folder.mkdir(parents=True, exist_ok=True)
        logs, states, edges = [[], []], [], []
        for trial, order in enumerate(orders):
            views = [[], [], [], []]
            for i in range(5):
                history = order[:i]
                committed = sorted(set(history) & {2, 3})
                if i:
                    job = history[-1]
                    views[job-1] = committed
                    mask = sum(1 << (j-2) for j in committed)
                    start = trial*10 + (i-1)//2*4
                    logs[int(job in (1, 4))].append(dict(op='execute', trial=trial, job=job, key='1', sequence=1,
                        status=0, start=start, stop=start+3, point_start=start+1, point_stop=start+2,
                        ids_before=mask, ids_after=mask, rows_before=len(committed), rows_after=len(committed)))
                state = dict(trial=trial, history=history, committed=committed, views=views.copy(),
                             pc=[len(lane)+1 for lane in logs])
                states.append([len(states)+1, state])
                if len(states) > 1:
                    action = dict(name='Consume' if i else 'Reset', location=dict(module='Trace'))
                    edges.append([states[-2], action, states[-1]])
        (folder/'Search_windows.log.trace.json').write_text(json.dumps(dict(counterexample=dict(state=states, action=edges))))
        witness = folder/'Search_windows.witness.ndjson'
        witness.write_text(''.join(json.dumps(s['pc'])+'\n' for _, s in states[1:]))
        source = (ROOT/'test/model_check/sqlite_transactions/spec/Trace.tla').read_text().replace('MODULE Trace', 'MODULE Audit')
        anchor = '    /\\ Matches(t,e,j)'
        source = source.replace(anchor, anchor+'\n'+sensitivity('sqlite_transactions', logs))
        (folder/'Audit.tla').write_text(source.replace('====', f"TriggerReached == <>({HUNTS['sqlite_transactions'][1]})\n===="))
        for stage, module, code in [('Search', 'Trace', 12), ('Trace', 'Audit', 0)]:
            stem = str(folder/f'{stage}_windows')
            cfg = (ROOT/f'test/model_check/sqlite_executor/spec/{stage}.cfg').read_text().replace('Mode = 0', 'Mode = 3')
            Path(stem+'.cfg').write_text(cfg)
            args = ['tlc2.TLC', '-dumptrace', 'json', stem+'.log.trace.json', '-config', stem+'.cfg', module+'.tla']
            receipt = dict(log=stem+'.log', receipt=stem+'.log.run.json')
            Path(stem+'.runner').write_text(json.dumps(receipt)+'\n'+json.dumps(dict(receipt, exit_code=code)))
            Path(stem+'.log.run.json').write_text(json.dumps(dict(command=args, exit_code=code)))
            Path(stem+'.ndjson').write_text(''.join(json.dumps(lane)+'\n' for lane in logs))
            inputs = [Path(stem+'.ndjson'), Path(stem+'.log.run.json')] + ([] if code else [witness])
            Path(stem+'.inputs.json').write_text(json.dumps({p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in inputs}))
        (folder/'Search_windows.log').write_text('Invariant NoMatch is violated\n'+''.join(
            f"/\\ pc = <<{s['pc'][0]}, {s['pc'][1]}>>\n" for _, s in states))
        (folder/'Trace_windows.log').write_text('Finished checking temporal properties\n'
            'Model checking completed. No error has been found.\nThe depth of the complete state graph search is 10.\n'+self.stats)
        return logs

    def verify(self):
        from run_executor_model import recheck_waves
        with patch('run_executor_model.window_logs', return_value=deepcopy(self.logs)):
            recheck_waves(self.dest, self.batch)

    def test_consumer_and_runner(self):
        self.verify()
        for folder in (self.primary, self.alternate):
            for filename, error in [('Audit.tla', 'consumer'), ('Search_windows.runner', 'receipt'),
                                    ('Trace_windows.runner', 'receipt')]:
                path = folder/filename
                saved = path.read_text()
                path.write_text('')
                with self.subTest(path=path), self.assertRaisesRegex(ValueError, error):
                    self.verify()
                path.write_text(saved)

    def test_edges_and_intermediate_states(self):
        for folder in (self.primary, self.alternate):
            path = folder/'Search_windows.log.trace.json'
            saved = path.read_text()
            for index, action in [(0, 'Reset'), (4, 'Consume')]:
                data = json.loads(saved)
                data['counterexample']['action'][index][1]['name'] = action
                path.write_text(json.dumps(data))
                with self.assertRaisesRegex(ValueError, 'wrong transition'):
                    self.verify()
            data = json.loads(saved)
            trace = data['counterexample']
            trace['state'][2][1]['history'] = [3, 1]
            path.write_text(json.dumps(data))
            with self.assertRaisesRegex(ValueError, 'disconnected'):
                self.verify()
            trace['action'][1][2] = trace['action'][2][0] = trace['state'][2]
            path.write_text(json.dumps(data))
            with self.assertRaisesRegex(ValueError, 'inconsistent witness state'):
                self.verify()
            path.write_text(saved)

    def test_alternate_rejects_another_valid_swap(self):
        self.archive(self.alternate, [[1, 3, 2, 4], [3, 1, 4, 2]])
        with self.assertRaisesRegex(ValueError, 'alternate_windows: inconsistent Search inputs'):
            self.verify()


if __name__ == '__main__':
    unittest.main()
