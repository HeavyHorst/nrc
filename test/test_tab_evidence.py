"""Check that unchanged event projections cannot hide different tab operations."""
from copy import deepcopy
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import tab_evidence as tabs


class TabEvidenceTests(unittest.TestCase):
    def check_witness(self, model, calls, alterations):
        states = [dict(i=0, s=tabs.INITIAL[model])]
        rows = []
        for i, call in enumerate(calls.split(), 1):
            record = tabs.successor(model, states[-1]['s'], call)
            states.append(dict(i=i, s=record))
            rows.append((call, f'sample[{i}]', {'slot': record['slot']}))

        def replay(dest, witness):
            # Rebuild both edge endpoints after each alteration. The real
            # connectivity check should pass even on the invalid witnesses.
            numbered = list(enumerate(witness, 1))
            step = dict(name='Step', location=dict(module='TabTrace'))
            edges = [[a, step, b] for a, b in zip(numbered, numbered[1:])]
            trace = dict(counterexample=dict(state=numbered, action=edges))
            (dest/'probe.log.trace.json').write_text(json.dumps(trace))
            child = dict(tab_evidence=dict(sha256={}, probe=dict(invariant='Missing', witness_steps=len(rows))))
            return tabs.readings('multi_tab', child, dest)

        with (tempfile.TemporaryDirectory() as tmp, patch.object(tabs, 'hashes', return_value={}),
              patch.object(tabs, 'inputs', return_value=[(model, rows, 'probe', 'Missing')]),
              patch('real_coverage.checked_run')):
            dest = Path(tmp)
            (dest/'probe.tla').write_text(tabs.wrapper(model, rows))
            self.assertTrue(replay(dest, states))
            for i, changes in alterations:
                with self.subTest(model=model, i=i, changes=changes):
                    bad = deepcopy(states)
                    if changes is None:
                        del bad[i]['s']
                    else:
                        bad[i]['s'].update(changes)
                    with self.assertRaisesRegex(ValueError, 'wrong tab state'):
                        replay(dest, bad)
            with self.assertRaisesRegex(ValueError, 'not Done'):
                tabs.validate_path(model, rows[:1], states[:2])

    def test_connected_comment_state_changes(self):
        self.check_witness('Comments', 'Write(1,1) Store(1) Read(2) Write(2,1) Store(2) Ack(1) Stale(2) '
                           'Write(1,2) Store(1) Ack(2) Restart Restart Read(1) Read(2) Write(1,2) Store(1) '
                           'Write(2,2) Store(2) Ack(2) Ack(1)', [
                               (0, None), (1, dict(started=[])), (2, dict(held=[1])), (6, dict(held=[0, 0])),
                               (11, dict(restart=True)), (-1, dict(confirmed=[1]))])

    def test_connected_contest_state_changes(self):
        self.check_witness('Contest', 'Save(1) Save(2) Reopen Save(1) Save(2)', [
            (0, dict(round=1)), (2, dict(seen=[1, 1])), (3, dict(sent=[1])), (-1, dict(round=0))])

    def test_connected_file_state_changes(self):
        self.check_witness('Files', 'Upload Create(1) Reply(1) Check(1) Send(1) Link(1) Deliver(1) Clear(1) Resume', [
            (0, dict(pc=['done', 'done'])), (4, dict(pc=['clear', 'wait'])), (6, dict(keys=[])),
            (7, dict(extra=0)), (-1, dict(pc=['upload', 'wait']))])

    def test_store_requires_the_correlated_reply_still_held(self):
        operation = [1]*16
        attempt = dict(accepted=True, stored=operation, key=operation)
        send = dict(id=9, key=operation, stored=operation, attempt=attempt)
        reply = dict(id=9, op=140, origin=30, stored=operation, delivered=False)
        step = dict(tab=1, slots=[operation], visible=operation, send=send, reply=reply, held=[9], pending=[])
        probe = dict(steps=[step, {}, {}, {}, {}, dict(send=dict(key=[2]*16))], log=[[140, 1, 1, 0, 1, 1, 1, 1]])
        rows = tabs.comments(probe)
        self.assertEqual(next(rows)[2]['sent[1]'], 1)
        self.assertEqual(next(rows)[2]['held[1]'], 1)
        step['held'] = []
        with self.assertRaisesRegex(ValueError, 'held queue'):
            list(tabs.comments(probe))

    def test_loser_cannot_send_even_with_the_winning_slot(self):
        ids = [[i]*16 for i in range(1, 5)]
        steps = []
        for i, operation in enumerate(ids):
            if i == 2:
                steps.append(dict(stored=ids[0], restored=ids[0], sends=0))
            steps.append(dict(tab=i%2+1, key=operation, accepted=i%2 == 0, stored=ids[i//2*2],
                              expected=None if i < 2 else ids[0], sends=[] if i%2 else [operation]))
        probe = dict(competition=steps)
        rows = list(tabs.contest(probe))
        self.assertEqual(rows[2][2], dict(slot=1, expected=1, sent=0))
        steps[-1]['sends'] = [ids[3]]
        with self.assertRaisesRegex(ValueError, 'contest send'):
            list(tabs.contest(probe))

    def test_file_callback_requires_correlation_and_peer_endpoint(self):
        record = [[1]*16, [2]*16, 'attachment']
        first = [dict(op=op, slots=[record]) for op in ['save', 30, 140, 'check', 40, 150]]
        first[0].update(record=record, accepted=True)
        first[1].update(id=4, key=record[0])
        first[2].update(id=4)
        first[3].update(edges=0)
        first[4].update(id=5, key=record[1])
        first[5].update(id=5)
        first.append(dict(op='clear', slots=[], accepted=True, record=record))
        second = [dict(op='save', slots=[], accepted=False, record=record)]
        data = dict(tabs=[first, second], fileId=record[2], files=[['7', record[2]]], company='6',
                    edges=[[1, '6', 1, '7', 2]])
        row = dict(evidence=data, events=[1001, 1030, 1140, 1040, 1150, 2003])
        self.assertEqual(list(tabs.files(row))[-1][2], dict(slot=0, stale=1))
        first[5]['id'] = 4
        with self.assertRaisesRegex(ValueError, 'uncorrelated'):
            list(tabs.files(row))
        first[5]['id'] = 5
        data['edges'][0][3] = '8'
        with self.assertRaisesRegex(ValueError, 'endpoints'):
            list(tabs.files(row))
