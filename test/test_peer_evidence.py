import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import peer_evidence as evidence


def race():
    writes = [[131, title, str(10*i), 0] for i,title in enumerate([3,1,2,4,5,6,7,8], 1)]
    def cache(n):
        return dict(ready=bool(n), revision=str(n*10) if n else None)
    marks = [dict(event=e, left=cache(a), right=cache(b))
             for e,a,b in [(10,3,3),(12,4,4),(11,4,4),(13,4,5),(15,6,6),
                           (14,6,6),(16,6,0),(17,8,0),(18,8,8)]]
    merges = [[dict(frame=w,revision=w[2]) for w in writes[:3]] for _ in range(2)]
    merges[0].extend([dict(frame=[136,2,'30',3],revision='40'),dict(frame=[131,5,'50',4],revision='60')])
    return dict(writes=writes, marks=marks, merges=merges)


def mixed():
    def pending(*ids):
        return [[cid,'19',21 if cid == 7 else 26,'19'] for cid in ids]
    a = [dict(frame=[133,0,2],cache=13,reads=[8],pending=pending(7,8),results=[]),
         dict(frame=[131,7,21],cache=13,reads=[9],pending=pending(8,9),results=[]),
         dict(frame=[136,8,23],cache=13,reads=[10],pending=pending(9,10),results=[]),
         dict(frame=[136,9,23],cache=23,reads=[],pending=pending(10),results=[[7,23]])]
    b = [dict(frame=[131,0,21],cache=21),dict(frame=[133,0,2],cache=23)]
    return dict(id=19, local=131, remote=133, mode=1, partial=True, states=[dict(samples=a),dict(samples=b)])


def cascade():
    def round_(n, count):
        replies = [[n,0,7,1],[n,1,8,int(n == 2)]]
        frames = [dict(cid=7,pending=[],replies=replies[:1]),{},
                  dict(cid=8,pending=[8],replies=replies[:1]) if n == 1 else dict(cid=8,pending=[],replies=replies)]
        return dict(before=dict(frames=frames+[{}]*(count-3)),sent=[7,8],offline=dict(replies=replies,pending=[]),queued=1,retry=0)
    row = dict(cuts=[2,4],remove=True,order='middle',rounds=[round_(1,3),round_(2,7)],final=dict(queued=1,retry=0))
    # Stub only the existing campaign's separately validated frame/history projection.
    events = [[1,1,2,0,0,2,0,0],[3,1,3,0,0,3,0,0],[2,0,3,0,0,3,1,0],
              [4,3,0,0,1,2],[5,0,0,0],[7,3,1,0],
              [1,1,4,1,0,4,1,0],[3,1,5,1,0,5,1,0],[2,1,5,1,1,5,1,1],
              [9,1,5,0,1,5,0,1],[10,0,5,0,1,5,0,0],[11,0,5,0,1,0,0,0],[12,0,5,0,1,0,0,0],
              [4,5,0,1,1,1],[5,0,0,0],[7,0,0,0],[0]*9]
    return row, events


