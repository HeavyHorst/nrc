"""Exercise change selection and suite reporting against disposable Git trees."""
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

from run_specular import ALL, CASES, EVIDENCE, affected, changes, command, history, inventory, plan, run, validate
from run_executor_model import sweep_evidence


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
        self.assertEqual(result['affected'], ['maintenance', 'monitoring'])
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
        self.assertEqual(set(EVIDENCE), ALL)
        self.assertEqual(plan('weekly', []).count('sqlite_executor'), 2)
        self.assertIn('--mutations', command('lifecycle', True))
        module = self.root/'test/model_check/new.tla'
        module.parent.mkdir()
        module.touch()
        with self.assertRaisesRegex(ValueError, 'new.tla'):
            inventory(self.root)

    def test_interval_evidence(self):
        # One long call overlaps the seven short calls. The latter touch but
        # never overlap, so swapping two of them violates real-time order.
        rows = [[1, 0, 10, 1]] + [[i, i, i+1, 1] for i in range(2, 9)]
        witness = dict(rows=rows, order=list(range(1, 9)), overlaps=7, pairs=28,
                       negative=dict.fromkeys(('guard','receipt','state','time'), dict(exhausted=True, distinct=1)))
        report = dict(intervals=dict(optimisticRace=witness), replay=dict(witness_steps=1),
                      mutants={'guard': True}, search=dict(exhausted=True, distinct=1))
        validate('optimistic', report, True)
        witness['overlaps'] = 8
        with self.assertRaisesRegex(ValueError, 'coverage'):
            validate('optimistic', report, True)
        witness['overlaps'] = 7
        witness['order'][1:3] = [3, 2]
        with self.assertRaisesRegex(ValueError, 'order'):
            validate('optimistic', report, True)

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
        self.assertEqual(changes(self.root, base)['affected'], ['maintenance', 'monitoring'])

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

    def test_asymmetric_sweeps_require_a_duration_margin(self):
        logs = [[], [], [], []]
        for i in range(1, 10):
            for q in range(1, 5):
                seq = 100*q+i
                window = 3 if q % 2 else 2
                logs[2+(q-1)%2].append(dict(op='enqueue', sequence=seq, stop=100*(i+1-window)+70))
                start = 100*(i+1) + (30 if q%2 == 0 else 0)
                logs[(q-1)//2].append(dict(sequence=seq, counter=1, start=start, stop=start+(11 if q == 1 else 10)))
        self.assertEqual(sweep_evidence('asymmetric', logs)['slower_writer'], 0)
        for visit in logs[0][2:8:2]:
            visit['stop'] = visit['start'] + 20
        self.assertEqual(sweep_evidence('asymmetric', logs)['slower_writer'], 3)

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
        report['model_mutations'].update(Drain=dict(cycle='Drain'), Capacity=dict(invariant='Capacity'),
                                         Restored=dict(action='Restored'))
        report['trace_negatives'].extend(['Search_loaded_shutdown_credits', 'Search_loaded_shutdown_wrong_lane'])
        for name, evidence in [('four_queues', {}), ('asymmetric', dict(slower_writer=3)),
                               ('full_ports', dict(retries=24)), ('loaded_shutdown', dict(after_close=12, persisted=18))]:
            report['cases'][name] = dict(case, sweeps=dict(overlaps=2, **evidence))
            report['trace_negatives'].append(f'Search_{name}_altered')
        for name in CASES['fairness'][:4]:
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
        for name, field in [('four_queues', 'overlaps'), ('asymmetric', 'slower_writer'), ('full_ports', 'retries'),
                            ('loaded_shutdown', 'after_close'), ('loaded_shutdown', 'persisted')]:
            evidence = report['cases'][name]['sweeps']
            evidence[field] -= 1
            with self.assertRaisesRegex(ValueError, 'sweep'):
                validate('fairness', report, False)
            evidence[field] += 1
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
            self.assertEqual(report['jobs']['monitoring']['evidence_class'], 'projected-scenario')
            self.assertEqual(report['jobs']['sqlite_executor']['evidence_class'], 'interval-linearization')
            for name in ('sqlite_crash', 'lifecycle'):
                self.assertEqual(report['jobs'][name]['evidence_class'], 'serial-observation')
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
