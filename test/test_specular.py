"""Exercise change selection and suite reporting against disposable Git trees."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from executor_reference import accepts
from property_sources import contracts
from run_specular import (ALL, CASES, EVIDENCE, affected, changes, check_actions, check_progress,
                          command, diagnose, findings, history, inventory, plan, property_changes, run, validate,
                          weekly_receipt)
from run_executor_model import replay_archive, sweep_evidence, wake_pairs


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
        # This disposable child exercises suite bookkeeping, not a TLC installation.
        self.enterContext(patch('run_specular.run_monitor_model.recheck'))
        self.enterContext(patch('run_specular.real_coverage.monitor_readings', return_value={}))
        self.enterContext(patch('storage_evidence.proven', return_value={}))
        self.runner.write_text('''import json, subprocess, sys
from pathlib import Path
dest = Path(sys.argv[-1])
dest.mkdir()
def rev(ref):
    return subprocess.check_output(['git', 'rev-parse', ref], text=True).strip()
search = dict(exhausted=True, distinct=4)
interval = dict(rows=[[1,1,4], [2,2,5], [1,6,8], [2,7,9], [3,10,11]],
                order=[1,2,3,4,5], overlaps=2, pairs=8,
                negative=dict.fromkeys(['response','final','timing'], search))
def witness(inv):
    return dict(invariant=inv, witness_steps=2)
cases = 'monitor1 monitor2 monitor3 monitor4 lease1 lease2 overflow1 commit1 commit2 race1 race2 race3 race4'.split()
stages = ['Commit', 'Lease', 'Overflow', 'Race']
controls = ('missing conflict snapshot lease revision human actor value action relabel retire inherited truncated suffix receipt '
            'lease1_bad lease2_bad overflow1_bad commit1_bad commit2_bad race1_bad race3_bad race4_bad').split()
storage = {case+'_disk': witness('Missing') for case in cases} | {case+'_reject': search for case in cases}
for i, field in enumerate(['lease', 'receipt', 'queue', 'retired'], 1):
    storage[f'outbox{i}'] = witness('Missing')
    storage[f'outbox{i}_{field}'] = search
report = dict(status='passed', campaign='monitoring', commit=rev('HEAD'), tree=rev('HEAD^{tree}'),
              storage=storage,
              intervals=dict.fromkeys(['incident3', 'incident4'], interval),
              replays=dict.fromkeys(cases, witness('Missing')), search=search,
              stages=dict.fromkeys(stages, search), negative=dict.fromkeys(controls, search),
              hunts=dict.fromkeys(stages, witness('Hunt')) | {k:witness(k) for k in ('NoEarly','NoLate','RunFirst')},
              mutants=dict.fromkeys(stages, witness('Safety')) | dict(premature=witness('Threshold'), lost=witness('Accounting'),
                  duplicate=witness('Accounting'), wrong_end=witness('FIFO'), re_retire=witness('Removed')))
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

    def test_replay_action_must_have_an_accepted_observation(self):
        actions = dict.fromkeys(('write', 'attempt', 'publish', 'receive', 'release', 'close', 'check'), 1)
        report = dict(cases={'bytes': dict(replay='ok', actions=actions)},
                      coverage=dict(reached=7, denominator=7, sampled=7, missing=[]))
        check_actions('admission', report)
        actions['write'] = 0
        report['cases']['failed'] = dict(replay=False, actions={'write': 1})
        with self.assertRaisesRegex(ValueError, 'write'):
            check_actions('admission', report)

    def test_later_receive_cannot_replace_a_stream_wake(self):
        writer = [dict(op='publish', job=1)]
        worker = []
        for t in (0, 10):
            writer.extend([dict(op='consume', more=True, stop=t+2), dict(op='publish', job=1, start=t+3, stop=t+5)])
            worker.extend([dict(op='release', more=True, found=True, stop=t+1, point_start=t+3, point_stop=t+4),
                           dict(op='receive', job=1, start=t+6)])
        worker.append(dict(op='disconnect', job=1, counter=3))
        logs = [writer, [], worker]
        self.assertEqual(len(wake_pairs('stream_return', 0, logs, {})), 2)
        worker[2]['found'] = False
        with self.assertRaisesRegex(ValueError, 'Missing stream wake'):
            wake_pairs('stream_return', 0, logs, {})

    def test_progress_requires_raw_evidence(self):
        fair = [dict(mode=i, properties=['Returns', 'Complete'], exhausted=True, distinct=42) for i in range(6)]
        evidence = dict(fair=fair, reachability=dict(mode=4, invariant='Unreachable', witness_steps=13),
                        starvation=dict(mode=4, cycle='Progress', stalled='Release(1)', witness_steps=13))
        fair[4]['properties'].append('Progress')
        with self.assertRaises(FileNotFoundError):
            check_progress('admission', evidence, self.reports)
        (self.reports/'progress_fair_0.log.run.json').write_text('{"command":[],"exit_code":0}')
        (self.reports/'progress_fair_0.cfg').write_text('CONSTANT Mode = 0\nSPECIFICATION Fair\n')
        with self.assertRaisesRegex(ValueError, 'progress configuration'):
            check_progress('admission', evidence, self.reports)

    def test_incremental_contracts(self):
        cfg = self.root/'test/model_check/sqlite_executor/spec/MC.cfg'
        cfg.parent.mkdir(parents=True)
        cfg.write_text('INVARIANTS WriterHold Terminal\n')
        cfg.with_name('Other.cfg').write_text('INVARIANT WriterHold\n')
        cfg.with_name('Trace.tla').touch()
        self.commit()
        cfg.write_text('INVARIANT Terminal\nPROPERTY Progress\n')
        review = changes(self.root, 'HEAD')['model_review']
        path = cfg.relative_to(self.root)
        self.assertEqual(review['sqlite_executor']['removed'], [f'{path}:invariant:WriterHold'])
        self.assertEqual(review['sqlite_executor']['added'], [f'{path}:property:Progress'])
        self.assertEqual(review['sqlite_crash']['removed'], [])
        self.assertIn(str(path.with_name('Trace.tla')), review['sqlite_crash']['modules'])

    def test_repair_needs_explicit_resolution_and_both_weekly_runs(self):
        original = self.runner.read_text()
        broken = original + 'sys.exit(7)\n'
        self.runner.write_text(broken)
        self.commit()
        self.assertEqual(run(self.root, self.reports, 'nightly', None, ['monitoring']), 1)
        fid, = findings(self.reports)
        repair = dict(id=fid, resolution='model-repaired', reason='correct the monitor replay')
        (self.root/'README.md').touch()
        with self.assertRaisesRegex(ValueError, 'implementation inputs'):
            run(self.root, self.reports, 'repair', None, None, dict(repair, resolution='fixed'))
        self.source.write_text('SELECT 1')
        self.commit()
        with self.assertRaisesRegex(ValueError, 'model inputs'):
            run(self.root, self.reports, 'repair', None, None, repair)
        self.runner.write_text(original + 'if dest.name.endswith("_repeat"): sys.exit(7)\n')
        self.commit()
        self.assertEqual(run(self.root, self.reports, 'repair', None, None, repair), 1)
        self.assertEqual(findings(self.reports)[fid]['status'], 'open')
        self.runner.write_text(original)
        self.commit()
        self.assertEqual(run(self.root, self.reports, 'weekly', None, ['monitoring']), 0)
        self.assertEqual(findings(self.reports)[fid]['status'], 'open')
        self.assertEqual(run(self.root, self.reports, 'repair', None, None, repair), 0)
        self.assertEqual(findings(self.reports)[fid]['status'], 'model-repaired')
        self.runner.write_text(broken)
        self.commit()
        self.assertEqual(run(self.root, self.reports, 'nightly', None, ['monitoring']), 1)
        events = findings(self.reports)[fid]['history']
        self.assertEqual([e['status'] for e in events], ['open', 'open', 'model-repaired', 'open'])
        self.assertEqual(events[2]['repair']['reason'], repair['reason'])

    @patch('run_specular.contracts', return_value={})
    def test_property_review_repeats_the_original_comparison(self, _contracts):
        model = self.root/'test/model_check/monitoring/spec/Monitor.tla'
        model.parent.mkdir(parents=True)
        model.write_text('Check == TRUE')
        self.commit()
        base = self.git('rev-parse', 'HEAD')
        model.write_text('Check == FALSE')
        self.commit()
        delta = dict(status='ok', removed=[], invariants={'Check': dict(relation='strengthened')})
        with patch('run_specular.property_changes', return_value={'monitoring': {'search': delta}}):
            self.assertEqual(run(self.root, self.reports, 'changed', base, ['monitoring']), 1)
            fid, = findings(self.reports)
            failure = findings(self.reports)[fid]['history'][0]
            self.assertEqual(failure['diagnosis']['stage'], 'property')
            self.assertEqual(failure['delta_base']['commit'], base)
            repair = dict(id=fid, resolution='false-positive', reason='routine recheck')
            with self.assertRaisesRegex(ValueError, 'property-revised'):
                run(self.root, self.reports, 'repair', None, None, repair)
            repair.update(resolution='property-revised', reason='reviewed the changed state and its source')
            delta['invariants'] = {'Other': dict(relation='weakened')}
            self.assertEqual(run(self.root, self.reports, 'repair', None, None, repair), 1)
            other = findings(self.reports)[fid]['history'][-1]['follow_up']
            self.assertNotEqual(other, fid)
            self.assertEqual(findings(self.reports)[other]['status'], 'open')
            delta['invariants'] = {'Check': dict(relation='strengthened')}
            self.assertEqual(run(self.root, self.reports, 'repair', None, None, repair), 0)
            self.assertEqual(findings(self.reports)[fid]['status'], 'property-revised')
            self.assertEqual(run(self.root, self.reports, 'nightly', base, ['monitoring']), 0)
            model.write_text('Check == Other')
            self.commit()
            self.assertEqual(run(self.root, self.reports, 'nightly', base, ['monitoring']), 1)
            self.assertEqual(len(findings(self.reports)), 3)
            self.assertEqual(findings(self.reports)[fid]['status'], 'property-revised')

    def test_uncompared_properties_require_review_even_with_equal_invariants(self):
        delta = dict(status='ok', removed=[], invariants={'Check': dict(relation='equivalent')},
                     not_compared=['Delivery'], review_required=True)
        with patch('run_specular.property_changes', return_value={'monitoring': {'search': delta}}):
            self.assertEqual(run(self.root, self.reports, 'nightly', None, ['monitoring']), 1)
            finding, = findings(self.reports).values()
            self.assertIn('property delta requires review', finding['history'][0]['error'])

    def test_application_search_uses_each_revision_and_shared_folder_owner(self):
        model = self.root/'test/model_check/multi_client/spec/Graph.tla'
        model.parent.mkdir(parents=True)
        model.write_text('Deleted == TRUE\nFresh == TRUE\n')
        runner = self.root/command('graph')[0]
        cfg = self.root/'test/run_browser_recovery.py'
        cfg.write_text("CFG = 'INIT Init\\nNEXT Next\\n'")
        source = "from run_browser_recovery import CFG\nbfs(runner, model, CFG + 'INVARIANTS Deleted Fresh\\n', output, 'search')"
        runner.write_text(source)
        # Cascade shares Graph's admission gate, but owns its search config.
        (self.root/command('cascade')[0]).write_text(source.replace('Deleted Fresh', 'Atomic'))
        self.commit()
        runner.write_text(source.replace(' Fresh', ''))
        self.commit()

        def compare(old, new, module):
            self.assertEqual(module, 'Graph')
            self.assertIn('Deleted Fresh', (old/'Graph.cfg').read_text())
            self.assertNotIn('Fresh', (new/'Graph.cfg').read_text())
            return dict(status='ok', removed=['Fresh'])

        with patch('run_specular.compare', side_effect=compare):
            changes = property_changes(self.git, 'HEAD~1', 'HEAD', [command('graph')[0]],
                                       ['graph', 'cascade'], self.reports/'delta')
        self.assertEqual(set(changes), {'graph'})
        self.assertEqual(changes['graph']['Graph']['removed'], ['Fresh'])
        cfg.write_text("CFG = 'INIT Init\\nNEXT Other\\n'")
        self.commit()
        result = property_changes(self.git, 'HEAD~1', 'HEAD', ['test/run_browser_recovery.py'],
                                  ['graph'], self.reports/'unknown')
        self.assertEqual(result['graph']['search']['status'], 'unsupported')

    def test_review_uses_original_module_selection(self):
        path = Path('test/model_check/multi_tab/spec/Contest.tla')
        (self.root/path).parent.mkdir(parents=True)
        (self.root/path).write_text('Single == TRUE')
        for file in ('test/run_browser_recovery.py', 'test/run_multi_tab.py'):
            shutil.copyfile(Path(__file__).resolve().parents[1]/file, self.root/file)
        self.commit()
        (self.root/path).write_text('Single == FALSE')
        self.commit()
        with patch('run_specular.compare', return_value=dict(status='ok', removed=['Single'])):
            first = property_changes(self.git, 'HEAD~1', 'HEAD', [str(path)], ['multi_tab'], self.reports/'first')
            repair = property_changes(self.git, 'HEAD~1', 'HEAD', [], ['multi_tab'], self.reports/'repair', 'multi_tab')
        self.assertEqual(set(first['multi_tab']), {'Contest'})
        self.assertEqual(first, repair)
        (self.root/path).write_text('Single == TRUE')
        (self.root/path).parent.parent.joinpath('probe.mjs').write_text('const improved = true')
        self.commit()
        with patch('run_specular.compare', return_value=dict(status='ok', removed=[])):
            restored = property_changes(self.git, 'HEAD~2', 'HEAD', [str(path)], ['multi_tab'],
                                        self.reports/'restored', 'multi_tab', list(first['multi_tab']))
        self.assertEqual(set(restored['multi_tab']), {'Contest'})

    @unittest.skipUnless(os.getenv('NRC_TEST_TLC') == '1', 'requires real TLC')
    def test_import_change_and_exact_restoration(self):
        folder = Path('test/model_check/admission/spec')
        spec = shutil.copytree(Path(__file__).resolve().parents[1]/folder, self.root/folder)
        mc = spec/'MC.tla'
        mc.write_text(mc.read_text().replace('EXTENDS base', 'EXTENDS Match').replace('= Fits(s\'.n)', '= Allowed(s\'.n)'))
        helper = spec/'Match.tla'
        helper.write_text(helper.read_text().replace('====', 'Allowed(j) == j > 0\n===='))
        self.commit()
        original = self.git('rev-parse', 'HEAD')
        helper.write_text(helper.read_text().replace('j > 0', 'j > 1'))
        self.commit()
        paths = [str(folder/'Match.tla')]
        with patch.dict(CASES, admission=['slots']):
            changed = property_changes(self.git, original, 'HEAD', paths, ['admission'], self.reports/'changed')
            self.assertTrue(changed['admission']['slots']['review_required'])
            self.assertNotIn('restored', changed['admission']['slots'])
            restored = property_changes(self.git, original, original, paths, ['admission'], self.reports/'repair', 'admission')
            self.assertTrue(restored['admission']['slots']['restored'])

    def test_incomplete_comparison_cannot_disappear_on_repair(self):
        failed = dict(status='error', reason='TLC interrupted')
        with patch('run_specular.property_changes', return_value={'monitoring': {'search': failed}}):
            self.assertEqual(run(self.root, self.reports, 'nightly', None, ['monitoring']), 1)
            fid, = findings(self.reports)
            repair = dict(id=fid, resolution='false-positive', reason='retry original comparison')
            self.assertEqual(run(self.root, self.reports, 'repair', None, None, repair), 1)
        with self.assertRaisesRegex(ValueError, 'missing original property comparison'):
            run(self.root, self.reports, 'repair', None, None, repair)
        self.assertEqual(findings(self.reports)[fid]['status'], 'open')

    def test_independent_replay_and_archived_disagreement(self):
        # A reader takes its snapshot before the first writer commits. The
        # false observation below has a valid row count AND matching ID mask.
        writer, reader, worker = [], [], []
        owners = [writer, reader, worker]

        def emit(lane, op, job, start, **extra):
            lane.append(dict(op=op, job=job, start=start, stop=start+1,
                             key=str([0, 1, 1, 2, 4294967297][job]), sequence=2 if job == 2 else 1,
                             more=False, failed=False, status=0, frames=0, **extra))

        for job in range(1, 5):
            emit(worker, 'submit', job, job*2, credits=job)
        for lane, job, t, count, mask in [(reader, 1, 10, 0, 0), (writer, 3, 11, 1, 2),
                                           (writer, 2, 30, 2, 3), (reader, 4, 50, 2, 3)]:
            emit(lane, 'take', job, t)
            point, sql = (t+6, t+3) if lane is writer else (t+3, t+6)
            emit(lane, 'execute', job, t+2, point_start=point, point_stop=point+1,
                 sql_start=sql, sql_stop=sql+1, rows_before=count, rows_after=count,
                 ids_before=mask, ids_after=mask)
            lane[-1]['stop'] = t+8
            emit(lane, 'store', job, t+9)
            emit(lane, 'finish', job, t+11, counter=2 if job == 2 else 1)
            emit(lane, 'publish', job, t+13)
        for i, job in enumerate((3, 2, 1, 4)):
            emit(worker, 'pop', job, 70+2*i+(2 if i >= 2 else 0), credits=4)
            if i == 1:
                emit(worker, 'empty', 1, 74, credits=4)
        emit(worker, 'empty', 2, 80, credits=4)
        for i, job in enumerate((3, 1, 2, 4)):
            t = 82+i*8
            if i:
                emit(worker, 'empty', 1, t-4, credits=4-i)
                emit(worker, 'empty', 2, t-2, credits=4-i)
            emit(worker, 'receive', job, t, credits=4-i, counter=2 if job == 2 else 1)
            emit(worker, 'release', job, t+2, credits=3-i)
        self.assertTrue(accepts('long_reader', owners))
        dest = self.reports/'sqlite_executor'
        dest.mkdir()
        trace = dest/'Search_long_reader.ndjson'
        trace.write_text(''.join(json.dumps(log)+'\n' for log in owners))
        message = 'Unexpected TLC result for Search_long_reader: Search_long_reader.log'
        self.assertTrue(diagnose(dest, message)['reference'])
        self.assertFalse(accepts('merge', owners))
        self.assertFalse(accepts('long_reader', [reader, writer, worker]))
        worker[4]['more'] = True
        self.assertFalse(accepts('long_reader', owners))
        worker[4]['more'] = False
        reader[1].update(rows_before=1, rows_after=1, ids_before=2, ids_after=2)
        self.assertFalse(accepts('long_reader', owners))
        trace.write_text(''.join(json.dumps(log)+'\n' for log in owners))
        self.assertFalse(diagnose(dest, message)['reference'])
        # Even if outer TLC accepts, the captured disagreement must block closure.
        with patch('run_executor_model.check', return_value='accepted'):
            with self.assertRaisesRegex(RuntimeError, 'Archived reference disagreement'):
                replay_archive(None, self.root/'sqlite_executor', dest, self.reports/'rerun', accepts)

    def test_repair_rechecks_worker_and_contention_inputs(self):
        prior = self.reports/'prior'
        (prior/'worker_plan').mkdir(parents=True)
        expected = {'Search_contended_deferred_fk': True, 'Search_contended_deferred_fk_contention': False,
                    'worker_plan/Search_planned': True, 'worker_plan/Search_planned_result': False}
        for stem in expected:
            (prior/(stem+'.ndjson')).write_text('[]\n')
        with patch('run_executor_model.check') as replay:
            results = replay_archive(None, self.root/'group_commit', prior, self.reports/'rerun', None)
        self.assertEqual(results, {str(prior/(stem+'.ndjson')): {'tlc': ok} for stem, ok in expected.items()})
        self.assertEqual([(c.args[3], c.kwargs['label'], c.kwargs['negative']) for c in replay.call_args_list],
                         [(1, 'contended_deferred_fk', False), (1, 'contended_deferred_fk', 'contention'),
                          (1, 'planned', False), (1, 'planned', 'result')])
        baseline = prior/'Search_deferred_fk.ndjson'
        baseline.write_text('[]\n')
        with patch('run_executor_model.check'):
            legacy = replay_archive(None, self.root/'group_commit', prior, self.reports/'legacy', None, [baseline.name])
        self.assertEqual(legacy, {str(baseline): {'tlc': True}})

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

    def test_pressure_review_cannot_advance_baseline(self):
        runner = self.root/command('maintenance')[0]
        runner.write_text(self.runner.read_text().replace("campaign='monitoring'", "campaign='maintenance'"))
        self.commit()
        review = dict(disposition='REVIEW_REQUIRED', reason='unrecognized worker')
        with patch('run_specular.validate'), patch('run_specular.confirm_admission', return_value={}), \
                patch('run_specular.incremental_model.run', return_value=review):
            self.assertEqual(run(self.root, self.reports, 'nightly', None, ['maintenance']), 1)
        job = json.loads(next(self.reports.glob('*/summary.json')).read_text())['jobs']['maintenance']
        self.assertEqual(job['incremental'], review)
        self.assertIn('requires review', job['error'])
        self.assertNotIn('last_pass', job)
        self.assertEqual(history(self.root, self.reports, 'nightly', None), (None, {}))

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

    def interrupt_weekly(self):
        self.enterContext(patch('run_specular.ALL', {'monitoring'}))
        self.enterContext(patch('run_specular.WEEKLY_REPEATS', ['monitoring']))
        # Simulate losing the runner after the repeat created its output directory.
        with patch('run_specular.validate', side_effect=[None, KeyboardInterrupt]), self.assertRaises(KeyboardInterrupt):
            run(self.root, self.reports, 'weekly', None, None)
        return next(self.reports.glob('*/summary.json'))

    def test_weekly_resume_preserves_primary_and_restarts_partial_repeat(self):
        path = self.interrupt_weekly()
        primary = path.parent/'monitoring/summary.json'
        stamp = primary.stat().st_mtime_ns
        self.assertIsNone(history(self.root, self.reports, 'weekly', None)[0])
        self.assertEqual(run(self.root, self.reports, 'weekly', None, None), 0)
        report = json.loads(path.read_text())
        self.assertEqual(report['status'], 'passed')
        self.assertEqual(report['jobs']['monitoring_repeat']['status'], 'passed')
        self.assertEqual(primary.stat().st_mtime_ns, stamp)
        self.assertTrue((path.parent/'interrupted'/report['resumed_at'][0]/'monitoring_repeat/summary.json').exists())
        self.assertEqual(history(self.root, self.reports, 'weekly', None)[0], self.git('rev-parse', 'HEAD'))
        repeat = path.parent/'monitoring_repeat/summary.json'
        repeat.rename(repeat.with_suffix('.missing'))
        self.assertEqual(history(self.root, self.reports, 'weekly', None),
                         (None, {'monitoring': self.git('rev-parse', 'HEAD')}))
        repeat.with_suffix('.missing').rename(repeat)
        del report['jobs']['monitoring_repeat']
        path.write_text(json.dumps(report))
        self.assertIsNone(history(self.root, self.reports, 'weekly', None)[0])

    def test_weekly_receipt_survives_numeric_seed_roundtrip(self):
        row = dict(samples={9121: 37, 41333: 38, 88571: 40})
        self.assertEqual(weekly_receipt(self.reports, 'fairness', row),
                         weekly_receipt(self.reports, 'fairness', json.loads(json.dumps(row))))

    def test_weekly_resume_rejects_a_new_commit(self):
        path = self.interrupt_weekly()
        self.source.write_text('UPDATE incidents SET state = 2')
        self.commit()
        self.assertEqual(run(self.root, self.reports, 'weekly', None, None), 0)
        self.assertEqual(json.loads(path.read_text())['status'], 'incomplete')
        self.assertEqual(history(self.root, self.reports, 'weekly', None)[0], self.git('rev-parse', 'HEAD'))

    def test_weekly_resume_rejects_changed_evidence(self):
        path = self.interrupt_weekly()
        (path.parent/'monitoring/summary.json').write_text('{}')
        self.assertEqual(history(self.root, self.reports, 'weekly', None), (None, {}))
        self.assertEqual(run(self.root, self.reports, 'weekly', None, None), 0)
        self.assertEqual(len(list(self.reports.glob('*/summary.json'))), 2)
        self.assertEqual(json.loads(path.read_text())['status'], 'incomplete')

    def test_weekly_resume_keeps_evidence_referenced_by_a_finding(self):
        path = self.interrupt_weekly()

        def interrupt_failed_receipt(folder, key, row):
            if row['status'] == 'failed':
                raise KeyboardInterrupt
            return weekly_receipt(folder, key, row)

        with patch('run_specular.validate', side_effect=ValueError('failed repeat')), \
                patch('run_specular.weekly_receipt', side_effect=interrupt_failed_receipt), self.assertRaises(KeyboardInterrupt):
            run(self.root, self.reports, 'weekly', None, None)
        event = next(iter(findings(self.reports).values()))['history'][0]
        self.assertEqual((event['run'], event['job']), (path.parent.name, 'monitoring_repeat'))
        evidence = path.parent/event['job']/'summary.json'
        stamp = evidence.stat().st_mtime_ns
        self.assertEqual(run(self.root, self.reports, 'weekly', None, None), 0)
        self.assertEqual(evidence.stat().st_mtime_ns, stamp)
        self.assertEqual(json.loads(path.read_text())['status'], 'incomplete')

    def test_incomplete_evidence(self):
        search = dict(exhausted=True, distinct=17)
        model = dict(validated=6, model=search, hunt=search)
        report = dict(models=dict(lifecycle=model), options=dict(mutations=True))
        with self.assertRaisesRegex(ValueError, 'mutation'):
            validate('lifecycle', report, True)
        search['exhausted'] = False
        with self.assertRaisesRegex(ValueError, 'incomplete'):
            validate('lifecycle', report, True)
        with self.assertRaisesRegex(ValueError, 'missing interval histories'):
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
        report['contracts'] = contracts(Path(__file__).resolve().parents[1], 'group_commit', CASES['group_commit'])
        report['model_mutations'] = {name: dict(invariant=name, witness_steps=2) for name in report['contracts']}
        report['model_mutations']['AtomicResults']['invariant'] = 'Isolation'
        with self.assertRaisesRegex(ValueError, 'witness: AtomicResults'):
            validate('group_commit', report, False)
        report['model_mutations']['AtomicResults']['invariant'] = 'AtomicResults'
        with self.assertRaisesRegex(ValueError, 'implementation mutation'):
            validate('group_commit', report, False)
        report['odin_mutations'] = {'shift_scope': ['success']}
        with self.assertRaisesRegex(ValueError, 'wrong implementation mutation cases'):
            validate('group_commit', report, False)
        with self.assertRaisesRegex(ValueError, 'pair coverage'):
            validate('sqlite_executor', dict(transactions=dict(pairs=dict(target_met=False))), False)
        with self.assertRaisesRegex(ValueError, 'contention coverage'):
            tx = dict(pairs=dict(target_met=True), contended=dict(target_met=False))
            validate('sqlite_executor', dict(transactions=tx), False)
        tx['contended']['target_met'] = True
        with self.assertRaisesRegex(ValueError, 'two-wave SQL overlap'):
            validate('sqlite_executor', dict(transactions=tx), False)

    def test_evidence(self):
        def execute(code):
            self.assertEqual(run(self.root, self.reports, 'weekly', None, ['monitoring']), code)
            report = json.loads(sorted(self.reports.glob('*/summary.json'))[-1].read_text())
            self.assertEqual(report['profile'], 'focused')
            self.assertTrue(report['baseline_missing'])
            self.assertEqual(report['jobs']['monitoring']['evidence_class'], 'scenario-with-intervals')
            self.assertEqual(report['jobs']['repeat']['evidence_class'], 'projected-scenario')
            self.assertEqual(report['jobs']['sqlite_executor']['evidence_class'], 'interval-linearization')
            for name in ('sqlite_crash', 'lifecycle'):
                self.assertEqual(report['jobs'][name]['evidence_class'], 'serial-observation')
            return report['jobs']['monitoring']
        first = self.git('rev-parse', 'HEAD')
        self.assertEqual(execute(0)['metrics']['histories'], 13)
        self.source.unlink()
        mismatch = execute(1)
        self.assertIn('snapshot', mismatch['error'])
        # The child reports HEAD and never writes a patch for the planned deletion.
        self.git('restore', self.source.name)
        repair = dict(id=mismatch['finding'], resolution='false-positive', reason='snapshot mismatch')
        self.assertEqual(run(self.root, self.reports, 'repair', None, None, repair), 0)
        self.assertEqual(findings(self.reports)[repair['id']]['status'], 'false-positive')
        self.runner.write_text(self.runner.read_text()+'sys.exit(7)\n')
        self.commit()
        failed = execute(1)
        self.assertEqual(failed['exit'], 7)
        self.assertEqual(failed['last_pass'], first)
        self.runner.write_text('')
        self.assertIn('summary.json', execute(1)['error'])
