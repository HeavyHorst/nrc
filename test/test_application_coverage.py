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

    def test_graph_cascade_control_archives(self):
        import run_graph_model
        import run_cascade_model
        from run_browser_recovery import vector

        for name, count, generate, required in [
                ('graph', 8, run_graph_model.controls, ['read_child', 'remote_dead', 'remote_store']),
                ('cascade', 28, run_cascade_model.controls, ['stage_queue', 'publish_queue', 'deliver_before', 'close_before'])]:
            logs = [[[i+2]*36 for _ in range(11)] for i in range(count)]
            (self.dest/f'{name}.tla').write_text('Log == <<DATA>>')
            stats = {}
            for stem, wrong in generate(logs):
                stats[stem] = dict(distinct=4, depth=3, exhausted=True)
                base = str(self.dest/stem)
                args = ['java', 'tlc2.TLC', '-dumptrace', 'json', base+'.log.trace.json',
                        '-config', base+'.cfg', name.title()+'Trace.tla']
                self.save(stem+'.log.run', dict(command=args, exit_code=0))
                start = dict(log=base+'.log', receipt=base+'.log.run.json')
                (self.dest/f'{stem}.runner').write_text(json.dumps(start)+'\n'+json.dumps(dict(start, exit_code=0)))
                (self.dest/f'{stem}.cfg').write_text('INIT Start\nNEXT Step\nINVARIANT Missing\n')
                (self.dest/f'{stem}.log').write_text('Model checking completed. No error has been found.\n'
                    '4 distinct states found, 0 states left on queue\ndepth of the complete state graph search is 3')
                (self.dest/f'{stem}.tla').write_text('Log == <<<<'+','.join(map(vector, wrong))+'>>>>')
            args = (name, dict(negative=stats), self.dest, logs, 'DATA')
            real.browser_controls(*args)
            for stem in required:
                result = stats.pop(stem)
                with self.assertRaisesRegex(ValueError, 'control results'):
                    real.browser_controls(*args)
                stats[stem] = dict(result, depth=4)
                with self.assertRaisesRegex(ValueError, 'control statistics'):
                    real.browser_controls(*args)
                stats[stem] = result
                for suffix, replacement, error in [('tla', 'Log == <<>>', 'control projection'),
                                                    ('log.run.json', None, 'runner receipt')]:
                    path = self.dest/f'{stem}.{suffix}'
                    original = path.read_text()
                    if replacement is None:
                        path.unlink()
                    else:
                        path.write_text(replacement)
                    with self.assertRaisesRegex(ValueError, error):
                        real.browser_controls(*args)
                    path.write_text(original)

    def connected_browser(self, name, states):
        # Rebuild both copies of every endpoint, so connectivity still passes
        # after corruption and only the transition semantics can reject it.
        module = name.title()+'Trace'
        step = dict(name='Step', location=dict(module=module))
        numbered = list(enumerate(states, 1))
        actions = [[left, step, right] for left, right in zip(numbered, numbered[1:])]
        self.save(name+'.log.trace', dict(counterexample=dict(state=numbered, action=actions)))
        return real.connected(self.dest, name, module, 'Step')

    def test_graph_requires_actual_rpc_membership_and_callback(self):
        empty = [0, 0, 0, 0, 0, 0, 1]
        writer = dict(frames=[[140, 1, 8], [140, 2, 9], [151, 4, 0], [142, 3, 0], [142, 1, 0],
                              [141, 1, 11], [140, 3, 12], [150, 4, 13]], state=empty,
                      answers=[[11, 'Asset no longer exists'], [12, 'Asset no longer exists'], [13, 'Edge no longer exists']])
        steps = [dict(start=empty, end=empty, pending=p, answer=a.copy())
                 for p, a in zip(([0, 1, 1], [0, 0, 1], [0, 0, 0]), writer['answers'])]
        first = [1,0,0,0,0,0,1]
        live = [2,1,1,1,1,1,1]
        response = [[142,3,0],[142,1,14]]
        samples = [[dict(frame=f, start=view, end=empty, dead=[1,1,1]) for f in frames]
                   for frames, view in ((writer['frames'][2:5], first), (response, live))]
        row = dict(action=2, cut=0, ids=[1, 2, 3, 4], sent=[11, 12, 13], steps=steps, writer=writer,
                   remoteDb=dict(preview=None, child=0, edge=0),
                   remoteCid=14, remoteSamples=samples, before=empty, peer=dict(immediate=empty, state=empty,
                   frames=[[140,1,0],[140,2,0],[141,1,0],[140,3,0],[150,4,0],*response]))
        self.paths['graph'] = [dict(i=1, j=j, s=dict(event=e, op=2, reply=0, cut=0, remote=j>1,
                                                    pending=p, a=empty if e else first, b=empty if e else live,
                                                    dead=[1,2,3] if e else [], db=empty if e else live))
                               for j, (e, p) in enumerate([(0, [1, 2, 3]), (4, [1, 2, 3]),
                                                           (1, [2, 3]), (2, [3]), (3, [])], 1)]

        def audit():
            self.save('traces', [row, {}])
            self.save('observed', [dict(row, db=empty, history=[]), {}])
            with patch.object(real, 'browser_controls'):  # single-history fixture
                return self.audit('graph', histories=1, replay={})

        result = audit()
        self.assertEqual(result['missing'], ['Graph.Read'])
        self.assertEqual(len(result['actions']['Graph.Ack']['traces']), 3)
        row['remoteCid'] = 15
        with self.assertRaisesRegex(ValueError, 'remote dispatch'):
            audit()
        row['remoteCid'] = 14
        samples[0][-1]['dead'][1] = 0
        with self.assertRaisesRegex(ValueError, 'consuming step'):
            audit()
        samples[0][-1]['dead'][1] = 1
        row['remoteDb']['edge'] = 1
        with self.assertRaisesRegex(ValueError, 'consuming step'):
            audit()
        row['remoteDb']['edge'] = 0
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

    def test_graph_read_must_consume_its_own_cache_change(self):
        live = [2,1,1,1,1,1,1]
        before = dict(event=0, remote=False, op=1, reply=0, pending=[1,2,3], dead=[], a=[1,0,0,0,0,0,1],
                      db=live, b=live, cut=0)
        silent = dict(before, event=5, a=[2,0,0,0,0,0,1])
        after = dict(silent, a=[2,1,1,0,0,0,1])
        states = [dict(i=1,j=1,s=before), dict(i=1,j=1,s=silent), dict(i=1,j=2,s=after)]
        event = [1,5,0,*after['a'],*silent['a']]
        def first():
            return next(real.browser_events('graph', self.connected_browser('graph', states), [[event, []]]))
        self.assertEqual(first(), (0,event))
        for change in [dict(pending=[1,3]), dict(a=[2,0,0,1,0,1,1]), dict(a=[True,0,0,0,0,0,1]),
                       dict(remote=True), dict(reply=1)]:
            states[1]['s'] = dict(silent, **change)
            with self.assertRaisesRegex(ValueError, 'silent read'):
                first()
        states[1]['s'] = silent
        after['pending'] = [1,3]
        with self.assertRaisesRegex(ValueError, 'child read'):
            first()

    def cascade_stages(self, tx, who, late=0):
        live = [1,1,1,1,1,1,1,0,1,1,1,1,1,1,1,0,0]
        plan = [1,2,4,5,6,7,8,9,10] if late else ([3] if tx else [])+[4,5,7,8,9,10]
        s = dict(event=0, phase=0, tx=tx, k=2*late, who=who, late=late, out=[], pending=plan, db=live, v=live, staged=live)
        states = [dict(i=1,j=2,s=s)]
        for index, event in enumerate(plan, 1):
            out = [] if not tx and who == 2 and event == 4 else s['out']+[event]
            s = dict(s, pending=plan[index:], staged=real.cascade_apply(s['staged'], event), out=out)
            states.append(dict(i=1,j=index+2 if tx else 2,s=s))
        s = dict(s, phase=1, out=[] if tx == 2 else s['out'], db=live if tx == 2 else s['staged'])
        if late:
            s['out'] = [4,5,6,7,8,9,10,1,2]
        states.append(dict(i=1,j=len(plan)+3 if tx else 2,s=s))
        return states

    def test_cascade_batch_needs_stage_and_publish_sites(self):
        states = self.cascade_stages(2, 2)
        live = states[0]['s']['db']
        log = [[2,0,2,0]]+[[14,e,i] for i,e in enumerate([3,4,5,7,8,9,10],1)]+[[15,0,1,0,4,2], [*live,1,0,4,2]]
        self.assertEqual(len(list(real.browser_events('cascade', states, [log]))), 8)
        for index in (1,8):
            log[index][1] ^= 1
            with self.assertRaisesRegex(ValueError, 'consuming step'):
                list(real.browser_events('cascade', states, [log]))
            log[index][1] ^= 1
        for index, change in [(1,dict(out=[4])), (2,dict(staged=live)), (-1,dict(staged=live)), (-1,dict(out=[3]))]:
            with patch.dict(states[index]['s'], change), self.assertRaisesRegex(ValueError, 'wrong stage|publication'):
                list(real.browser_events('cascade', self.connected_browser('cascade', states), [log]))

    def test_cascade_silent_staging_skips_only_requester_direct_edge(self):
        states = self.cascade_stages(0, 2)
        published = states[-1]['s']
        live = published['v']
        deep = [1,1,1,1,0,1,1,0,1,1,0,0,1,1,1,0,0]
        states.append(dict(i=1,j=3,s=dict(published, event=5, v=deep, out=[7,8,9,10])))
        log = [[0,0,2,0],[5,*deep,*live],[]]
        def first():
            return next(real.browser_events('cascade', self.connected_browser('cascade', states), [log]))
        self.assertEqual(first(), (0,log[1]))
        for index, change in [(1,dict(out=[4])), (1,dict(staged=live)), (3,dict(who=1)),
                              (-2,dict(db=live)), (-2,dict(out=[4,5,7,8,9,10])), (-2,dict(v=deep))]:
            with patch.dict(states[index]['s'], change), self.assertRaisesRegex(ValueError, 'wrong stage|publication'):
                first()

    def test_cascade_late_publication_reorders_only_held_replies(self):
        states = self.cascade_stages(0, 1, late=1)
        published = states[-1]['s']
        live = published['v']
        direct = [1,1,1,0,1,1,1,0,0,0,1,1,1,1,1,0,0]
        states.append(dict(i=1,j=3,s=dict(published, event=4, v=direct, out=[5,6,7,8,9,10,1,2])))
        log = [[0,2,1,1],[4,*direct,*live],[]]
        def first():
            return next(real.browser_events('cascade', self.connected_browser('cascade', states), [log]))
        self.assertEqual(first(), (0,log[1]))
        published['out'] = [4,5,6,7,8,9,10,2,1]
        with self.assertRaisesRegex(ValueError, 'wrong publication'):
            first()

    def test_cascade_reconnect_requires_each_cache_sample(self):
        offline = [0, 1, 1, 0, 1, 1, 0, 0, 0, 0, 1, 1, 1, 1, 1, 0, 0]
        initial = [0]*5 + [1] + [0]*11
        reloaded = initial.copy()
        reloaded[6] = 1
        live = [1,1,1,1,1,1,1,0,1,1,1,1,1,1,1,0,0]
        closing = [1,1,1,0,1,1,1,0,0,0,1,1,1,1,1,0,0]
        log = [[0, 0, 1, 0], [4,*closing,*live], [11, *offline,*closing], [12, *initial], [13, *reloaded], [*reloaded, 0, 0, 1, 0]]
        states = self.cascade_stages(0, 1)
        states.append(dict(i=1, j=3, s=dict(states[-1]['s'], event=4, out=[5,7,8,9,10], v=closing)))
        for j, (event, phase, view) in enumerate([(11, 2, offline), (12, 3, initial), (13, 4, reloaded)], 4):
            states.append(dict(i=1, j=j, s=dict(states[-1]['s'], event=event, phase=phase, v=view, out=[])))
        self.assertEqual(len(list(real.browser_events('cascade', states, [log]))), 4)
        for index in (1,2):
            log[index][18] ^= 1
            with self.assertRaisesRegex(ValueError, 'consuming step'):
                list(real.browser_events('cascade', states, [log]))
            log[index][18] ^= 1
        log[3][10] = 1  # stale endpoint index, final reload still correct
        with self.assertRaisesRegex(ValueError, 'consuming step'):
            list(real.browser_events('cascade', states, [log]))
        log[3][10] = 0
        states[-2]['s']['phase'] = 2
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
        child = dict(replays=dict.fromkeys(self.paths))
        result = real.monitor_commit(child, self.dest)
        self.assertEqual(set(result), {'MonitorCommit.Inspect', 'MonitorCommit.Verify'})
        self.paths['commit2'][3]['s']['rows'][4] = 2
        with self.assertRaisesRegex(ValueError, 'Verify'):
            real.monitor_commit(child, self.dest)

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
