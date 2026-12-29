"""Positive trace provenance and denominator checks, without TLC or Odin."""
from collections import Counter
from pathlib import Path
import hashlib
import json
import re
import tempfile
import unittest
from unittest.mock import patch

import real_coverage as real
from run_specular import ALL, APP


class InventoryTests(unittest.TestCase):
    def test_every_campaign_and_application_dispatch(self):
        self.assertEqual(set(real.APPLICATION), APP)
        self.assertEqual(real.CASES.keys() | real.ACTIONS.keys() | APP, ALL)
        self.assertEqual(len(ALL), 40)
        exclusions = set()
        for name in APP:
            rows = dict(real.model_actions(name))
            for op, row in rows.items():
                self.assertTrue(row['reason'])
                if row['status'] == 'excluded':
                    exclusions.add(op)
            for module, names in real.APPLICATION[name].items():
                with self.subTest(module=module):
                    path = real.ROOT / real.model_folder(name) / (module+'.tla')
                    source = path.read_text()
                    # Compare named dispatch alternatives independently of
                    # the replay wrappers and their projected observation.
                    dispatch = re.findall(r'^(?:Step|Action|Next) == (.*(?:\n[ \t]+.*)*)', source, re.M)
                    called = set(re.findall(r'\b[A-Z]\w*\b', ' '.join(dispatch)))
                    defined = set(re.findall(r'^([A-Z]\w*)[ (]', source, re.M))
                    expected = called & defined - {'Step', 'Action', 'Done', 'Initial', 'Clients', 'Tabs',
                                                    'Ops', 'Seed', 'Requests', 'Expiry', 'Edit', 'Run',
                                                    'Refusal', 'Record', 'Shards'}
                    actual = {rows[module+'.'+op]['operator'] for op in names.split()}
                    self.assertLessEqual(expected, actual)
                    if module == 'System':
                        self.assertEqual(set(re.findall(r'x.pc="(\w+)" ->', source)),
                                         {op for op in names.split() if op.islower()})
        self.assertEqual(exclusions, real.EXCLUDED.keys())

    def test_model_only_steps_do_not_supply_implementation_evidence(self):
        # Refills need an exhausted search on both fixed configurations first.
        self.assertEqual(dict(real.model_actions('maintenance'))['Admission.Refill']['status'], 'not covered')
        finish = dict(real.model_actions('browser_storage'))['BrowserStorage.Finish']
        self.assertEqual(finish['status'], 'excluded')
        source = (real.ROOT/finish['model']).read_text()
        changed = source.replace('!.pc=8]', '!.pc=8, !.blob=0]')
        with patch.object(Path, 'read_text', return_value=changed), self.assertRaisesRegex(ValueError, 'Finish'):
            dict(real.model_actions('browser_storage'))

    def test_no_credit_from_summary_or_scenario_alone(self):
        child = dict(status='passed', coverage=dict(reached=500), cases={'negative': {'replay': True}})
        for name in real.CASES:
            result = real.audit(name, child, Path('.'))
            self.assertEqual(result['reached'], 0)
            self.assertEqual(result['denominator'], len(result['missing']))
            self.assertTrue(result['below_target'])
            self.assertIn('below the 90% target', result['headline'])
            json.dumps(result)
        result = real.audit('boundary', child, Path('.'))
        self.assertEqual(result['denominator'], 7)
        self.assertIn('Boundary.Sample', result['missing'])
        self.assertIn('raw', result['actions']['Boundary.Sample']['direct_writes'])
        with self.assertRaisesRegex(ValueError, 'incomplete'):
            real.audit('boundary', dict(status='failed'), Path('.'))

    def test_simulated_callbacks_are_never_real_events(self):
        for name, actions in real.ACTIONS.items():
            labels = {op: ['baseline.ndjson'] for labels in actions.values() for op in labels.split()}
            child = dict(status='passed', models={name: dict(coverage=dict(events=labels))})
            result = real.audit(name, child, Path('.'))
            self.assertEqual(result['reached'], 0)
            self.assertEqual(set(result['missing']), actions.keys())


class EvidenceTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dest = Path(tmp.name)
        (self.dest/'traces').mkdir()
        # The complete close_during_drain order. Retain the cursor and Done
        # marker from each search state; this is a receipt test, not TLC.
        order = [(2, 'publish', 1), (2, 'claim', 1), (2, 'write', 1), (2, 'sample', 1), (0, 'drain', 0),
                 (2, 'publish', 2), (2, 'claim', 2), (1, 'exit', 2), (0, 'clear', 0),
                 (0, 'closed', 0), (0, 'decision', 0), (0, 'take', 1), (0, 'exit', 1), (2, 'check', 0)]
        stats = '16 states generated, 15 distinct states found, 0 states left on queue.'
        case = dict(actions=Counter(op for _, op, _ in order), replay=stats)
        self.child = dict(status='passed', cases={'close_during_drain': case})
        self.events = [[], [], []]
        pc = [1, 1, 1]
        self.states = [dict(pc=pc.copy(), s=dict(checked=False))]
        for i, (lane, op, job) in enumerate(order):
            self.events[lane].append(dict(op=op, job=job, found=i in (0, 2, 3, 5, 6, 8, 9, 10, 11), start=2*i, stop=2*i+1,
                                          counter=int(i in (0, 2, 3, 4, 11, 13)), credits=0,
                                          own_slots=int(i in (0, 11)), own_bytes=0))
            pc[lane] += 1
            self.states.append(dict(pc=pc.copy(), s=dict(checked=op == 'check')))
        self.search = 'Search_close_during_drain'
        self.replay = 'Trace_close_during_drain'
        common = real.ROOT/'test/model_check/sqlite_executor/spec'
        for prefix, module, code in [('Search', 'Trace', 12), ('Trace', 'Audit', 0)]:
            cfg = (common/f'{prefix}.cfg').read_text().replace('Mode = 0', 'Mode = 5')
            self.receipt(prefix+'_close_during_drain', module, code, cfg)
        (self.dest/f'{self.replay}.log').write_text('Finished checking temporal properties\n'
            'Model checking completed. No error has been found.\n'+stats+'\nThe depth of the complete state graph search is 15.')
        printed = ''.join('/\\ pc = <<'+', '.join(map(str, s['pc']))+'>>\n' for s in self.states)
        (self.dest/f'{self.search}.log').write_text('Invariant NoMatch is violated\n'+printed)
        self.witness = self.dest/f'{self.search}.witness.ndjson'
        self.witness.write_text('\n'.join(json.dumps(s['pc']) for s in self.states[1:]))
        self.trace(self.search, 'Trace', 'Advance', self.states)
        source = (common/'Trace.tla').read_text().replace('MODULE Trace', 'MODULE Audit')
        anchor = '    /\\ Matches(t,e,j)'
        (self.dest/'Audit.tla').write_text(source.replace(anchor, anchor+'\n'+real.sensitivity('wakeup', self.events)))
        self.save()
        for stem in (self.search, self.replay):
            files = [self.dest/f'{stem}.ndjson', self.dest/f'{stem}.log.run.json']
            if stem == self.replay:
                files.append(self.witness)
            hashes = {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in files}
            (self.dest/f'{stem}.inputs.json').write_text(json.dumps(hashes))

    def receipt(self, stem, module, code, cfg):
        base = str(self.dest/stem)
        args = ['java', 'tlc2.TLC', '-dumptrace', 'json', base+'.log.trace.json', '-config', base+'.cfg', module+'.tla']
        (self.dest/f'{stem}.cfg').write_text(cfg)
        (self.dest/f'{stem}.log.run.json').write_text(json.dumps(dict(command=args, exit_code=code)))
        start = dict(log=base+'.log', receipt=base+'.log.run.json')
        (self.dest/f'{stem}.runner').write_text(json.dumps(start)+'\n'+json.dumps(dict(start, exit_code=code)))

    def test_negative_control_requires_its_own_wrapper_and_receipt(self):
        self.dest = self.dest/'controls'
        self.dest.mkdir()
        cfg = 'INIT Start\nNEXT Step\nINVARIANT Missing\n'
        self.receipt('saved_guard', 'EnvelopeTrace', 0, cfg)
        (self.dest/'saved_guard.log').write_text('Model checking completed. No error has been found.\n'
            '4 distinct states found, 0 states left on queue\ndepth of the complete state graph search is 3')
        wrapper = self.dest/'saved_guard.tla'
        wrapper.write_text('Log == <<1>>')
        args = (self.dest, 'saved_guard', 'EnvelopeTrace', cfg, wrapper.read_text(),
                dict(distinct=4, depth=3, exhausted=True))
        real.checked_control(*args)
        log = self.dest/'saved_guard.log'
        text = log.read_text()
        from model_hunts import replay_receipt
        receipt = self.dest/'saved_guard.replay.json'
        receipt.write_text(json.dumps(replay_receipt(self.dest, 'saved_guard', wrapper)))
        real.audit_replays(self.dest)
        # A different successful control may have identical graph statistics.
        log.write_text('another invocation\n'+text)
        real.checked_control(*args)
        with self.assertRaisesRegex(ValueError, 'replay receipt'):
            real.audit_replays(self.dest)
        for invalid in (text.replace('0 states', '10 states'), text.split('depth')[0], text.replace('4 distinct', '5 distinct')):
            log.write_text(invalid)
            with self.assertRaises(ValueError):
                real.checked_control(*args)
        log.write_text(text)
        wrapper.write_text('Log == <<2>>')
        with self.assertRaises(ValueError):
            real.checked_control(*args)
        wrapper.write_text(args[4])
        (self.dest/'saved_guard.log.run.json').unlink()
        with self.assertRaises(ValueError):
            real.checked_control(*args)

    def trace(self, stem, module, action, states):
        rows = list(enumerate(states, 1))
        step = dict(name=action, location=dict(module=module))
        edges = [[left, step, right] for left, right in zip(rows, rows[1:])]
        (self.dest/f'{stem}.log.trace.json').write_text(json.dumps(dict(counterexample=dict(state=rows, action=edges))))

    def save(self):
        for i, lane in enumerate(self.events):
            (self.dest/f'traces/5-{i}.ndjson').write_text('\n'.join(map(json.dumps, lane)))
        for stem in (self.replay, self.search):
            (self.dest/f'{stem}.ndjson').write_text('\n'.join(map(json.dumps, self.events)))

    def test_event_only_is_not_every_fieldless_event(self):
        result = real.audit('wakeup', self.child, self.dest)
        self.assertEqual((result['reached'], result['sampled'], result['event_only']), (9, 8, 1))
        self.assertIn('without event-only', result['headline'])
        self.assertEqual(result['actions']['claim']['fields'], ['found'])
        self.assertEqual(result['actions']['write']['fields'], ['counter', 'found'])
        self.assertEqual(result['actions']['exit']['status'], 'event only')
        self.assertEqual(result['actions']['sample']['status'], 'excluded')

    def test_write_requires_its_own_kernel_read(self):
        sample = self.events[2][3]
        for actor in (0, 2):
            sample['job'] = actor
            self.save()
            with self.assertRaisesRegex(RuntimeError, 'post-write eventfd sample'):
                real.merge(self.dest/'traces', 5, 'wakeup')
        self.events[2].remove(sample)
        self.save()
        with self.assertRaisesRegex(RuntimeError, 'post-write eventfd sample'):
            real.merge(self.dest/'traces', 5, 'rearm')

    def test_retained_fault_not_silent_wal_steps(self):
        from run_browser_recovery import vector
        child = dict(status='passed', replays={'chat1': dict(invariant='Missing', witness_steps=10)})
        self.receipt('chat1', 'Trace', 12, 'INIT Start\nNEXT Step\nINVARIANT Missing\n')
        (self.dest/'chat1.log').write_text('Invariant Missing is violated')
        events = [[0, 1], [4, 81], [3], [2, 0, 0], [1, 21, 1], [9], [2, 0, 1, 1, 41], [2, 0, 1, 1, 41], [19, 1]]
        (self.dest/'chat1.json').write_text(json.dumps(events))
        source = (real.ROOT/'test/run_retained_model.py').read_text()
        wrapper = source.split("trace.write_text(rf'''", 1)[1].split("'''", 1)[0]
        (self.dest/'chat1.tla').write_text(wrapper.replace('{log}', '<<'+','.join(map(vector, events))+'>>'))
        pcs = 'start stage exit restart page retry conflict verify observer broadcasts done'.split()
        states = [dict(cursor=i, s=dict(pc=pc, event=events[i-1] if i and pc != 'exit' else [], run=int(i>0)))
                  for i, pc in zip([0, 1, *range(1, 10)], pcs, strict=True)]
        self.trace('chat1', 'Trace', 'Match', states)
        result = real.retained(child, self.dest)
        self.assertEqual(set(result), {'Retained.Exit'})
        self.assertEqual(result['Retained.Exit']['fields'], ['ExitCode'])
        states[3]['s']['pc'] = 'done'
        self.trace('chat1', 'Trace', 'Match', states)
        with self.assertRaisesRegex(ValueError, 'wrong Exit edge'):
            real.retained(child, self.dest)
        states[3]['s']['pc'] = 'restart'
        states[2]['cursor'] = 2
        self.trace('chat1', 'Trace', 'Match', states)
        with self.assertRaisesRegex(ValueError, 'wrong consuming step'):
            real.retained(child, self.dest)

    def test_intermediate_write_is_checked_even_when_terminal_matches(self):
        logs = [[[1, 2, 1, 3, 1, 3, 128, 0, 1], [1, 1, 1, 3, 1, 4, 128, 0, 2]]]
        states = [dict(i=1, s=dict(phase=0))]
        for phase, actor, color in [(1, 2, 3), (2, 1, 4)]:
            row = dict(name=3, body=1, color=color, priority=128, status=0)
            states.append(dict(i=1, s=dict(phase=phase, mode=1, actor=actor, ok=1, row=row, commits=phase)))
        real.written_events('unversioned', states, logs)
        states[1]['s']['row']['color'] = 4
        with self.assertRaisesRegex(ValueError, 'wrong consuming step'):
            real.written_events('unversioned', states, logs)

    def test_guarded_replay_must_consume_the_correct_row(self):
        states = [dict(i=1, j=1, s=dict(phase=0))]
        logs = [[[1, 3, 1, 1, 1]]]
        for j, phase in enumerate([1, 2, 3, 4, 6], 2):
            s = dict(phase=phase, kind=1, pair=3, winner=1, ok=int(phase in (1, 6)),
                     value=0, history=2, receipts=[1], extra=0, rev=0)
            states.append(dict(i=1, j=j, s=s))
            if phase != 1:
                logs[0].append([1, 3, 1, phase, int(phase == 6), 0, 2, 1, 0, 0, 0, 0])
        real.written_events('guarded', states, logs)
        states[3]['j'] = 5
        with self.assertRaisesRegex(ValueError, 'invalid action'):
            real.written_events('guarded', states, logs)

    def test_observation_must_match_the_successful_invocation(self):
        self.events[2][1]['found'] = 0  # Python equality treats false and zero alike.
        (self.dest/'traces/5-2.ndjson').write_text('\n'.join(map(json.dumps, self.events[2])))
        with self.assertRaisesRegex(ValueError, 'differs from emitted'):
            real.audit('wakeup', self.child, self.dest)
        self.events[2][1]['found'] = True
        self.save()  # Same cursors, all three copies now agree on the wrong bit.
        with self.assertRaisesRegex(ValueError, 'changed TLC inputs'):
            real.audit('wakeup', self.child, self.dest)

    def test_reject_truncated_and_changed_traces(self):
        self.witness.write_text('[2,1,1]\n')
        with self.assertRaisesRegex(ValueError, 'incomplete replay'):
            real.audit('wakeup', self.child, self.dest)
        (self.dest/'traces/5-0.ndjson').write_text(json.dumps(dict(self.events[0][0], counter=2)))
        with self.assertRaisesRegex(ValueError, 'differs from emitted'):
            real.audit('wakeup', self.child, self.dest)

    def test_missing_reading_or_temporal_success(self):
        del self.events[2][1]['found']
        self.save()
        with self.assertRaisesRegex(ValueError, 'missing fields'):
            real.audit('wakeup', self.child, self.dest)
        (self.dest/f'{self.replay}.log').write_text('Temporal properties violated')
        with self.assertRaisesRegex(ValueError, 'unexpected replay result'):
            real.audit('wakeup', self.child, self.dest)

    def test_wrong_search_order_even_when_both_end_at_same_cursors(self):
        self.states[1]['pc'] = [2, 1, 1]
        self.states[2]['pc'] = [2, 1, 2]
        self.states[3]['pc'] = [2, 1, 3]
        self.trace(self.search, 'Trace', 'Advance', self.states)
        with self.assertRaisesRegex(ValueError, 'search mismatch'):
            real.audit('wakeup', self.child, self.dest)

    def test_disconnected_or_nonterminal_search(self):
        path = self.dest/f'{self.search}.log.trace.json'
        data = json.loads(path.read_text())
        data['counterexample']['action'][1][0][1]['pc'][0] += 1
        path.write_text(json.dumps(data))
        with self.assertRaisesRegex(ValueError, 'disconnected'):
            real.audit('wakeup', self.child, self.dest)
        self.states[-1]['s']['checked'] = False
        self.trace(self.search, 'Trace', 'Advance', self.states)
        with self.assertRaisesRegex(ValueError, 'incomplete replay'):
            real.audit('wakeup', self.child, self.dest)

    def test_witness_consumer_and_receipt_are_required(self):
        path = self.dest/'Audit.tla'
        path.write_text(path.read_text().replace("pc' = Witness[Index]", 'TRUE'))
        with self.assertRaisesRegex(ValueError, 'witness consumer'):
            real.audit('wakeup', self.child, self.dest)
        (self.dest/f'{self.replay}.log.run.json').unlink()
        with self.assertRaisesRegex(ValueError, 'missing runner receipt'):
            real.audit('wakeup', self.child, self.dest)

    def test_duplex_run_requires_every_send_dispatch(self):
        from run_executor_model import duplex_runs
        begin = dict(op='begin', job=1, tx=3, rx=0, credits=3, kernel=0, left=3,
                     last_rx=True, tail=2, produced=2, consumed=0)
        sends = [dict(begin, op='tx', tx=n, left=n, credits=n+1, last_rx=False) for n in (2, 1, 0)]
        self.assertEqual(duplex_runs([begin, *sends]), [begin, dict(sends[-1], job=3)])
        for field in ('left', 'credits', 'job', 'tx', 'tail', 'last_rx'):
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, 'individual duplex'):
                duplex_runs([begin, sends[0], dict(sends[1], **{field: 9}), sends[2]])
        with self.assertRaisesRegex(ValueError, 'individual duplex'):
            duplex_runs([begin, dict(sends[-1], job=3)])

    def test_handoff_readings_require_replayed_fields(self):
        for model, op, field in [('admission', 'attempt', 'charge'), ('rearm', 'refill', 'counter'),
                                 *(('duplex', op, 'left') for op in 'begin end returned rx supply tx'.split()),
                                 ('recovery', 'callback', 'picked'), ('recovery', 'retire', 'pending'),
                                 ('recovery', 'retry', 'sqe'),
                                 ('recovery', 'cancel', 'cancelled'), ('sqlite_crash', 'receive', 'queue_empty')]:
            self.assertIn(op, {k for names in real.READINGS[model] for k in names.split()})
            row = real.audit(model, dict(status='passed', cases={}), self.dest)['actions'][op]
            self.assertEqual(row['status'], 'not covered')
            self.assertIn(field, row['fields'])
            sample = {k: 0 for fields in real.inventory(model).values() for k in fields}
            sample[field] = False if field in ('cancelled', 'queue_empty', 'pending') else 1
            guard = next(line for line in real.sensitivity(model, [[sample]]).splitlines()
                         if f'e.op = "{op}"' in line and f'!.{field} =' in line)
            self.assertIn('~@' if isinstance(sample[field], bool) else '@+1', guard)


if __name__ == '__main__':
    unittest.main()
