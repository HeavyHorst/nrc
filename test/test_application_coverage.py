"""Application observation/consuming-edge checks, independent of the TLC runner."""
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import real_coverage as real


class ApplicationCoverage(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dest = Path(tmp.name)
        self.paths = {}
        proof = patch.object(real, 'application_path', side_effect=lambda _, stem, *args: self.paths[stem])
        proof.start()
        self.addCleanup(proof.stop)

    def save(self, stem, data):
        (self.dest/f'{stem}.json').write_text(json.dumps(data))

    def audit(self, name, **summary):
        return real.audit(name, dict(status='passed', replays=dict.fromkeys(self.paths), **summary), self.dest)

    def test_graph_requires_actual_rpc_membership_and_callback(self):
        empty = [0, 0, 0, 0, 0, 0, 1]
        writer = dict(frames=[[140, 1, 8], [140, 2, 9], [151, 4, 0], [142, 3, 0], [142, 1, 0],
                              [141, 1, 11], [140, 3, 12], [150, 4, 13]], state=empty,
                      answers=[[11, 'Asset no longer exists'], [12, 'Asset no longer exists'], [13, 'Edge no longer exists']])
        steps = [dict(start=empty, end=empty, pending=p, answer=a.copy())
                 for p, a in zip(([0, 1, 1], [0, 0, 1], [0, 0, 0]), writer['answers'])]
        row = dict(action=2, cut=0, ids=[1, 2, 3, 4], sent=[11, 12, 13], steps=steps, writer=writer,
                   before=empty, peer=dict(immediate=empty, state=empty))
        self.paths['graph'] = [dict(i=1, j=j, s=dict(event=e, op=2, reply=0, cut=0, remote=j>1,
                                                    pending=p, a=empty, b=empty, db=empty))
                               for j, (e, p) in enumerate([(0, [1, 2, 3]), (4, [1, 2, 3]),
                                                           (1, [2, 3]), (2, [3]), (3, [])], 1)]

        def audit():
            self.save('traces', [row, {}])
            self.save('observed', [dict(row, db=empty, history=[]), {}])
            return self.audit('graph', histories=1, replay={})

        result = audit()
        self.assertEqual(result['missing'], ['Graph.Read', 'Graph.Remote'])
        self.assertEqual(len(result['actions']['Graph.Ack']['traces']), 3)
        steps[0]['pending'][0] = 1
        with self.assertRaisesRegex(ValueError, 'consuming step'):
            audit()
        steps[0]['pending'][0] = 0
        # The final answer list alone would also accept a delayed callback.
        answer = steps[1].pop('answer')
        with self.assertRaisesRegex(ValueError, 'synchronous graph callback'):
            audit()
        steps[1]['answer'] = answer
        writer['answers'][2][0] = 12
        with self.assertRaisesRegex(ValueError, 'uncorrelated'):
            audit()

    def test_cascade_reconnect_requires_each_cache_sample(self):
        offline = [0, 1, 1, 0, 1, 1, 0, 0, 0, 0, 1, 1, 1, 1, 1, 0, 0]
        initial = [0]*5 + [1] + [0]*11
        reloaded = initial.copy()
        reloaded[6] = 1
        log = [[0, 0, 1, 0], [11, *offline], [12, *initial], [13, *reloaded], [*reloaded, 0, 0, 1, 0]]
        states = [dict(i=1, j=2, s=dict(event=0, phase=0, tx=0, k=0, who=1, late=0))]
        for j, (event, phase, view) in enumerate([(11, 2, offline), (12, 3, initial), (13, 4, reloaded)], 3):
            states.append(dict(i=1, j=j, s=dict(event=event, phase=phase, v=view, db=reloaded)))
        self.assertEqual(len(list(real.browser_events('cascade', states, [log]))), 3)
        initial[9] = 1  # stale endpoint index, final reload still correct
        with self.assertRaisesRegex(ValueError, 'consuming step'):
            list(real.browser_events('cascade', states, [log]))
        initial[9] = 0
        states[2]['s']['phase'] = 2
        with self.assertRaisesRegex(ValueError, 'reconnect phase'):
            list(real.browser_events('cascade', states, [log]))

    def test_monitor_reads_do_not_prove_crash_or_retry(self):
        for phase in (1, 2):
            label = f'commit{phase}'
            events = [[0, phase], [1]+[phase-1]*6, [2, 1, phase-1], [3]+[1]*6]
            self.save(label, events)
            self.paths[label] = [dict(cursor=i, s=dict(pc=pc, phase=phase, event=events[i-1] if i else [],
                                                      rows=[phase-1 if i < 3 else 1]*6, replay=phase-1 if i >= 3 else 0))
                                 for i, pc in enumerate(['start', 'inspect', 'retry', 'verify', 'done'])]
        result = self.audit('monitoring')
        self.assertEqual(result['reached'], 2)
        self.assertIn('MonitorCommit.Retry', result['missing'])
        self.assertIn('MonitorCommit.Crash', result['missing'])
        self.paths['commit2'][3]['s']['rows'][4] = 2
        with self.assertRaisesRegex(ValueError, 'Verify'):
            self.audit('monitoring')

    def test_history_requires_ordered_message_identities(self):
        events = [[0, 5], [3], [2, 0, 5, 5, 55]]
        self.save('chat5', events)
        self.paths['chat5'] = [dict(cursor=i, s=dict(pc=pc, event=events[i-1] if i else [], run=5,
                                                    rows=[41, 2, 3, 4, 55], floor=4, synced=5))
                               for i, pc in enumerate(['start', 'stage', 'long', 'done'])]
        child = dict(replays=dict.fromkeys(self.paths))
        result = real.retained(child, self.dest)
        self.assertEqual(result['Retained.ReadBack']['traces'], ['chat5.json[2]'])
        self.assertNotIn('Retained.Expire', result)
        self.paths['chat5'][2]['s']['rows'][-1] = 44
        with self.assertRaisesRegex(ValueError, 'ReadBack'):
            real.retained(child, self.dest)
