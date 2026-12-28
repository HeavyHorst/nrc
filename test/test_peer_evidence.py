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
    commits = []
    merges = [[],[]]
    prior, previous = 'Rev0', '5'
    for i, w in enumerate(writes[:3], 1):
        title = f'Rev{w[1]}'
        w[3] = int(w[1] == 1)
        commits.append(dict(workspace='race',target='0000000000000013',rank=i,prior=prior,previous=previous,title=title,stamp=w[2]))
        for actor, peer in enumerate(merges, 1):
            peer.append(dict(frame=[*w[:3],int(w[1] == actor)],before=previous,revision=w[2],title=title))
        prior, previous = title, w[2]
    merges[0].extend([dict(frame=[136,2,'30',3],revision='40'),dict(frame=[131,5,'50',4],revision='60')])
    return dict(workspace='race',id=19,writes=writes, marks=marks, merges=merges,commits=commits)


def mixed():
    def pending(*ids):
        return [[cid,'19',21 if cid == 7 else 26,'19'] for cid in ids]
    a = [dict(frame=[133,0,2],cache=13,reads=[8],pending=pending(7,8),results=[]),
         dict(frame=[131,7,21],stamp='20',cache=13,reads=[9],pending=pending(8,9),results=[]),
         dict(frame=[136,8,23],cache=13,reads=[10],pending=pending(9,10),results=[]),
         dict(frame=[136,9,23],cache=23,reads=[],pending=pending(10),results=[[7,23]])]
    b = [dict(frame=[131,0,21],before=11,stamp='20',revision='20',cache=21),dict(frame=[133,0,2],cache=23)]
    seed = dict(workspace='mixed',target='0000000000000013',title='Rev1',status=0,stamp='10')
    held = dict(arrived=[[131,7,21]],dispatched=[],cache=11,revision='10',target='19',opcode=21)
    commit = dict(seed=seed,db=dict(seed,title='Rev2',stamp='20'),corr=7,held=held)
    return dict(workspace='mixed',id=19,commit=commit,local=131,remote=133,mode=1,partial=True,states=[dict(samples=a),dict(samples=b)])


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
        samples = list(evidence.clients(row))
        self.assertEqual(samples[1].values, [0,1,2,2,2])
        self.assertEqual(samples[1].action, 'Write')
        self.assertTrue(all('db' not in s.fields for s in samples[3:]))
        row['merges'][1][1]['revision'] = '10'
        with self.assertRaisesRegex(ValueError, 'race merge'):
            list(evidence.clients(row))
        row = race()
        row['marks'][6]['right']['ready'] = True
        with self.assertRaises(ValueError):
            list(evidence.clients(row))

    def test_race_requires_three_matching_sqlite_transitions(self):
        row = race()
        del row['commits']
        with self.assertRaises(ValueError):
            list(evidence.clients(row))
        for key, bad in [('workspace','other'),('target','0000000000000014'),('rank',1),('previous','9'),
                         ('prior','Rev1'),('title','Rev2'),('stamp','30')]:
            row = race()
            row['commits'][1][key] = bad
            with self.subTest(key=key), self.assertRaises(ValueError):
                list(evidence.clients(row))

    def test_refresh_cannot_mask_regression(self):
        row = race()
        row['merges'][0][-1]['revision'] = '50'
        with self.assertRaises(ValueError):
            list(evidence.clients(row))

    def test_ack_must_settle_at_its_own_read(self):
        row = mixed()
        samples = list(evidence.mixed(row))
        self.assertEqual(samples[0].values, [131,21,21,21,11,21])
        self.assertEqual(samples[0].action, 'Commit')
        self.assertEqual(samples[-1].values, [23,0,23])
        row['states'][0]['samples'][1]['reads'] = [8]
        with self.assertRaises(ValueError):
            list(evidence.mixed(row))

    def test_commit_requires_intermediate_sqlite_and_held_ack(self):
        row = mixed()
        del row['commit']
        with self.assertRaises(ValueError):
            list(evidence.mixed(row))
        for item, key, bad in [('db','status',2),('db','stamp','21'),('db','target','0000000000000014'),
                               ('seed','title','Rev2'),('held','arrived',[]),('held','dispatched',[[131,7,21]]),
                               ('held','target','20'),('held','cache',21),('peer','revision','10'),('peer','cache',11)]:
            row = mixed()
            record = row['states'][1]['samples'][0] if item == 'peer' else row['commit'][item]
            record[key] = bad
            with self.subTest(item=item,key=key), self.assertRaises(ValueError):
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
            for name, count, control in [('multi_client',14,'peerMutationsdb'),('repeat',5,'peerRepeatpending')]:
                child = dict(peer_evidence=evidence.match(name,runner,spec,dest))
                readings = evidence.readings(name,child,dest)
                self.assertEqual(len(readings), count)
                if name == 'multi_client':
                    for action in ('Clients.Write', 'Mutations.Commit'):
                        self.assertIn('db', readings[action]['fields'])
                for block in child['peer_evidence'].values():
                    for stem, stats in block.items():
                        if stem != 'sha256' and stats.get('exhausted'):
                            with patch.dict(stats, distinct=stats['distinct']+1), self.assertRaisesRegex(ValueError, 'inconsistent control statistics'):
                                evidence.readings(name,child,dest)
                changes = [('Clients',0,'todo',[]), ('Clients',2,'db',1), ('Mutations',1,'db',23),
                           ('Clients',12,'seen',[]), ('Mutations',2,'local',False),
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