class PeerEvidence(unittest.TestCase):
    def test_rank_uses_dispatch_not_later_mark(self):
        row = race()
        row['merges'][1][1]['revision'] = '10'
        samples = list(evidence.clients(row))
        self.assertEqual(samples[1].values, [0,1,2,1])
        self.assertIsNone(samples[1].action)
        self.assertTrue(all('db' not in s.fields for s in samples))
        row['marks'][6]['right']['ready'] = True
        with self.assertRaises(ValueError):
            list(evidence.clients(row))

    def test_refresh_cannot_mask_regression(self):
        row = race()
        row['merges'][0][-1]['revision'] = '50'
        with self.assertRaises(ValueError):
            list(evidence.clients(row))

    def test_ack_must_settle_at_its_own_read(self):
        row = mixed()
        samples = list(evidence.mixed(row))
        self.assertEqual(samples[0].values, [131,21,21])
        self.assertIsNone(samples[0].action)
        self.assertEqual(samples[-1].values, [23,0,23])
        row['states'][0]['samples'][1]['reads'] = [8]
        with self.assertRaises(ValueError):
            list(evidence.mixed(row))

    def test_leaked_read_rejected_even_with_empty_delta(self):
        row = mixed()
        samples = row['states'][0]['samples']
        samples[3]['pending'].append(samples[1]['pending'][1])
        with self.assertRaisesRegex(ValueError, 'pending task RPC set'):
            list(evidence.mixed(row))

    def test_new_read_delta_requires_live_ack_read(self):
        row = mixed()
        row['states'][0]['samples'][1]['pending'].pop()
        with self.assertRaisesRegex(ValueError, 'pending task RPC set'):
            list(evidence.mixed(row))

    def test_pending_read_requires_matching_target_and_opcode(self):
        for column, wrong in [(1,'20'),(2,21),(3,'20')]:
            row = mixed()
            row['states'][0]['samples'][1]['pending'][1][column] = wrong
            with self.subTest(column=column), self.assertRaisesRegex(ValueError, 'pending task RPC set'):
                list(evidence.mixed(row))

    def test_pending_requires_rpc_not_absence_of_callback(self):
        row, events = cascade()
        row['rounds'][0]['before']['frames'][2]['pending'].clear()
        with patch('run_repeat_model.observations',return_value=events), self.assertRaises(ValueError):
            list(evidence.repeat(row))

    @unittest.skipUnless(os.getenv('NRC_TEST_TLC') == '1', 'requires real TLC')
    def test_replay_and_controls(self):
        runner = subprocess.check_output(['bash',Path(__file__).with_name('fetch_specular_lite.sh')],text=True).strip()
        row, events = cascade()
        with tempfile.TemporaryDirectory() as tmp, patch('run_repeat_model.observations',side_effect=lambda _: [e.copy() for e in events]):
            dest = Path(tmp)
            spec = dest/'spec'
            shutil.copytree(Path(__file__).parent/'model_check/multi_client/spec',spec)
            (dest/'traces.json').write_text(json.dumps([race()]))
            (dest/'mixed.json').write_text(json.dumps([None]*18+[mixed()]))
            (dest/'observed.json').write_text(json.dumps([None]*13+[row]))
            for name, count, control in [('multi_client',12,'peerMutationscallback'),('repeat',5,'peerRepeatpending')]:
                child = dict(peer_evidence=evidence.match(name,runner,spec,dest))
                readings = evidence.readings(name,child,dest)
                self.assertEqual(len(readings), count)
                self.assertNotIn('Clients.Write', readings)
                self.assertNotIn('Mutations.Commit', readings)
                for block in child['peer_evidence'].values():
                    for stem, stats in block.items():
                        if stem != 'sha256' and stats.get('exhausted'):
                            with patch.dict(stats, distinct=stats['distinct']+1), self.assertRaisesRegex(ValueError, 'inconsistent control statistics'):
                                evidence.readings(name,child,dest)
                changes = [('Clients',0,'todo',[]), ('Clients',12,'seen',[]), ('Mutations',2,'local',False),
                           ('Mutations',4,'settled',False)] if name == 'multi_client' else [
                               ('Repeat',0,'lost',0), ('Repeat',5,'phase',1), ('Repeat',16,'phase',0)]
                for model, i, field, value in changes:
                    path = dest/f'peer{model}.log.trace.json'
                    original = path.read_text()
                    data = json.loads(original)
                    trace = data['counterexample']
                    trace['state'][i][1]['s'][field] = value
                    # Rewrite both incident edges so the trace remains connected.
                    for j, edge in enumerate(trace['action']):
                        edge[0], edge[2] = trace['state'][j:j+2]
                    path.write_text(json.dumps(data))
                    with self.subTest(model=model, i=i), self.assertRaisesRegex(ValueError, f'invalid {model} witness state {i}'):
                        evidence.readings(name,child,dest)
                    path.write_text(original)
                (dest/f'{control}.tla').write_text('Missing == TRUE')
                with self.assertRaises(ValueError):
                    evidence.readings(name,child,dest)
