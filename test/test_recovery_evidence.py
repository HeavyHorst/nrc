import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

import recovery_evidence as evidence


def writes():
    rows = []
    for n, (op, tasks, assets, edges) in enumerate([
            (27, 2, 1, 1), (30, 2, 2, 1), (40, 2, 2, 2), (41, 2, 2, 1), (31, 2, 2, 1),
            (32, 2, 1, 1), (21, 2, 1, 1), (23, 2, 1, 1), (22, 1, 1, 1)], 1):
        row = [op, tasks, assets, edges, n+3, n]
        rows.extend([row, row+([1, 2, 1, 1] if n == 1 else [2])])
    rows.insert(2, rows[1])
    return rows+[[30, 1, 1, 1, 12, 9, 2]]


class RecoveryEvidence(unittest.TestCase):
    def test_gated_frames_are_not_interchangeable(self):
        self.assertEqual(evidence.project([evidence.SEND], [[1, 30, 1]]), [[1, 1]])
        with self.assertRaises(ValueError):
            evidence.project([evidence.HEAD, evidence.SEND], [[1, 30, 1], [1, 200, 1]])
        for raw in ([], [[1, 40, 1]], [[0, 30, 1]], [[1, 30, True]]):
            with self.assertRaises(ValueError):
                evidence.project([evidence.SEND], raw)

    def test_serialized_replies_reject_swapped_flags(self):
        for action, fields in [(evidence.CREATE, [1, 2, 2]), (evidence.LINK, [1, 1, 0])]:
            plan = [action, action]
            expected = [[1, *fields], [2, *fields]]
            self.assertEqual(evidence.project(plan, [[1, *fields, 0], [2, *fields, 1]]), expected)
            with self.subTest(action=action[0]), self.assertRaisesRegex(ValueError, 'replay flag'):
                evidence.project(plan, [[1, *fields, 1], [2, *fields, 0]])

    def test_mixed_results(self):
        rows = evidence.project(evidence.WRITES, writes())
        self.assertEqual(rows[2][-1], [1, 2, 1, 1])
        self.assertEqual(rows[-1][-1], [2])

    @unittest.skipUnless(os.getenv('NRC_TEST_TLC') == '1', 'requires real TLC')
    def test_match_and_audit(self):
        runner = subprocess.check_output(['bash', Path(__file__).with_name('fetch_specular_lite.sh')], text=True).strip()
        asset = {'traces/steps.json': [[0, 1], [1, 1, 1], [1, 1, 1], [1, 1], [1, 1, 1], [1, 1]],
                 'traces/writes.json': writes()}
        browser = {'original.json': [[1, 1, 1, 0, 1], [1, 1, 1, 1]],
                   'steps.json': [[0, 0, 0, 1], [0, 1, 0], [0, 1, 1], [404, 1, 0, 0], [1, 0],
                                  [500, 1, 0, 1], [500, 1, 0, 1], [1, 200, 1], [1, 30, 1], [2, 200, 1],
                                  [2, 30, 1], [1, 1, 1], [1, 1, 2, 2, 0], [1, 40, 1, 0], [2, 1, 2, 2, 1],
                                  [2, 40, 1, 0], [1, 1, 1, 0, 0], [2, 1, 1, 0, 1], [1, 0], [0, 1], [1, 1, 2]]}
        for name, area, files, count in [('asset_recovery', 'asset_recovery', asset, 6),
                                         ('browser_storage', 'browser_recovery', browser, 18)]:
            with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp:
                dest = Path(tmp)
                spec = dest/'spec'
                shutil.copytree(Path(__file__).parent/'model_check'/area/'spec', spec)
                for path, rows in files.items():
                    (dest/path).parent.mkdir(exist_ok=True)
                    (dest/path).write_text(json.dumps(rows))
                child = dict(recovery_evidence=evidence.match(name, runner, spec, dest))
                actions = evidence.readings(name, child, dest)
                self.assertEqual(len(actions), count)
                if name == 'asset_recovery':
                    self.assertEqual(actions['MC.Commit']['traces'], ['traces/steps.json[1]'])
                    changes = [('steps', 0, 'keyed', 1), ('steps', 3, 'crashes', 0), ('steps', 6, 'prior', 0),
                               ('writes', 0, 'extra', 0), ('writes', 1, 'result', [1]),
                               ('writes', 20, 'receipts', [[1, 2, 1, 1]]+[[2]]*7+[[3]])]
                else:
                    control = child['recovery_evidence']['local_steps_send_before_head']
                    self.assertTrue(control['exhausted'])
                    control['distinct'] += 1
                    with self.assertRaisesRegex(ValueError, 'control statistics'):
                        evidence.readings(name, child, dest)
                    control['distinct'] -= 1
                    self.assertNotIn('BrowserStorage.Finish', actions)
                    self.assertEqual(actions['BrowserStorage.Link']['traces'], ['steps.json[16]', 'steps.json[17]'])
                    changes = [('original', 2, 'links', 0), ('steps', 0, 'pending', 0), ('steps', 3, 'snapshot', []),
                               ('steps', 8, 'synced', False), ('steps', 9, 'sent', [True]), ('steps', 21, 'done', [1])]
                for stem, index, key, value in changes:
                    trace = dest/f'local_{stem}.log.trace.json'
                    original = trace.read_text()
                    data = json.loads(original)
                    witness = data['counterexample']
                    witness['state'][index][1]['s'][key] = value
                    # Keep every endpoint connected so only the model checks can reject this.
                    for i, edge in enumerate(witness['action']):
                        edge[0], edge[2] = witness['state'][i:i+2]
                    trace.write_text(json.dumps(data))
                    with self.subTest(stem=stem, key=key), self.assertRaisesRegex(ValueError, 'witness state'):
                        evidence.readings(name, child, dest)
                    trace.write_text(original)
                trace = dest/'local_steps.log.trace.json'
                data = json.loads(trace.read_text())
                data['counterexample']['action'][1][0][0] = 999
                trace.write_text(json.dumps(data))
                with self.assertRaises(ValueError):
                    evidence.readings(name, child, dest)
