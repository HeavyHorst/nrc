"""Source and accepted-observation checks without an Odin build or TLC run."""
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from model_coverage import audit, inventory
from model_hunts import CAMPAIGNS, FAULTS
from property_sources import contracts
from run_executor_model import CASES


ROOT = Path(__file__).resolve().parents[1]
MODEL = ROOT / 'test/model_check/concurrent_groups'


class ContractTests(unittest.TestCase):
    def test_reviewed_sources_and_independent_controls(self):
        self.assertIn(MODEL.name, CAMPAIGNS)
        for name in CAMPAIGNS:
            with self.subTest(name=name):
                self.assertNotIn(name, FAULTS)
                rules = contracts(ROOT, name, CASES[name])
                # Two different assignments may share a source line.
                sites = {(r['control']['site'], r['control']['replace']) for r in rules.values()}
                self.assertEqual(len(sites), len(rules))

    def test_contract_requires_the_listed_probe(self):
        fields = inventory(MODEL.name)
        fields['receive'].remove('counter')
        with patch('property_sources.inventory', return_value=fields):
            with self.assertRaisesRegex(ValueError, 'FIFO: untracked observation receive.counter'):
                contracts(ROOT, MODEL.name, CASES[MODEL.name])


class CoverageTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.output = Path(tmp.name)
        self.events = {op: dict.fromkeys(fields, 0) | {'op': op} for op, fields in inventory(MODEL.name).items()}
        for event in self.events.values():
            if 'scope' in event:
                event['frames'] = 1
            if 'task_id' in event:
                event['found'] = True
        self.case = dict(replay=True, actions=dict.fromkeys(self.events, 1), owners=1, overlap_ratio=None)

    def measure(self):
        (self.output / 'Trace_fixture.ndjson').write_text(json.dumps(list(self.events.values())))
        return audit(MODEL, self.output, {'fixture': self.case})

    def test_guarded_fields_need_active_samples_for_each_action(self):
        self.assertEqual(self.measure()['missing'], [])
        self.events['release']['found'] = False
        with self.assertRaisesRegex(RuntimeError, 'release.task_id'):
            self.measure()
        self.events['release']['found'] = True
        self.events['publish']['frames'] = 0
        with self.assertRaisesRegex(RuntimeError, 'publish.scope'):
            self.measure()

    def test_missing_field_and_event_only_action(self):
        del self.events['snapshot']['counter']
        with self.assertRaisesRegex(RuntimeError, 'snapshot: missing probe'):
            self.measure()
        self.events['snapshot']['counter'] = 0
        del self.events['seal']
        with self.assertRaisesRegex(RuntimeError, 'action counts'):
            self.measure()
        del self.case['actions']['seal']
        self.assertEqual(self.measure()['missing'], ['seal'])
