"""Check runner budgets and mutation verdicts without launching a browser or server."""
from argparse import Namespace
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import MagicMock, patch

import run_tear_campaign as tear


class TearCampaignTests(unittest.TestCase):
    def setUp(self):
        self.args = Namespace(server=Path('server'), test='task-reconnect', seed=37,
                              seconds=None, runs=None, replay=None, shrink=None,
                              plant_bug=False, fixed=False, twice=False, audit=False)
        self.passed = dict(testId=self.args.test, operation='test', status='pass', verdict='pass',
                           failure=None, masked=False, bug=None, totalSteps=16, runs=5, passed=5,
                           failedRuns=0, timeBudgetReached=False)

    def run_campaign(self, report, expected_code):
        with tempfile.TemporaryDirectory() as tmp, patch.object(tear, 'subprocess') as processes, \
                patch.object(tear, 'local_server') as server, patch.object(tear, 'stop'), patch('builtins.print'):
            fixture = MagicMock()
            fixture.poll.return_value = None
            server.return_value.__enter__.return_value = fixture, {}
            processes.Popen.return_value.wait.return_value = 0
            if report is not None:
                (Path(tmp) / 'task-reconnect.json').write_text(json.dumps(report) if isinstance(report, dict) else report)
            self.assertEqual(tear.campaign(self.args, tmp, Path(tmp)), expected_code)
            return processes.Popen.call_args.args[0]

    def test_zero_exit_needs_complete_passing_report(self):
        for report in (None, '{', '[]', {}, dict(self.passed, masked=True), dict(self.passed, totalSteps=0),
                       dict(self.passed, testId='other'), dict(self.passed, operation='replay'),
                       dict(self.passed, runs=4, passed=4), dict(self.passed, passed=4, failedRuns=1),
                       dict(self.passed, verdict='unknown'), dict(self.passed, failure={})):
            with self.subTest(report=report):
                self.run_campaign(report, 1)
        self.args.seconds = 10
        self.run_campaign(self.passed, 1)
        self.run_campaign(dict(self.passed, timeBudgetReached=True, runs=0, passed=0), 1)

    def test_replay_checks_token_and_repeatability(self):
        self.args.replay = 'token'
        report = dict(self.passed, operation='replay', token='token', replays=1, identical=None,
                      staleToken=False, reproducedFailure=False)
        self.run_campaign(report, 0)
        self.args.twice = True
        self.run_campaign(report, 1)
        report.update(replays=2, identical=True)
        self.run_campaign(report, 0)
        for change in (dict(token='other'), dict(staleToken=True), dict(identical=False), dict(reproducedFailure=True)):
            self.run_campaign(dict(report, **change), 1)

    def test_trial_limits(self):
        for seconds, runs, expected in [(None, None, 5), (900, None, 1_000_000), (900, 7, 7)]:
            with self.subTest(seconds=seconds, runs=runs):
                self.args.seconds, self.args.runs = seconds, runs
                cmd = self.run_campaign(dict(self.passed, timeBudgetReached=bool(seconds)), 0)
                self.assertEqual(cmd[cmd.index('--runs') + 1], str(expected))
                if seconds:
                    self.assertEqual(cmd[cmd.index('--time') + 1], '900s')
                else:
                    self.assertNotIn('--time', cmd)

    def test_audit_requires_the_expected_failure_and_a_clean_control(self):
        name = 'note-revisions'
        failure = dict(kind=dict(kind='assert', phase='reply'), replayToken='abc',
                       origin=dict(property=name, verdict='assert',
                                   operator='assert:note cache, list and open preview@/detail'))
        search = dict(testId=name, masked=False, bug='deleted-preview', totalSteps=1,
                      operation='test', status='fail', verdict='fail', failure=failure)
        self.assertEqual(tear.classify(name, 'search', 1, search, None), 'matched')
        self.assertEqual(tear.classify(name, 'search', -11, search, None), 'unexpected-failure')
        other = dict(failure, origin=dict(failure['origin'], operator='assert:note cache, list and open preview@/row'))
        self.assertEqual(tear.classify(name, 'search', 1, dict(search, failure=other), None), 'unexpected-failure')
        passed = dict(search, status='pass', verdict='pass', failure=None)
        self.assertEqual(tear.classify(name, 'search', 0, passed, None), 'survived')

        replay = dict(search, operation='replay', token='abc', replays=2, identical=True,
                      reproducedFailure=True, staleToken=False)
        self.assertEqual(tear.classify(name, 'replay', 1, replay, 'abc'), 'matched')
        self.assertEqual(tear.classify(name, 'replay', 1, replay, 'xyz'), 'invalid-replay')
        control = dict(replay, bug=None, status='pass', verdict='pass', failure=None, reproducedFailure=False)
        self.assertEqual(tear.classify(name, 'control', 0, control, 'abc'), 'detected')
        for change in [dict(staleToken=True), dict(identical=False), dict(replays=1), dict(masked=True),
                       dict(failure=failure), dict(bug='deleted-preview'), dict(totalSteps=0)]:
            with self.subTest(change=change):
                self.assertNotEqual(tear.classify(name, 'control', 0, dict(control, **change), 'abc'), 'detected')
