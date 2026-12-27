"""Require actual worker progress independently of TLC's generated state count."""
import json
from pathlib import Path
import tempfile
import unittest

from deep_simulation import DEPTH, WINDOW, lost_retry, progress


class DeepSimulationTests(unittest.TestCase):
    def test_depth_and_per_queue_progress(self):
        lines = ['Running Random Simulation with seed 17 with 1 worker on 4 cores']
        for step in range(0, DEPTH+1, WINDOW):
            counts = ', '.join([str(step // 16)] * 4)
            lines.append(f'<<"deep", {step}, <<{counts}>>, <<{counts}>>>>')
        lines.extend([f'Progress: 999999 states checked, 1 traces generated (trace length: mean={DEPTH+1}, var(x)=0, sd=0)',
                      'Simulation using seed 17 and aril 0', 'Finished in 04s'])
        text = '\n'.join(lines)
        self.assertEqual(progress(text, 17)['depth'], DEPTH)
        for bad in (text.replace(lines[-4], ''), text.replace('mean=20001', 'mean=1001'),
                    text.replace(lines[2], lines[2].replace('62,', '0,', 1)),
                    text.replace('seed 17', 'seed 18'), text.replace('Finished in 04s', '')):
            with self.assertRaises(RuntimeError):
                progress(bad, 17)

    def test_control_requires_lost_retry_not_just_nonzero_exit(self):
        with tempfile.TemporaryDirectory() as tmp:
            trace = Path(tmp) / 'control.json'
            error = 'Error: Invariant Balance is violated.'
            states = [[n+1, dict(steps=n, s=dict(q=[1, 1, 1, 1], retry=[2]))] for n in range(WINDOW+2)]
            states[-1][1]['s']['retry'] = []
            trace.write_text(json.dumps(dict(counterexample=dict(state=states))))
            with self.assertRaisesRegex(RuntimeError, 'Incomplete'):
                lost_retry(12, error, trace)
            q, served, restored = [0]*4, [0]*4, [0]*4
            states = []
            def record(retry):
                state = dict(steps=len(states), s=dict(q=q.copy(), retry=retry),
                             served=served.copy(), restored=restored.copy())
                states.append([len(states)+1, state])
            record([])
            q = [3]*4
            record([])
            for n in range(334):
                j = n % 4
                served[j] += 1
                q[j] -= 1
                record([])
                record([j+1])
                restored[j] += 1
                if n < 333:
                    q[j] += 1
                record([])
            edges = [[a, {}, b] for a, b in zip(states, states[1:])]
            trace.write_text(json.dumps(dict(counterexample=dict(state=states, action=edges))))
            self.assertEqual(lost_retry(12, error, trace)['queue'], 2)
            with self.assertRaises(RuntimeError):
                lost_retry(1, error, trace)
            states[-1][1]['s']['q'][1] += 1
            trace.write_text(json.dumps(dict(counterexample=dict(state=states, action=edges))))
            with self.assertRaises(RuntimeError):
                lost_retry(12, error, trace)
