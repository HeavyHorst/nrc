"""Check the finite admission replay bridge without compiling Odin."""
from copy import deepcopy
import json
from pathlib import Path
import tempfile
import unittest

from executor_replay import MIB, observations, schedule


def witness(rule):
    # (reason, outstanding, writers), independently of the schedule converter.
    rows = {'Admission': [(0, 1, 1), (2, 1, 1), (2, 1, 1)],
            'BurstReasons': [(0, 1, 1), (0, 2, 1), (0, 3, 1), (0, 4, 1), (3, 4, 1)]}[rule]
    states, edges = [], []
    for j, (status, count, writers) in enumerate([(0, 0, 0), *rows]):
        own = dict.fromkeys('0123456', 0)
        own['1'] = count
        accepted = list(range(1, count+1))
        s = dict(n=j, reason=status, accepted=accepted, pending=accepted, slots=count, writers=writers,
                 bytes=count*MIB, wb=writers*MIB, count=own, wc={**own, '1': writers}, cost={**own, '1': count*MIB},
                 posted=[], held=[], released=[], closed=False, checked=False, second=False)
        states.append([j+1, {'s': s}])
        if j:
            action = dict(name='Attempt', parameters=['j'], location=dict(module='base'), context=dict(j=j))
            edges.append([states[-2], action, states[-1]])
    return dict(vars=['s'], counterexample=dict(state=states, action=edges))


class ExecutorReplayTests(unittest.TestCase):
    def test_schedule_contains_only_inputs_in_tlc_order(self):
        for rule, mode, statuses, writes in [('Admission', 1, [0, 2, 2], [1, 2, 3]),
                                              ('BurstReasons', 2, [0, 0, 0, 0, 3], [1])]:
            plan, reasons = schedule(witness(rule), rule)
            self.assertEqual(plan['mode'], mode)
            self.assertEqual(reasons, statuses)
            self.assertEqual(plan['attempts'], [dict(job=j, key=1, write=j in writes, extra=mode == 1 and j == 2)
                                                for j in range(1, len(statuses)+1)])

    def test_reject_disconnected_unsupported_or_inconsistent_witness(self):
        trace = witness('Admission')
        edges = trace['counterexample']['action']
        edges[0][2] = deepcopy(edges[0][2])
        edges[0][2][1]['s']['bytes'] -= 1
        with self.assertRaisesRegex(ValueError, 'disconnected'):
            schedule(trace, 'Admission')
        for field, value in [('name', 'Publish'), ('context', {'j': 3})]:
            trace = witness('Admission')
            trace['counterexample']['action'][1][1][field] = value
            with self.assertRaisesRegex(ValueError, 'unsupported'):
                schedule(trace, 'Admission')
        for field, value in [('reason', 3), ('bytes', MIB+1), ('pending', []), ('writers', 2)]:
            trace = witness('Admission')
            trace['counterexample']['state'][2][1]['s'][field] = value
            with self.assertRaises(ValueError):
                schedule(trace, 'Admission')

    def test_check_intermediate_balances_and_gate_not_just_last_status(self):
        plan, reasons = schedule(witness('Admission'), 'Admission')
        attempts = [dict(op='attempt', job=j, key=1, write=True, counter=MIB + (j == 2), status=status,
                         accepted=j == 1, credits=1, writers=1, bytes=MIB, writer_bytes=MIB,
                         own_slots=1, own_bytes=MIB, own_writes=1, stop=j) for j, status in enumerate(reasons, 1)]
        done = dict(job=1, more=False, status=0)
        publish = dict(done, op='publish', start=4)
        worker = attempts + [dict(done, op='receive'), dict(done, op='release', credits=0, writers=0, bytes=0,
                                                           writer_bytes=0, own_slots=0, own_bytes=0, own_writes=0)]
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)

            def check():
                for tid, events in enumerate([[publish], [], worker]):
                    (folder / f'1-{tid}.ndjson').write_text('\n'.join(map(json.dumps, events)))
                return observations(folder, plan, reasons)

            self.assertEqual(len(check()), 3)
            for event, field, bad in [(attempts[1], 'own_bytes', 0), (attempts[1], 'status', 3),
                                      (attempts[1], 'accepted', True), (publish, 'start', 2), (worker[-1], 'credits', 1)]:
                good = event[field]
                event[field] = bad
                with self.assertRaises(ValueError):
                    check()
                event[field] = good


if __name__ == '__main__':
    unittest.main()
