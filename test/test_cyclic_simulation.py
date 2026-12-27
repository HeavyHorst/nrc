"""Reject incomplete samples and controls without a sustained competing workload."""
import json
from pathlib import Path
import tempfile
import unittest

from cyclic_simulation import DEPTH, WINDOW, progress, witness


class CyclicTests(unittest.TestCase):
    def test_samples(self):
        for model in ('rearm', 'starvation'):
            lines = ['Running Random Simulation with seed 17 with 1 worker on 4 cores']
            for step in range(0, DEPTH+1, WINDOW):
                if model == 'rearm':
                    c = d = step//32
                    a = b = c+1
                else:
                    a, b = step*12, step//5*1024
                    c, d = max(0, a-32), max(0, b-1)
                lines.append(f'<<"cyclic", {step}, <<{a}, {b}>>, <<{c}, {d}>>>>')
            lines.extend([f'1 traces generated (trace length: mean={DEPTH+1}, var(x)=0, sd=0)',
                          'Simulation using seed 17 and aril 0', 'Finished in 04s'])
            text = '\n'.join(lines)
            self.assertEqual(progress(model, text, 17)['served'], [c, d])
            if model == 'rearm':
                with self.assertRaises(RuntimeError):
                    progress(model, text.replace(lines[-4], f'<<"cyclic", {DEPTH}, <<{a+219}, {b+219}>>, <<{c+219}, {d+219}>>>>'), 17)
            for bad in (text.replace(lines[2], ''), text.replace('seed 17', 'seed 18'),
                        text.replace(lines[-4], f'<<"cyclic", {DEPTH}, <<{a}, {b}>>, <<{c}, {d-2}>>>>'),
                        text.replace(lines[-4], lines[-5].replace(str(DEPTH-WINDOW), str(DEPTH), 1))):
                with self.assertRaises(RuntimeError):
                    progress(model, bad, 17)

    def test_stall_needs_a_closed_busy_loop(self):
        def check(model, loop):
            states = [[i, s] for i, s in enumerate([{}, *loop])]
            edges = [[a, {}, b] for a, b in zip(states, states[1:]+[states[1]])]
            path.write_text(json.dumps(dict(counterexample=dict(state=states, action=edges))))
            return witness(model, path, True)['cycle_length']

        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/'trace.json'
            rearm = [dict(s=dict(todo=[1], active=[1], last=2)),
                     dict(s=dict(todo=[1, 2], active=[1, 2], last=0))]
            self.assertEqual(check('rearm', rearm), 2)
            with self.assertRaises(RuntimeError):
                check('rearm', [dict(s=dict(todo=[1, 2], active=[1, 2], last=2))] * 2)
            rearm[1]['s']['todo'] = [2]
            with self.assertRaises(RuntimeError):
                check('rearm', rearm)
            sockets = [dict(x=dict(phase=p, carry=1, oldLeft=1, ready=n, batch=1024))
                       for p, n in [('tick', 4), ('post', 4), ('pre', 0)]]
            self.assertEqual(check('starvation', sockets), 3)
            with self.assertRaises(RuntimeError):
                check('starvation', sockets[:1])
            sockets[1]['x']['oldLeft'] = 0
            with self.assertRaises(RuntimeError):
                check('starvation', sockets)
