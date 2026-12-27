"""Regression checks for the Pressure change gate and real TLC views."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from campaign_report import snapshot_index
import incremental_model as inc


ROOT = Path(__file__).resolve().parent.parent


def git(*args, env=None):
    return subprocess.check_output(['git', *args], cwd=ROOT, env=env, text=True)


def pressure():
    # Fixture for the integration boundary only. The campaign supplies actual
    # Go observations, never this loop, to run().
    rows = []
    admitted = 0
    for done in range(0, 112, 32):
        while admitted < min(done+48, 112):
            admitted += 1
            rows.append([1, admitted, admitted-done])
        if not done:
            rows.append([2, 48, 48])
        count = min(32, 112-done)
        rows.append([4, done+1, count, 17 if done == 32 else 0])
        for i in range(done+1, done+count+1):
            rows.append([6, 49, 31] if i == 49 else [5, i, i-1-int(i>49)])
            if i == 1:
                admitted += 1
                rows.append([3, 49, 48])
    return rows + [[7, 111, 0]]


class IncrementalTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dest = Path(tmp.name)
        (self.dest/'pressure.json').write_text(json.dumps(pressure()))
        self.current = dict(zip(inc.SOURCES, inc.BYTES)) | {inc.REFERENCE: inc.PRESSURE}

    def test_historical_slot_then_byte_changes(self):
        if git('rev-parse', '--is-shallow-repository').strip() == 'true':
            self.skipTest('requires NRC history')
        prior, fixed, byte = (inc.inputs(git, ref) for ref in
                              (inc.BEFORE, inc.FIX, '7b270184e7ab8e0d292c7069a6dd87463349935c'))
        change = inc.decision(prior, fixed)
        self.assertEqual(change['disposition'], 'MODEL_CHANGE_REQUIRED')
        self.assertIsNone(change['repair'])
        self.assertNotEqual(fixed[inc.EXECUTOR], byte[inc.EXECUTOR])
        self.assertNotEqual(fixed[inc.PROBE], byte[inc.PROBE])
        self.assertEqual(inc.decision(fixed, byte)['disposition'], 'NO_MODEL_CHANGE')

    def test_unknown_caller_or_mismatched_fixture_requires_review(self):
        for path in ('worker.odin', 'test/e2e/maintenance_load_test.go', 'test/maintenance_load.py'):
            with self.subTest(path=path):
                unknown = self.current | {path: 'unreviewed'}
                self.assertEqual(inc.decision(self.current, unknown)['disposition'], 'REVIEW_REQUIRED')
                self.assertEqual(inc.decision(unknown, self.current)['disposition'], 'REVIEW_REQUIRED')
        slots = dict(zip(inc.SOURCES, inc.SLOTS))
        mixed = self.current | {inc.PROBE: slots[inc.PROBE]}
        self.assertEqual(inc.decision(self.current, mixed)['disposition'], 'REVIEW_REQUIRED')

    def test_repair_is_not_source_change(self):
        for stale in (False, True):
            old = self.current.copy()
            if stale:
                old[inc.REFERENCE] = inc.OLD_PRESSURE
            data = dict(pressure_inputs=[old, self.current], requested_profile='changed')
            result = inc.run(ROOT, self.dest, data)
            self.assertEqual(result['disposition'], 'NO_MODEL_CHANGE')
            self.assertEqual(bool(result['repair']), stale)
            self.assertNotIn('checks', result)
        (self.dest/'pressure.json').write_text(json.dumps(pressure()[:-1]))
        with self.assertRaisesRegex(ValueError, 'fresh Pressure'):
            inc.run(ROOT, self.dest, data)

    def test_unknown_worker_requires_review_and_checks_snapshot(self):
        new = self.current | {inc.WORKER: 'unreviewed', inc.SPEC+'Update.tla': 'other'}
        old = new | self.current
        self.assertEqual(inc.decision(old, new)['disposition'], 'REVIEW_REQUIRED')
        with self.assertRaisesRegex(ValueError, 'changed since snapshot: Update.tla'):
            inc.run(ROOT, self.dest, dict(pressure_inputs=[old, new], requested_profile='changed'))

    @unittest.skipUnless(os.getenv('NRC_TEST_TLC') == '1', 'requires real TLC')
    def test_views_after_temporary_objects_are_removed(self):
        with tempfile.TemporaryDirectory() as scratch:
            _, tree, env = snapshot_index(ROOT, Path(scratch))
            new = inc.inputs(lambda *args: git(*args, env=env), tree)
        old = dict(zip(inc.SOURCES, inc.ORIGINAL)) | {inc.REFERENCE: inc.OLD_PRESSURE}
        result = inc.run(ROOT, self.dest, dict(pressure_inputs=[old, new], requested_profile='changed'))
        self.assertEqual(result['disposition'], 'MODEL_CHANGE_REQUIRED')
        checks = result['checks']
        for view in inc.VIEWS:
            self.assertTrue(checks[view]['exhausted'])
        self.assertLess(checks['Focus']['distinct'], checks['Full']['distinct'])
        self.assertEqual(checks['late'], dict(invariant='FirstRelease', witness_steps=52))
        self.assertEqual(checks['strict'], dict(action='Discharge'))
        self.assertEqual(checks['wrong_page'], dict(invariant='PageOrder', witness_steps=115))
        self.assertEqual(checks['coverage']['refill'], 31)

        folder = self.dest/'incremental'
        names = ('FullReach', 'FocusReach', 'OpenReach', 'late', 'strict', 'wrong_page')
        witnesses = [inc.events(folder, name) for name in names]
        with self.assertRaisesRegex(ValueError, 'missed burst'):
            inc.coverage(*witnesses[:2], witnesses[0], *witnesses[3:])
        with self.assertRaisesRegex(ValueError, 'first refill'):
            inc.coverage(*witnesses[:4], witnesses[4][:-1], witnesses[5])
        with self.assertRaisesRegex(ValueError, 'second dispatch'):
            inc.coverage(*witnesses[:5], witnesses[0][:115])


if __name__ == '__main__':
    unittest.main()
