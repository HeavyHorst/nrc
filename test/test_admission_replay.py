"""Regression checks for the TLC-to-worker bridge, without an Odin build."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import admission_replay as replay
from model_hunts import bfs


class AdmissionReplayTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name)
        self.trace = self.work / 'saturation.log.trace.json'
        states = [[1, dict(used=48, phase='tick')], [2, dict(used=48, phase='drain')],
                  [3, dict(used=16, phase='refill')]]
        edges = [[states[i], dict(name=name, location=dict(module='Admission')), states[(i+1) % 3]]
                 for i, name in enumerate(['Tick', 'Drain', 'Refill'])]
        self.trace.write_text(json.dumps(dict(vars=['used', 'phase'], counterexample=dict(state=states, action=edges))))

    @unittest.skipUnless(os.getenv('NRC_TEST_TLC') == '1', 'requires real TLC')
    def test_refill_exclusion_fails_on_both_historical_workers(self):
        runner = subprocess.check_output(['bash', replay.ROOT/'test/fetch_specular_lite.sh'], text=True).strip()
        model = self.work/'Admission.tla'
        model.write_bytes((replay.ROOT/'test/model_check/maintenance/spec/Admission.tla').read_bytes())
        for case, constants, steps in [('slots', 'BytePressure = FALSE FrameReserve = FALSE RetryOnRelease = FALSE', 2),
                                       ('bytes', 'BytePressure = TRUE FrameReserve = TRUE RetryOnRelease = TRUE', 3)]:
            cfg = f'INIT Init\nNEXT Next\nCONSTANTS {constants}\nINVARIANT NoRefill\n'
            result = bfs(runner, model, cfg, self.work, case, 'NoRefill')
            self.assertEqual(result['witness_steps'], steps)

    def test_reject_disconnected_cycle_with_correct_counts(self):
        self.assertEqual(len(replay.schedule(self.trace, 'slots')), 7)
        trace = json.loads(self.trace.read_text())
        trace['counterexample']['action'][-1][2][1]['phase'] = 'drain'
        self.trace.write_text(json.dumps(trace))
        with self.assertRaisesRegex(ValueError, 'transition 3'):
            replay.schedule(self.trace, 'slots')

    def test_require_both_refills_and_no_early_admission(self):
        steps = replay.schedule(self.trace, 'slots')
        log = self.work / 'worker.log'
        good = '''ADMISSION 0 Init 48 0 0 0 0
ADMISSION 0 Tick 48 0 1 1 0
ADMISSION 0 Drain 16 32 1 1 0
ADMISSION 0 Refill 48 32 1 1 0
ADMISSION 0 Tick 48 32 2 1 0
ADMISSION 0 Drain 16 64 2 1 0
ADMISSION 0 Refill 48 64 2 1 0'''
        log.write_text(good)
        self.assertEqual(len(replay.observations(log, steps, 'slots', False)), 7)
        for bad in (good.rsplit('\n', 1)[0], good.replace('16 64 2 1 0', '17 64 2 0 1')):
            log.write_text(bad)
            with self.assertRaisesRegex(ValueError, 'transitions'):
                replay.observations(log, steps, 'slots', False)

    @patch('admission_replay.pinned_hegel', return_value='unused')
    def test_failed_mutant_build_is_not_evidence_and_restores_source(self, _):
        worker = self.work / 'worker_db.odin'
        original = 'if retry do worker_db_submit_monitor_maintenance()'
        worker.write_text(original)
        (self.work / 'workspace_db').mkdir()
        (self.work / 'workspace_db/executor_linux.odin').touch()

        def build(args, stdout, **kwargs):
            if worker.read_text() != original:
                return subprocess.CompletedProcess(args, 1)
            stdout.write('ADMISSION 0 Init 48 0 0 0 0\nADMISSION 0 Tick 48 0 1 1 0\n'
                         'ADMISSION 0 Drain 48 1 1 0 1\nFinished 1 test in 1s. The test was successful.\n')
            test = dict(name=replay.TEST, success=True, fail_reason=None)
            (self.work / 'slot_worker.json').write_text(json.dumps(dict(total=1, success=1, packages=dict(main=[test]))))
            return subprocess.CompletedProcess(args, 0)

        with patch('admission_replay.subprocess.run', side_effect=build), self.assertRaisesRegex(ValueError, 'no_retry.log'):
            replay.replay(self.work, self.work, {})
        self.assertEqual(worker.read_text(), original)


if __name__ == '__main__':
    unittest.main()
