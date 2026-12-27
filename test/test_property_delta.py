"""Set NRC_TEST_TLC=1 to exercise the pinned Specular Lite runtime (downloads on first use)."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from property_delta import ROOT, Unsupported, compare, configuration, stage


MODELS = {
    'admission': ({'Balance', 'Ownership', 'Limits', 'BurstReasons', 'Stream'}, ['Admission']),
    'stream_return': ({'Accounting', 'Ownership', 'Ordering', 'Shutdown'}, ['Delivery', 'Drain', 'Returns']),
}


class PropertyDeltaTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.old, self.new = Path(tmp.name) / 'old', Path(tmp.name) / 'new'
        for folder in (self.old, self.new):
            folder.mkdir()
            (folder / 'MC.cfg').write_text('INIT Init\nNEXT Next\nINVARIANT Check\n')
            (folder / 'MC.tla').write_text('---- MODULE MC ----\nEXTENDS base\nCheck == Helper\n====\n')
            (folder / 'base.tla').write_text('---- MODULE base ----\nVARIABLE x\nInit == x = 0\n'
                                             'Next == x = 0 /\\ x\' = 1\nHelper == x = 0\n====\n')

    def test_unsupported(self):
        for line in ('PROPERTY', 'PROPERTY Check', 'PROPERTIES Live Live', 'PROPERTY Live CONSTRAINT Limit',
                     'CONSTRAINT Limit', 'CONSTANT Mode = 0', 'SPECIFICATION Spec', 'ACTION_CONSTRAINT A'):
            with self.subTest(line=line):
                (self.new / 'MC.cfg').write_text((self.old / 'MC.cfg').read_text() + line + '\n')
                self.assertEqual(compare(self.old, self.new)['status'], 'unsupported')
        for source in ('SPECIFICATION Spec\nSPECIFICATION Spec', 'SPECIFICATION Spec\nNEXT Next',
                       'SPECIFICATION Spec /\\ Fair', 'INIT Init'):
            with self.subTest(source=source):
                (self.new / 'MC.cfg').write_text(source + '\nINVARIANT Check\n')
                self.assertEqual(compare(self.old, self.new)['status'], 'unsupported')
        (self.new / 'MC.cfg').write_text('INIT Init\nNEXT Next\nINVARIANT Other\n')
        self.assertIn('No common', compare(self.old, self.new)['reason'])
        (self.new / 'MC.cfg').write_text((self.old / 'MC.cfg').read_text())
        base = self.new / 'base.tla'
        base.write_text(base.read_text().replace('VARIABLE x', 'VARIABLES x, y'))
        self.assertIn('variable', compare(self.old, self.new)['reason'])

    def test_state_inventory(self):
        for model, (names, props) in MODELS.items():
            ops, constants, invariants = configuration(ROOT / 'test/model_check' / model / 'spec/MC.cfg')
            self.assertEqual(constants, {'Mode': '0'})
            self.assertEqual(invariants, names)
            self.assertEqual(ops['PROPERTIES'], props)
        for cfg in ['lifecycle/Lifecycle', 'sqlite_completion/Completion', 'sqlite_streams/Streams']:
            _, constants, _ = configuration(ROOT / 'test/model_check' / (cfg + '.cfg'))
            self.assertEqual(constants, {'Fault': '"none"'})

    def test_budget_instance_keeps_substitutions_local(self):
        models = ROOT / 'test/model_check'
        budget = models / 'budget/spec'
        match = (models / 'event_loop/spec/Match.tla').read_text()
        (self.old / 'Match.tla').write_text(match)
        (self.old / 'base.tla').write_text((budget / 'base.tla').read_text())
        (self.old / 'Budget.tla').write_text((budget / 'Match.tla').read_text().replace('MODULE Match', 'MODULE Budget'))
        self.assertEqual(stage(self.old, 'Match', 'Old', self.new), {'d', 'l'})
        self.assertIn('INSTANCE OldBudget WITH Mode <- Workload, s <- d', (self.new / 'OldMatch.tla').read_text())
        (self.old / 'Match.tla').write_text(match.replace('s <- d', 's <- l'))
        with self.assertRaises(Unsupported):
            stage(self.old, 'Match', 'Old', self.new)

    def property_model(self, folder, formula, fairness='', step='Next'):
        (folder / 'MC.cfg').write_text('SPECIFICATION Spec\nPROPERTY Goal\n')
        (folder / 'MC.tla').write_text('---- MODULE MC ----\nEXTENDS base\n'
            f'Spec == Init /\\ [][{step}]_x{fairness}\nGoal == {formula}\n====\n')

    def test_unsupported_forms_have_no_verdict(self):
        self.property_model(self.old, '<>Helper')
        for formula, fair in [('Helper', ''), ('[][Helper]_x', ''), ('<>Helper', ' /\\ Other')]:
            self.property_model(self.new, formula, fair)
            result = compare(self.old, self.new)
            self.assertEqual(result['status'], 'unsupported', result)
            self.assertNotIn('temporal', result)

    @unittest.skipUnless(os.getenv('NRC_TEST_TLC') == '1', 'requires real TLC')
    def test_action_only_distinguishes_real_back_edge(self):
        self.property_model(self.old, "[][x' = 1]_x")
        self.property_model(self.new, "[][x' # x]_x")
        base = self.new / 'base.tla'
        base.write_text(base.read_text().replace("x = 0 /\\ x' = 1", "x' = (IF x = 0 THEN 1 ELSE 0)"))
        result = compare(self.old, self.new)
        self.assertEqual(result['status'], 'ok', result)
        self.assertEqual(result['graphs']['old'], result['graphs']['new'])
        self.assertEqual(result['actions']['Goal'], dict(relation='weakened', old_only=[],
            new_only=[dict(graph='new', steps=2, before={'x': 1}, after={'x': 0})]))
        self.assertTrue(result['review_required'])

    @unittest.skipUnless(os.getenv('NRC_TEST_TLC') == '1', 'requires real TLC')
    def test_temporal_implication_even_when_both_fail(self):
        self.property_model(self.old, '<>(x = 1)')
        self.property_model(self.new, '<>(x = 2)')
        result = compare(self.old, self.new)
        self.assertEqual(result['status'], 'ok', result)
        self.assertTrue(result['review_required'])
        self.assertEqual(result['temporal']['Goal'], dict(relation='strengthened', new_only=[],
            old_only=[dict(graph=g, steps=1, states=[{'x': 0}, {'x': 1}], loop=1) for g in ['old', 'new']]))

    @unittest.skipUnless(os.getenv('NRC_TEST_TLC') == '1', 'requires real TLC')
    def test_fairness_removal_does_not_change_identical_temporal_goal(self):
        self.property_model(self.old, '<>(x = 1)', ' /\\ WF_x(Next)')
        self.property_model(self.new, '<>(x = 1)')
        result = compare(self.old, self.new)
        self.assertEqual(result['status'], 'ok', result)
        self.assertTrue(result['review_required'])
        self.assertEqual(result['temporal']['Goal']['relation'], 'equivalent')
        self.assertEqual(result['fairness'], dict(relation='weakened', old_only=[],
            new_only=[dict(graph=g, steps=0, states=[{'x': 0}], loop=0) for g in ['old', 'new']]))

    @unittest.skipUnless(os.getenv('NRC_TEST_TLC') == '1', 'requires real TLC')
    def test_graph_change_is_not_a_temporal_delta(self):
        self.property_model(self.old, '<>(x = 1)')
        self.property_model(self.new, '<>(x = 1)', step='UNCHANGED x')
        result = compare(self.old, self.new)
        self.assertEqual(result['status'], 'ok', result)
        self.assertNotEqual(result['graphs']['old'], result['graphs']['new'])
        self.assertEqual(result['temporal']['Goal']['relation'], 'equivalent')
        self.assertFalse(result['review_required'])

    @unittest.skipUnless(os.getenv('NRC_TEST_TLC') == '1', 'requires real TLC')
    def test_strong_fairness_excludes_a_nonstuttering_cycle(self):
        for folder, strength in [(self.old, 'WF'), (self.new, 'SF')]:
            (folder / 'MC.cfg').write_text('SPECIFICATION Spec\n')
            (folder / 'MC.tla').write_text('---- MODULE MC ----\nEXTENDS base\n'
                "Finish == x = 0 /\\ x' = 2\nStep == Next \\/ Finish \\/ (x = 1 /\\ x' = 0)\n"
                f'Spec == Init /\\ [][Step]_x /\\ {strength}_x(Finish)\n====\n')
        result = compare(self.old, self.new)
        self.assertEqual(result['status'], 'ok', result)
        self.assertEqual(result['fairness']['relation'], 'strengthened')
        self.assertEqual([w['graph'] for w in result['fairness']['old_only']], ['old', 'new'])
        for w in result['fairness']['old_only']:
            self.assertEqual({s['x'] for s in w['states'][w['loop']:]}, {0, 1})

    @unittest.skipUnless(os.getenv('NRC_TEST_TLC') == '1', 'requires real TLC')
    def test_action_and_temporal_models_unchanged(self):
        for model, (names, props) in MODELS.items():
            with self.subTest(model=model):
                spec = ROOT / 'test/model_check' / model / 'spec'
                result = compare(spec, spec)
                self.assertEqual(result['status'], 'ok', result)
                self.assertFalse(result['review_required'])
                self.assertFalse(result['not_compared'])
                self.assertEqual(set(result['actions']), {props[0]})
                self.assertEqual(set(result['temporal']), set(props[1:]))
                for key in ('actions', 'temporal'):
                    self.assertTrue(all(r['relation'] == 'equivalent' for r in result[key].values()))
                if model == 'stream_return':
                    self.assertEqual(result['fairness']['relation'], 'equivalent')
                self.assertEqual(result['properties'], dict(old=props, new=props, added=[], removed=[]))
                self.assertEqual(result['specifications']['old'], 'Spec' if model == 'stream_return' else None)
                self.assertEqual(set(result['invariants']), names)
                self.assertTrue(all(r['relation'] == 'equivalent' for r in result['invariants'].values()))
                for graph in result['graphs'].values():
                    self.assertTrue(graph['exhausted'])
                    self.assertGreater(graph['distinct'], 1)

    @unittest.skipUnless(os.getenv('NRC_TEST_TLC') == '1', 'requires real TLC')
    def test_specification_selects_graph_and_removed_property_is_not_a_state_check(self):
        (self.old / 'MC.cfg').write_text('INIT Init\nNEXT Next\nINVARIANT Check\nPROPERTY Live\n')
        (self.new / 'MC.cfg').write_text('SPECIFICATION Frozen\nINVARIANT Check\n')
        for folder in (self.old, self.new):
            module = folder / 'MC.tla'
            module.write_text(module.read_text().replace('Check == Helper',
                'Check == Helper\nLive == <> (x = 1)\nFrozen == Init /\\ [][UNCHANGED x]_x'))
        result = compare(self.old, self.new)
        self.assertEqual(result['status'], 'ok', result)
        self.assertEqual(result['graphs']['old']['distinct'], 2)
        self.assertEqual(result['graphs']['new']['distinct'], 1)
        self.assertEqual(result['properties']['removed'], ['Live'])
        self.assertEqual(result['removed'], [])
        self.assertTrue(result['review_required'])

    def test_failed_runner_is_not_equivalence(self):
        result = compare(self.old, self.new, runner=self.new / 'missing.py')
        self.assertEqual(result['status'], 'error')
        self.assertNotIn('invariants', result)

    @unittest.skipUnless(os.getenv('NRC_TEST_TLC') == '1', 'requires real TLC')
    def test_undefined_after_witness_is_error(self):
        # Old-only at x=0; the remaining implication cannot establish a
        # relation when the new predicate isn't Boolean in the next state.
        module = self.new / 'MC.tla'
        module.write_text(module.read_text().replace('== Helper', '== IF x = 0 THEN FALSE ELSE x'))
        result = compare(self.old, self.new)
        self.assertEqual(result['status'], 'error', result)
        self.assertNotIn('invariants', result)

    @unittest.skipUnless(os.getenv('NRC_TEST_TLC') == '1', 'requires real TLC')
    def test_maintenance_cli(self):
        source = (ROOT / 'test/model_check/maintenance/spec/Maintenance.tla').read_text()
        # Tighten Budget on the old side. On the new side, change only the
        # helper used by Exact, and replace Reset by a reachable tautology.
        old = source.replace('s.budget<=8', 's.budget<=8 /\\ s.jobs<1')
        new = source.replace('Done == s.pc="done"', 'Done == s.pc \\in {"done","seed"}')
        new = new.replace('Reset == s.pc="reopen" => s.cursor=Zero', 'Reset == TRUE')
        (self.old / 'Maintenance.tla').write_text(old)
        (self.new / 'Maintenance.tla').write_text(new)
        for folder, extra in [(self.old, 'Atomic'), (self.new, 'RotationBound')]:
            (folder / 'search.cfg').write_text('INIT Init\nNEXT Next\nINVARIANTS Budget Exact Reset ' + extra + '\n')
        proc = subprocess.run([sys.executable, '-B', ROOT / 'test/property_delta.py', self.old, self.new,
                               '--module', 'Maintenance', '--old-config', self.old / 'search.cfg',
                               '--new-config', self.new / 'search.cfg'], capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        report = json.loads(proc.stdout)
        self.assertEqual(report['added'], ['RotationBound'])
        self.assertEqual(report['removed'], ['Atomic'])
        for graph in report['graphs'].values():
            self.assertTrue(graph['exhausted'])
            self.assertGreater(graph['distinct'], 1)
        checks = report['invariants']
        self.assertEqual(checks['Reset'], dict(relation='equivalent', old_only=[], new_only=[]))
        self.assertEqual(checks['Budget']['relation'], 'weakened')
        self.assertEqual(checks['Exact']['relation'], 'strengthened')
        self.assertEqual(checks['Budget']['old_only'], [])
        self.assertEqual(checks['Exact']['new_only'], [])
        for key, direction in [('Budget', 'new_only'), ('Exact', 'old_only')]:
            witnesses = checks[key][direction]
            self.assertEqual([w['graph'] for w in witnesses], ['old', 'new'])
            for witness in witnesses:
                state = witness['state']['s']
                self.assertGreater(witness['steps'], 0)
                if key == 'Budget':
                    self.assertGreaterEqual(state['jobs'], 1)
                    self.assertEqual(state['jobs'] + state['budget'], 8 * state['tick'])
                else:
                    self.assertEqual(state['pc'], 'seed')
                    self.assertNotEqual(state['size'], state['stale'])

    @unittest.skipUnless(os.getenv('NRC_TEST_TLC') == '1', 'requires real TLC')
    def test_imported_helper_and_distinct_graphs(self):
        base = self.new / 'base.tla'
        base.write_text(base.read_text().replace('Init == x = 0', 'Init == x = 2')
                        .replace('Helper == x = 0', 'Helper == x = 2'))
        result = compare(self.old, self.new)
        self.assertEqual(result['status'], 'ok', result)
        check = result['invariants']['Check']
        self.assertEqual(check['relation'], 'incomparable')
        self.assertEqual(check['old_only'], [dict(graph='old', steps=0, state={'x': 0})])
        self.assertEqual(check['new_only'], [dict(graph='new', steps=0, state={'x': 2})])


if __name__ == '__main__':
    unittest.main()
