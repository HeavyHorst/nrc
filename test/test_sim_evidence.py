"""Archive checks for Linux pilot evidence, without a compiler or TLC."""
import json
from pathlib import Path
import shutil
import tempfile
import unittest

import sim_evidence as evidence
from run_model_check import ACTIONS


class LinuxEvidence(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dest = Path(tmp.name)
        self.folder = folder = self.dest/'lifecycle/linux'
        folder.mkdir(parents=True)
        shutil.copy(Path(__file__).parent/'model_check/lifecycle/Lifecycle.tla', folder)
        fields = evidence.FIELDS['lifecycle'].split()
        events = [(label, dict(zip(fields, values, strict=True))) for label, values in [
            ('PartialError', [2, 1, 1, 0, 0, 0, True, True]),
            ('Start_Close', [3, 1, 1, 0, 0, 0, True, False]),
            ('Run_Receive', [2, 1, 0, 0, 0, 0, True, False]),
            ('Run_Send', [1, 0, 0, 1, 1, 1, True, False]),
            ('Run_Close', [0, 0, 0, 0, 1, 1, False, False]),
            ('Install_Replacement', [0, 0, 0, 0, 1, 1, False, True]),
        ]]
        self.child = dict(models=dict(lifecycle=dict(linux=[label for label, _ in events])))
        raw = ''.join(f'LINUX {label} {json.dumps(state)}\n' for label, state in events)
        (folder/'linux.log').write_text(raw + 'The test was successful.\n')
        (folder/'Linux.tla').write_text(evidence.consumer('lifecycle', 'Lifecycle', events))
        for stem, code in [('accepted', 12), ('control', 0)]:
            base = str(folder/stem)
            args = ['java', 'tlc2.TLC', '-dumptrace', 'json', base+'.log.trace.json', '-config', base+'.cfg', 'Linux.tla']
            (folder/f'{stem}.cfg').write_text(evidence.config(not code))
            (folder/f'{stem}.log.run.json').write_text(json.dumps(dict(command=args, exit_code=code)))
            start = dict(log=base+'.log', receipt=base+'.log.run.json')
            (folder/f'{stem}.runner').write_text(json.dumps(start)+'\n'+json.dumps(dict(start, exit_code=code)))
        (folder/'accepted.log').write_text('Invariant Missing is violated')
        (folder/'control.log').write_text('Model checking completed. No error has been found.\n'
                                          '4 states generated, 2 distinct states found, 0 states left on queue.\n'
                                          'The depth of the complete state graph search is 2.\n')
        states = [dict(cursor=0, bad=0, last='Init', phase='open', failSend=False, obs=events[0][1])]
        phases = ['open', 'closing', 'closing', 'closing', 'closed', 'reused']
        states.extend(dict(cursor=i, bad=0, last=label, phase=phase, failSend=True, obs=obs)
                      for i, ((label, obs), phase) in enumerate(zip(events, phases, strict=True), 1))
        self.write_trace(states)

    def write_trace(self, states):
        rows = list(enumerate(states, 1))
        edge = dict(name='Match', location=dict(module='Linux'))
        edges = [[a, edge, b] for a, b in zip(rows, rows[1:])]
        (self.folder/'accepted.log.trace.json').write_text(json.dumps(dict(counterexample=dict(state=rows, action=edges))))

    def test_only_direct_observations_count(self):
        for name in ACTIONS:
            child = dict(models={name: dict(coverage=dict(events=ACTIONS[name]))})
            self.assertEqual(evidence.readings(name, child, self.dest), {})
        result = evidence.readings('lifecycle', self.child, self.dest)
        self.assertEqual(result.keys(), ACTIONS['lifecycle'].keys())
        for item in result.values():
            self.assertEqual(item['status'], 'covered')
            self.assertIn('pins', item['fields'])
            self.assertTrue(all('/linux/' in path for path in item['traces']))

    def test_reject_connected_state_corruption(self):
        raw = (self.folder/'accepted.log.trace.json').read_text()
        for index, key, value in [(0, 'obs', None), (0, 'failSend', 0), (1, 'failSend', None),
                                  (2, 'phase', None), (3, 'phase', 'closed'), (4, 'failSend', False)]:
            with self.subTest(index=index, key=key):
                states = [s for _, s in json.loads(raw)['counterexample']['state']]
                if value is None:
                    del states[index][key]
                else:
                    states[index][key] = value
                # Regenerate both endpoints so connectivity alone cannot catch the edit.
                self.write_trace(states)
                with self.assertRaisesRegex(ValueError, 'invalid Linux model state'):
                    evidence.readings('lifecycle', self.child, self.dest)

    def test_refuse_changed_inputs_and_receipts(self):
        for path, before, after in [
            ('linux.log', '"pins": 3', '"pins": 2'),
            ('linux.log', 'PartialError', 'Partial'),
            ('linux.log', '"mapped": false', '"mapped": 0'),
            ('Linux.tla', 'Observed\'', 'obs'),
            ('accepted.log.trace.json', '"pins": 3', '"pins": 2'),
            ('accepted.log.trace.json', 'Match', 'Step'),
            ('control.cfg', 'TRUE', 'FALSE'),
            ('control.log', '4 states generated', '3 states generated'),
            ('control.log', '2 distinct', '1 distinct'),
            ('control.log', '0 states', '1 states'),
            ('control.log', 'search is 2.', 'search is 3.'),
        ]:
            with self.subTest(path=path, before=before):
                file = self.folder/path
                raw = file.read_text()
                file.write_text(raw.replace(before, after))
                with self.assertRaises(ValueError):
                    evidence.readings('lifecycle', self.child, self.dest)
                file.write_text(raw)

    def test_reject_simulation_only_alternatives(self):
        for name, label in [('sqlite_completion', 'Reject'), ('sqlite_streams', 'CancelA')]:
            state = {k: False if k == 'charged' else 0 for k in evidence.FIELDS[name].split()}
            (self.folder/'linux.log').write_text(f'LINUX {label} {json.dumps(state)}\nThe test was successful.')
            with self.assertRaisesRegex(ValueError, 'unexpected Linux observation'):
                evidence.observations(name, self.folder)
