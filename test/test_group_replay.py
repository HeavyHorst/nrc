"""Worker cuts must agree with both the selected TLC branch and captured results."""
import json
from pathlib import Path
import tempfile
import unittest

from group_replay import archive_inputs, confirm, schedule, validate_plan


class GroupReplayTests(unittest.TestCase):
    def test_observation_cut_cannot_be_relabelled(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/'plan.log.trace.json'
            for cut in (2, 3):
                states = [[1, {'s': dict(submitted=0, seen=False)}]]
                actions = []

                def step(op, job, **changes):
                    state = dict(states[-1][1]['s'], **changes)
                    states.append([len(states)+1, {'s': state}])
                    actions.append([states[-2], dict(name=op, context=dict(j=job)), states[-1]])

                for j in range(1, 5):
                    step('Submit', j, submitted=j)
                    if j == cut:
                        step('Observe', 2, seen=True)
                step('Commit', 1, writer='rollback', rc=19, batch=[1, 2, 3], rows=[], published=[])
                path.write_text(json.dumps(dict(counterexample=dict(state=states, action=actions))))
                plan = schedule('group_commit', path, cut)
                self.assertEqual(plan['worker'][cut], ['observe', 2])
                with self.assertRaises(ValueError):
                    schedule('group_commit', path, 5-cut)
                actions[0][2] = states[-1]
                path.write_text(json.dumps(dict(counterexample=dict(state=states, action=actions))))
                with self.assertRaisesRegex(ValueError, 'disconnected'):
                    schedule('group_commit', path, cut)

    def test_joint_hold_requires_both_return_order_and_real_credits(self):
        for first, second, credits in ((3, 6, 5), (6, 3, 4)):
            plan = dict(worker=[['receive', 6], ['release', first]])
            events = [dict(op='receive', job=6, found=True, task_id=2),
                      dict(op='release', job=first, credits=credits, more=first == 3),
                      dict(op='release', job=second, more=second == 3)]
            confirm('concurrent_groups', plan, [[], [], events])
            events[1]['credits'] = 9-credits
            with self.assertRaises(ValueError):
                confirm('concurrent_groups', plan, [[], [], events])
            with self.assertRaises(ValueError):
                confirm('concurrent_groups', plan, [[], [], [events[0], events[2], events[1]]])

    def test_each_branch_needs_its_own_positive_and_negative(self):
        for name in ('group_commit', 'concurrent_groups', 'stream_return'):
            archived = archive_inputs(name)
            self.assertIn('worker_plan/Search_planned.ndjson', archived)
            labels = {label for _, label, _ in archived.values()}
            self.assertEqual(len(labels), 2)
            for label in labels:
                self.assertCountEqual([neg for _, key, neg in archived.values() if key == label], [False, 'result'])
            with self.assertRaisesRegex(ValueError, 'missing'):
                validate_plan(name, None, {'planned': {}}, None)
