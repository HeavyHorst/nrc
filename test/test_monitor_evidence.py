"""Direct monitor readings must survive more than an event-only replay."""
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import monitor_evidence as evidence
import run_monitor_model as runner


class MonitorEvidence(unittest.TestCase):
    def test_stopped_process_and_replacement_must_agree_at_both_cuts(self):
        events = [[0, 1], [7], [2], [7]]
        cuts = [[10, 9, 11, 1, 3], [11, 9, 12, 3, 4]]
        rows = [[3], [3], [4], [4]]
        self.assertEqual(evidence.lifecycle(1, events, cuts, rows)[1], {1: 'Kill', 3: 'Restart'})
        for column, value in enumerate([9, 0, 11, 1, 3]):
            bad = [cut.copy() for cut in cuts]
            bad[1][column] = value
            with self.assertRaises(ValueError):
                evidence.lifecycle(1, events, bad, rows)

    def test_before_and_after_reads_cannot_substitute_for_crash_or_retry(self):
        for n in (1, 2):
            rows = [[n-1]*6, [n-1]*6, [1]*6, [1]*6]
            events = [[0, n], [1, *rows[1]], [2, 1, n-1], [3, *rows[3]]]
            sample = dict(rows=rows, death=[11, 9], pid=12, request=[1, 1, 101], ack=[1, 1, 101],
                          marker=('before:0', 'after:0')[n-1])
            self.assertEqual(evidence.commit(n, events, sample)[1], {0: 'Crash', 2: 'Retry'})
            for edge in (0, 2):
                bad = [row.copy() for row in rows]
                bad[edge][4] ^= 1
                with self.assertRaises(ValueError):
                    evidence.commit(n, events, dict(sample, rows=bad))
            with self.assertRaises(ValueError):
                evidence.commit(n, events, dict(sample, ack=[2, 1, 101]))

    def test_lease_receipt_and_owner_are_checked_on_consuming_edge(self):
        events = [[1,1,0,2,1,1,1], [2,1,0,1,1,1,1], [1,1,0,2,1,1,1], [1,2,1,9,1,1,1],
                  [2,1,0,2,1,2,2], [1,2,1,9,1,2,2], [1,2,2,9,1,2,2], [2,2,1,9,1,2,2],
                  [2,2,2,4,2,0,0], [2,2,2,4,2,0,0], [1,1,0,2,2,1,1]]
        initial = dict(head=1, generation=1, until=60000000100, receipt=0, receipt_gen=0)
        reissued = dict(initial, generation=2, until=120000000100)
        settled = dict(head=2, generation=0, until=0, receipt=1, receipt_gen=2)
        samples = [initial]*4 + [reissued]*4 + [settled]*2 + [dict(settled, generation=1, until=120000000106)]
        rows, actions = evidence.lease(1, events, samples)
        self.assertEqual(actions[8], 'Settle')
        self.assertEqual(rows[8], [2, 0, 0, 0, 1, 2])
        # Even a valid receipt on the next retry cannot prove the first ACK.
        for bad in [dict(settled, receipt=0, receipt_gen=0), dict(settled, receipt_gen=1)]:
            with self.assertRaisesRegex(ValueError, 'receipt'):
                evidence.lease(1, events, samples[:8]+[bad]+samples[9:])
        state = dict(step=9, head=2, gen=0, owner=0, until=0, receipt=[2, 2, 2])
        row = rows[8]
        evidence.check_edge('MonitorLease', 'Settle', dict(step=8), state, row, 8)
        for bad in [dict(state, receipt=[]), dict(state, owner=2), dict(state, receipt=[1, 2, 2])]:
            with self.assertRaises(ValueError):
                evidence.check_edge('MonitorLease', 'Settle', dict(step=8), bad, row, 8)

    def test_page_requires_real_incident_identity_and_current_token(self):
        events = [[0,10000,0,2,0,0], [1,2,0,2,0,0], [2,4,0,2,0,0], [1,2,1,2,0,0], [7,6,1,2,1,0]]
        first = dict(version=5, lost=2, head=2, generation=0, token=0, until=0, receipt=0, receipt_gen=0,
                     open=[3], request_id=0, request_generation=0, response_id='', response_token='', incidents=[], routes=[])
        old = dict(first, generation=1, until=10, response_id='2', response_token='0')
        drained = dict(first, head=0, receipt=2, receipt_gen=1, request_id=2, request_generation=1,
                       response_id='2', response_token='0')
        claim = dict(old, head=6, token=5, receipt=2, receipt_gen=1, response_id='6', response_token='5')
        page = dict(claim, request_generation=5, incidents=['3'])
        samples = [first, old, drained, claim, page]
        self.assertEqual(evidence.overflow(1, events, samples)[0][-1], [2,2,2,1])
        for bad in [dict(page, incidents=['4']), dict(page, request_generation=4), dict(page, head=7)]:
            with self.assertRaises(ValueError):
                evidence.overflow(1, events, samples[:-1]+[bad])

        # Recovery advances the lane, not its already leased snapshot. The
        # old ACK consumes the token without clearing the new loss.
        events += [[7,7,1,3,0,0], [2,4,1,3,0,0]]
        interrupt = dict(page, version=7, lost=3, open=[], incidents=[])
        ack = dict(drained, version=7, lost=3, open=[], receipt=6, request_id=6, response_id='6', response_token='5')
        rows, actions = evidence.overflow(1, events, samples+[interrupt, ack])
        self.assertEqual(rows[-2:], [[3,3,2,0], [3,3,0,0]])
        for bad in [dict(interrupt, version=5), dict(interrupt, lost=2), dict(interrupt, token=7)]:
            with self.assertRaises(ValueError):
                evidence.overflow(1, events, samples+[bad, ack])
        for i in (5, 6):
            state = dict(zip(('version', 'lost', 'token', 'open'), rows[i], strict=True))
            evidence.check_edge('MonitorOverflow', actions[i], dict(pc='ack'), state, rows[i], i)
            for key in ('version', 'lost', 'token'):
                with self.assertRaisesRegex(ValueError, 'disk differs'):
                    evidence.check_edge('MonitorOverflow', actions[i], dict(pc='ack'),
                                        dict(state, **{key: state[key]+1}), rows[i], i)

    def test_receipt_mutant_changes_only_replay_flag(self):
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp)
            (dest/'server').mkdir()
            original = [[0,1], [1,5,1,1,1], [1,5,1,1,2], [7]]
            (dest/'monitor1.json').write_text(json.dumps(original))
            changed = original[:2]+[[1,5,1,1,1], [7]]
            path = dest/'server/monitor1.json'
            path.write_text(json.dumps(changed))
            self.assertEqual(runner.receipt_trace(dest), runner.wire_trace(changed))
            for bad in (original, changed[:-1], changed+[[7]], [[0,2]]+changed[1:]):
                path.write_text(json.dumps(bad))
                with self.assertRaisesRegex(ValueError, 'only the replay flag'):
                    runner.receipt_trace(dest)

    def test_control_audit_rejects_replaced_wrapper_or_model(self):
        controls = [('replays', 'commit1', runner.wire_trace([[0,1]], 'MonitorCommit')),
                    ('negative', 'commit1_bad', runner.wire_trace([[0,2]], 'MonitorCommit'))]
        child = dict(replays={'commit1': {}}, negative={'commit1_bad': {}, 'receipt': {}})
        with tempfile.TemporaryDirectory() as tmp, patch.object(runner, 'wire_cases', return_value=controls), \
                patch.object(runner, 'receipt_trace', return_value='receipt'):
            dest = Path(tmp)
            for _, stem, text in controls:
                (dest/f'{stem}.tla').write_text(text)
            (dest/'receipt.tla').write_text('receipt')
            spec = runner.ROOT/'test/model_check/monitoring/spec'
            source = (spec/'Monitor.tla').read_text()
            models = dict.fromkeys(('search', 'NoEarly', 'NoLate'), source)
            models.update({k: text for k, _, text in runner.model_edits(source)})
            for stage in runner.STAGES:
                source = (spec/f'Monitor{stage}.tla').read_text()
                models[stage+'_search'] = models[stage+'_hunt'] = source
                models[stage+'_fault'] = runner.stage_edit(stage, source)
            models['RunFirst'] = models['Race_search']
            for stem, text in models.items():
                (dest/f'{stem}.checked.tla').write_text(text)
            runner.audit_controls(child, dest)
            for filename, other in [('commit1_bad.tla', 'commit1.tla'), ('search.checked.tla', 'lost.checked.tla'),
                                    ('Lease_fault.checked.tla', 'Lease_search.checked.tla')]:
                path = dest/filename
                saved = path.read_bytes()
                path.write_bytes((dest/other).read_bytes())
                with self.assertRaisesRegex(ValueError, filename):
                    runner.audit_controls(child, dest)
                path.write_bytes(saved)

    def test_race_restart_is_not_a_later_status(self):
        state = dict(db=dict(rev=2, last=1, seq=2, value=3, failures=2, open=0))
        row = [2, 1, 2, 3, 2, 0]
        evidence.check_edge('MonitorRace', 'Restart', state, state, row, 7)
        with self.assertRaises(ValueError):
            evidence.check_edge('MonitorRace', 'Restart', state, state, [2,2,2,3,2,0], 7)

    def test_missing_reject_control_is_not_evidence(self):
        case = ('commit1', 'MonitorCommit', [], [], {}, [], '', 'good', 'bad')
        with patch.object(evidence, 'cases', return_value=[case]):
            with self.assertRaisesRegex(ValueError, 'reject control'):
                evidence.readings(dict(storage={'commit1_disk': {}}), None)
