"""Check the finite admission replay bridge without compiling Odin."""
from copy import deepcopy
import itertools
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from executor_replay import (MIB, ORDERS, ORDER_CFG, minimal, observations, order_evidence,
                             order_plan, order_status, read_orders, schedule, validate_orders)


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

    def test_publication_can_overlap_receive_but_not_start_after_it(self):
        # With no releases before the retry, both attempts 6 and 7 hit the full port.
        plan = order_plan(())
        worker, publishes = [], []
        for op, jobs in [('attempt', range(1, 7)), ('receive', range(1, 6)),
                         ('attempt', [7]), ('release', range(1, 6))]:
            for j in jobs:
                start = 10 * len(worker)
                key = j if j <= 5 else 1
                slots = 5-j if op == 'release' else min(j, 5) if op == 'attempt' else 5
                own = int(op != 'release')
                event = dict(op=op, job=j, key=key, start=start, stop=start+5, status=0, more=False,
                             failed=False, credits=slots, bytes=slots*MIB, writers=own, writer_bytes=own*MIB,
                             own_slots=own, own_bytes=own*MIB, own_writes=own if key == 1 else 0)
                if op == 'attempt':
                    event.update(write=key == 1, counter=MIB, accepted=j <= 5, status=0 if j <= 5 else 3)
                if op == 'receive':
                    # Push happens within both intervals; its probe finishes after receive.
                    publishes.append(dict(event, op='publish', start=start+3, stop=start+7))
                worker.append(event)
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder/'inputs.json').write_text(json.dumps(plan))
            test = dict(name='test_admission_replay', success=True, fail_reason=None)
            (folder/'result.json').write_text(json.dumps(dict(total=1, success=1, packages=dict(workspace_db=[test]))))

            def check():
                for tid, events in enumerate((publishes[:1], publishes[1:], worker)):
                    (folder/f'5-{tid}.ndjson').write_text('\n'.join(map(json.dumps, events)))
                return order_status(folder, ())

            self.assertEqual(check(), 3)
            for event, field, bad in [(worker[0], 'start', False), (publishes[0], 'stop', 67.0)]:
                good = event[field]
                event[field] = bad
                with self.assertRaisesRegex(ValueError, 'invalid job or interval'):
                    check()
                event[field] = good
            for event in publishes[1:]:
                event['start'] += 100
                event['stop'] += 100
            with self.assertRaisesRegex(ValueError, 'received job 2 before publication'):
                check()

    def test_search_must_cover_each_order_not_just_each_released_set(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder/'Orders.tla').write_text(ORDERS)
            (folder/'orders.cfg').write_text(ORDER_CFG)
            (folder/'orders.log.run.json').write_text(json.dumps(dict(
                command=['-config', 'orders.cfg', 'Orders.tla'], exit_code=0)))
            lines = ['<<"retry", <<>>, 3>>']
            for n in (1, 2, 3):
                for ids in itertools.permutations('12345', n):
                    lines.append(f'<<"retry", <<{", ".join(ids)}>>, 0>>')
            end = ('\nModel checking completed. No error has been found.\n'
                   '420 distinct states found, 0 states left on queue.\n'
                   'The depth of the complete state graph search is 21.\n')
            log = folder/'orders.log'
            log.write_text('\n'.join(lines)+end)
            self.assertEqual(len(read_orders(folder)[0]), 86)
            for replacement in ['', lines[-2], lines[-1].replace('0>>', '3>>')]:
                log.write_text('\n'.join(lines[:-1]+[replacement])+end)
                with self.assertRaises(ValueError):
                    read_orders(folder)

    def test_minimize_same_retry_failure_not_just_any_divergence(self):
        failures = {(3, 2, 4): (0, 2), (3,): (0, 1), (2, 4): (0, 2), (4, 3): (0, 2)}
        self.assertEqual(minimal((3, 2, 4), failures), (2, 4))
        failures[(4,)] = (0, 2)
        self.assertEqual(minimal((3, 2, 4), failures), (4,))
        for invalid in [(0,), (1, True), (False,), (6,), (1, 1), (1, 2, 3, 4)]:
            with self.assertRaises(ValueError):
                order_plan(invalid)

    def test_regression_requires_fresh_reproduction_and_passing_controls(self):
        orders = {(): 3, (1,): 0, (2,): 0, (3,): 0, (2, 3): 0, (3, 2): 0, (1, 2): 0}
        broken = set()

        def status(dest, order):
            if str(dest) in broken:
                return 1
            return 2 if 'mutant' in dest.parts and order and 1 not in order else orders[order]

        with patch('executor_replay.read_orders', return_value=(orders, {})), \
                patch('executor_replay.order_status', side_effect=status):
            evidence = order_evidence(Path('.'))
            self.assertEqual(evidence['divergences'], 4)
            self.assertEqual(evidence['reductions']['release_32'], 'release_3')
            self.assertEqual(evidence['reductions']['release_23'], 'release_2')
            self.assertEqual(set(evidence['regressions']), {'release_2', 'release_3'})
            for dest in ('original/release_2', 'mutant/release_12', 'mutant/regressions/release_3'):
                broken.add(dest)
                with self.assertRaises(ValueError):
                    validate_orders(Path('.'), evidence)
                broken.clear()
            evidence['reductions'].clear()
            with self.assertRaises(ValueError):
                validate_orders(Path('.'), evidence)


if __name__ == '__main__':
    unittest.main()
