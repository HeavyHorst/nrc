"""Exercise change selection and suite reporting against disposable Git trees."""
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

from run_specular import ALL, CASES, affected, changes, command, history, inventory, plan, run, validate


class SuiteTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.reports = Path(tmp.name)
        self.root = self.reports / 'checkout'
        self.root.mkdir()
        self.git('init', '-q')
        self.source = self.root / 'sqlite_monitoring.odin'
        self.source.write_text('UPDATE incidents SET state = 1')
        self.runner = self.root / 'test/run_monitor_model.py'
        self.runner.parent.mkdir()
        self.runner.write_text('''import json, subprocess, sys
from pathlib import Path
dest = Path(sys.argv[-1])
dest.mkdir()
def rev(ref):
    return subprocess.check_output(['git', 'rev-parse', ref], text=True).strip()
search = dict(exhausted=True, distinct=4)
report = dict(status='passed', campaign='monitoring', commit=rev('HEAD'), tree=rev('HEAD^{tree}'),
              replays={str(i): dict(witness_steps=2) for i in range(13)}, search=search,
              stages=dict.fromkeys(['Commit', 'Lease', 'Overflow', 'Race'], search),
              mutants=dict(fault=dict(witness_steps=3)), negative=dict(receipt=search))
(dest/'summary.json').write_text(json.dumps(report))
''')
        self.commit()

    def git(self, *args):
        return subprocess.check_output(['git', *args], cwd=self.root, text=True).strip()

    def commit(self):
        self.git('add', '.')
        self.git('-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'fixture')

    def test_selection(self):
        self.source.unlink()
        (self.root/'sqlite_monitoring_control.odin').write_text('queue_push(C_Update)')
        result = changes(self.root, 'HEAD')
        self.assertEqual(result['affected'], ['monitoring'])
        self.assertIn('SQL write', result['review'][self.source.name])
        self.assertEqual(result['review']['sqlite_monitoring_control.odin'], ['protocol', 'queue'])
        self.assertEqual(affected('monitoring_assets.odin'), ALL)
        self.assertEqual(affected('dm_handlers.odin'), ALL)
        (self.root/'new.odin').touch()
        self.assertEqual(set(changes(self.root, 'HEAD')['affected']), ALL)
        self.assertIn('recovery', affected('test/model_check/duplex/harness/duplex.odin'))
        self.assertIn('backup', affected('test/model_check/cli_recovery/proxy_test.go.in'))
        self.assertFalse(affected('docs/TEST_MATRIX.md'))

    def test_profiles_and_inventory(self):
        self.assertEqual(set(plan('nightly', [])), ALL)
        self.assertEqual(plan('weekly', []).count('sqlite_executor'), 2)
        self.assertIn('--mutations', command('lifecycle', True))
        module = self.root/'test/model_check/new.tla'
        module.parent.mkdir()
        module.touch()
        with self.assertRaisesRegex(ValueError, 'new.tla'):
            inventory(self.root)

    def test_baseline(self):
        first = self.git('rev-parse', 'HEAD')
        self.source.unlink()
        self.commit()
        second = self.git('rev-parse', 'HEAD')
        for i, (profile, status, clean) in enumerate([('nightly', 'passed', True), ('weekly', 'failed', True),
                                                       ('nightly', 'passed', False), ('focused', 'passed', True)]):
            folder = self.reports / str(i)
            folder.mkdir()
            old = dict(suite='nrc-specular', profile=profile, requested_profile=profile, clean=clean,
                       status=status, commit=second if i else first, jobs={k: dict(status=status) for k in ALL})
            (folder/'summary.json').write_text(json.dumps(old))
        base, previous = history(self.root, self.reports, 'weekly', None)
        self.assertEqual(base, first)
        self.assertNotIn('lifecycle', previous)
        self.assertEqual(changes(self.root, base)['affected'], ['monitoring'])

    def test_incomplete_evidence(self):
        search = dict(exhausted=True, distinct=17)
        model = dict(validated=6, model=search, hunt=search)
        report = dict(models=dict(lifecycle=model), options=dict(mutations=True))
        with self.assertRaisesRegex(ValueError, 'mutation'):
            validate('lifecycle', report, True)
        search['exhausted'] = False
        with self.assertRaisesRegex(ValueError, 'incomplete'):
            validate('lifecycle', report, True)
        with self.assertRaises(KeyError):
            validate('monitoring', dict(histories=3), False)

    def test_linux_gates(self):
        search = dict(exhausted=True, distinct=9)
        case = dict(replay='accepted', exploration=search)
        report = dict(cases=dict.fromkeys(CASES['fairness'], case), hunt=dict(safety=search),
                      model_mutations=dict(Bound=dict(witness_steps=4), Progress=dict(cycle='Progress')))
        with self.assertRaisesRegex(KeyError, 'liveness'):
            validate('fairness', report, False)
        report['hunt']['liveness'] = search
        report['contention'] = dict(target_met=True, attempts=20, overlapping=4, outcomes=['peer_service'])
        report['trace_negatives'] = ['Search_rolling_'+op for op in ('receive', 'release', 'enqueue', 'credits')]
        rolling = report['cases']['rolling'] = dict(case, paired_releases=12, overlapping_releases=3,
                                                   shared_service=[2, 8, 7, 3])
        for name in CASES['fairness'][:-1]:
            report['cases']['contended_' + name] = dict(replay='ok', focused_pairs=5, focused_overlaps=1, peer_visits=0)
            report['trace_negatives'].append(f'Search_contended_{name}_contention')
        with self.assertRaisesRegex(ValueError, 'contention coverage'):
            validate('fairness', report, False)
        first = report['cases']['contended_group_first']
        del first['peer_visits']
        with self.assertRaisesRegex(KeyError, 'peer_visits'):
            validate('fairness', report, False)
        first['peer_visits'] = 1
        validate('fairness', report, False)
        for field, bad in [('overlapping_releases', 2), ('shared_service', [2, 8, 1, 3])]:
            previous = rolling[field]
            rolling[field] = bad
            with self.assertRaisesRegex(ValueError, 'rolling'):
                validate('fairness', report, False)
            rolling[field] = previous
        report['cases']['contended_group_first']['focused_overlaps'] = 0
        with self.assertRaisesRegex(ValueError, 'contention coverage'):
            validate('fairness', report, False)
        report['cases'] = dict.fromkeys(CASES['group_commit'], case)
        with self.assertRaisesRegex(ValueError, 'model mutation'):
            validate('group_commit', report, False)
        report['model_mutations'] = dict(AtomicResults=dict(witness_steps=2))
        with self.assertRaisesRegex(ValueError, 'implementation mutation'):
            validate('group_commit', report, False)
        with self.assertRaisesRegex(ValueError, 'pair coverage'):
            validate('sqlite_executor', dict(transactions=dict(pairs=dict(target_met=False))), False)
        with self.assertRaisesRegex(ValueError, 'contention coverage'):
            tx = dict(pairs=dict(target_met=True), contended=dict(target_met=False))
            validate('sqlite_executor', dict(transactions=tx), False)

    def test_evidence(self):
        def execute(code):
            self.assertEqual(run(self.root, self.reports, 'weekly', None, ['monitoring']), code)
            report = json.loads(sorted(self.reports.glob('*/summary.json'))[-1].read_text())
            self.assertEqual(report['profile'], 'focused')
            self.assertTrue(report['baseline_missing'])
            return report['jobs']['monitoring']
        first = self.git('rev-parse', 'HEAD')
        self.assertEqual(execute(0)['metrics']['histories'], 13)
        self.source.unlink()
        self.assertIn('snapshot', execute(1)['error'])
        self.runner.write_text(self.runner.read_text()+'sys.exit(7)\n')
        self.commit()
        failed = execute(1)
        self.assertEqual(failed['exit'], 7)
        self.assertEqual(failed['last_pass'], first)
        self.runner.write_text('')
        self.assertIn('summary.json', execute(1)['error'])
