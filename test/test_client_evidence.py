import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

import client_evidence as evidence


def comment():
    key = list(range(16))
    return dict(observation=[4], events=[30, 140, 2, 3, 30, 186], journalSteps=[
        dict(op='setItem', count=1, stored=key), dict(op='send', count=1, stored=key, key=key, correlation=7),
        dict(op='reopened', count=1, stored=key), dict(op='restore', count=1, stored=key, key=key),
        dict(op='send', count=1, stored=key, key=key, correlation=8),
        dict(op='replay', count=1, stored=key, opcode=186, originOpcode=30, correlation=8),
        dict(op='removeItem', count=0, stored=None)])


def task():
    return [['published', 1, 0, 101, 1, 0, 0, 1, 14], ['request', 1, 1, 101, 1, 0, 0],
            ['heldAck', 1, 1, 202, 1, 1, 1], ['killed', 1, 1, 202, 1, 1, 1],
            ['edited', 1, 1, 303, 1, 1, 1], ['returned', 0, 0, 303, 1, 1, 1]]


class ClientEvidence(unittest.TestCase):
    def test_retry_wire_identity_independent_of_saved_slot(self):
        row = comment()
        row['journalSteps'][4]['key'] = [7]*16
        with self.assertRaises(ValueError):
            evidence.browser_rows(row)
        row = comment()
        row['journalSteps'].pop(2)
        with self.assertRaises(ValueError):
            evidence.browser_rows(row)

    def test_finish_requires_correlated_replay_before_removal(self):
        self.assertEqual(evidence.browser_rows(comment())[5], [1, 1, 186])
        for change in [dict(count=0, stored=None), dict(stored=[7]*16), dict(correlation=7),
                       dict(originOpcode=40), dict(opcode=140)]:
            row = comment()
            row['journalSteps'][5].update(change)
            with self.subTest(change=change), self.assertRaises(ValueError):
                evidence.browser_rows(row)
        row = comment()
        steps = row['journalSteps']
        steps[5], steps[6] = steps[6], steps[5]
        with self.assertRaises(ValueError):
            evidence.browser_rows(row)

    def test_task_revision_not_derived_from_phase(self):
        steps = task()
        steps[4][3] = steps[3][3]
        self.assertEqual([r[2] for r in evidence.cli_rows(steps)[:-1]], [1, 1, 2, 2, 2])
        steps.reverse()
        with self.assertRaises(ValueError):
            evidence.cli_rows(steps)

    @unittest.skipUnless(os.getenv('NRC_TEST_TLC') == '1', 'requires real TLC')
    def test_match_and_audit(self):
        runner = subprocess.check_output(['bash', Path(__file__).with_name('fetch_specular_lite.sh')], text=True).strip()
        for name, file, raw, expected in [
            ('browser_recovery', 'traces.json', [None]*4+[comment()], 'Save Create Restart Resume Finish'),
            ('cli_recovery', 'journal.json', task(), 'Checkpoint Execute Crash Peer Finish'),
        ]:
            with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp:
                dest = Path(tmp)
                spec = dest/'spec'
                shutil.copytree(Path(__file__).parent/'model_check'/name/'spec', spec)
                (dest/file).write_text(json.dumps(raw))
                block = evidence.match(name, runner, spec, dest)
                child = dict(client_evidence=block)
                actions = evidence.readings(name, child, dest)
                self.assertEqual([a.split('.')[1] for a in actions], expected.split())
                if name == 'browser_recovery':
                    self.assertTrue(block['journal_earlyRemoval']['exhausted'])
                    self.assertEqual(actions['MC.Finish']['traces'], [f'traces.json[4].journalSteps[{i}]' for i in (4, 5, 6)])
                else:
                    self.assertNotIn('Recovery.Publish', actions)
                    self.assertEqual(actions['Recovery.Checkpoint']['traces'], ['journal.json[1]'])
                (dest/'journal.tla').write_text('Missing == FALSE')
                with self.assertRaises(ValueError):
                    evidence.readings(name, child, dest)
