import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from durable_upload import observation
from run_proxy_gc_model import collector, histories, projections, race, retry, staging, upload
from storage_evidence import outbox, proven, proxy_readings, proxy_sample, publication


class StorageEvidenceTests(unittest.TestCase):
    def test_durable_failure_requires_injected_syscall_before_reply(self):
        folder = Path(self.enterContext(TemporaryDirectory()))
        log = folder/'upload.trace'
        log.with_suffix('.disk.json').write_text('["/work", 0, 0, 500, ""]')
        lines = [r'42 write(3</work/files/.upload-16>, "durable fixture", 15) = 15',
                 r'42 fsync(3</work/files/.upload-16>) = -1 EIO (Input/output error) (INJECTED)',
                 r'42 write(1<pipe:[4]>, "reply\n", 6) = 6',
                 r'42 write(1<pipe:[4]>, "[500,\"\"]\n", 9) = 9',
                 r'42 write(1<pipe:[4]>, "PASS\n", 5) = 5']
        log.write_text('\n'.join(lines))
        self.assertEqual(observation(log,2,2), ([1,0,0,0],0,[1],[2],Path('/work'),{1:'upload.trace:1',2:'upload.trace:2'}))
        for bad in (lines[:1]+lines[2:], [lines[0],lines[2],lines[1],*lines[3:]],
                    [lines[0],lines[1].replace('EIO','ENOSPC'),*lines[2:]]):
            log.write_text('\n'.join(bad))
            with self.assertRaises(ValueError):
                observation(log,2,2)

    def test_durable_directory_continuity_and_action_references(self):
        folder = Path(self.enterContext(TemporaryDirectory()))
        (folder/'DurableUpload.json').write_text('[[2,1,1,0,0,0,1023,1,3]]')
        root = Path('/work')
        first = ([1,0,0,0],0,[1],[2],root,{1:'first:1',2:'first:2'})
        success = ([1023,1,3,0],0,list(range(1,11)),[],root,{i:f'retry:{i}' for i in range(1,11)})
        with patch('durable_upload.observation', side_effect=[first,success]):
            result = {}
            for action, _, trace in upload(folder,2,1,set()):
                proxy_sample(result,'DurableUpload.'+action.split('(')[0],trace)
            self.assertEqual(result['DurableUpload.Fail']['traces'],['first:2'])
            self.assertEqual(result['DurableUpload.Success']['fields'],['syscall','target','result'])
        for directories, directory, names in (({root},root,0),(set(),Path('/other'),0),(set(),root,1)):
            retry_attempt = list(success)
            retry_attempt[1],retry_attempt[4] = names,directory
            with patch('durable_upload.observation', side_effect=[first,retry_attempt]), self.assertRaisesRegex(ValueError,'directory'):
                list(upload(folder,2,1,directories))

    def test_restore_requires_partial_copy_sync_and_publication_before_kill(self):
        folder = Path(self.enterContext(TemporaryDirectory()))
        capture = folder/'collector7.json'
        data = [[1,3,1,0,0],[1,2,2,0,0],[1,0,3,0,0],[1,0,4,0,0],[1,0,4,1,0],
                [1,0,4,2,0],[1,1,4,0,0],[2,1,4,0,0],[3,1,4,0,0],[3,1,0,0,0],[4,1,0,0,0]]
        capture.write_text(json.dumps(data))
        (folder/'GCCrashes.json').write_text('[[7,1,1,4,0,0,1,4,0,1,0,0]]')
        edges = list(collector(folder,7,1))
        self.assertEqual([(s['temp'],s['active']) for _,s,_ in edges[4:7]], [(1,0),(2,0),(0,1)])
        capture.write_text(json.dumps(data[:5]+data[6:]))
        with self.assertRaisesRegex(ValueError, 'barrier sequence'):
            list(collector(folder,7,1))

    def test_retry_requires_both_sync_errors_before_confirmation(self):
        folder = Path(self.enterContext(TemporaryDirectory()))
        capture = folder/'retry-temp-before.json'
        rows = [[1,1,0,0,1,0,1,0,0,0,0,0,0,1,1,0,0,0], [16,1,0,0,1,0,1,0,0,0,0,0,0,0,0,0,0,0],
                [17,1,1,1,1,1,2,0,0,0,0,0,0,1,1,1,1,0], [7,1,1,1,1,1,2,0,0,0,1,0,0,0,1,1,0,0],
                [8,1,1,1,1,1,2,0,0,0,2,0,0,0,0,1,0,0], [9,0,0,1,1,1,2,0,0,1,2,0,0,0,0,1,0,0],
                [10,0,0,1,1,1,2,0,0,1,2,0,0,1,1,1,0,0], [18,0,1,1,1,1,3,0,0,1,2,0,0,1,0,0,0,0],
                [19,0,1,1,1,1,3,0,0,1,2,0,0,1,0,2,0,1], [20,0,1,1,1,1,3,0,0,1,2,0,0,1,0,3,0,2],
                [21,0,1,1,1,1,3,0,0,1,2,0,0,1,1,4,1,2], [7,0,1,1,1,1,3,0,0,1,3,0,0,0,1,4,0,2],
                [8,0,1,1,1,1,3,0,0,1,4,0,0,0,0,4,0,2], [9,0,0,1,1,1,3,0,0,2,4,0,0,0,0,4,0,2],
                [10,0,0,1,1,1,3,0,0,2,4,0,0,1,1,4,0,2], [11,0,0,1,1,1,3,0,0,2,4,1,0,1,1,4,0,2],
                [12,0,1,1,1,1,4,0,0,2,4,1,0,1,1,1,0,2], [13,0,1,1,0,0,4,1,1,2,4,1,0,1,1,1,0,2]]
        for row, calls in zip(rows, [1,0,123452,0,0,0,0,1,7,68,62,0,0,0,0,0,123452,0], strict=True):
            row[15] = calls
        capture.write_text(json.dumps(rows))
        (folder/'StorageRetry.json').write_text('[[1,1,1,0,0,0,1,2,0,1,1,3,1,2,1,4,0,2,0,1,4,0,1,0,1]]')
        edges = list(retry(folder,1,1))
        self.assertEqual([(a,s['synced']) for a,s,_ in edges[7:10]], [('Refuse',False),('Refuse',False),('Confirm',True)])
        for index, calls in ((9,7),(10,6),(10,2),(16,12345)):
            bad = [r.copy() for r in rows]
            bad[index][15] = calls
            capture.write_text(json.dumps(bad))
            with self.assertRaisesRegex(ValueError, 'sync boundary'):
                list(retry(folder,1,1))

    def test_staging_barriers_and_full_archive_witness(self):
        folder = Path(self.enterContext(TemporaryDirectory()))
        samples = [[1,3,0,0],[2,3,0,0],[3,1,2,0],[4,1,2,0],[5,0,3,0],[6,0,3,1],[7,0,0,1],[8,0,0,1]]
        (folder/'staging1.json').write_text(json.dumps(samples))
        (folder/'Staging.json').write_text('[[1,0,3,3,0,1,2,0,3,0,0,0,0]]')
        family, initial, _, changes = list(histories(folder))[2]
        args = family, initial, [list(staging(folder,1))], changes
        base, partial, purge = projections(*args)
        key, _, wrapper, edges = base
        (folder/f'{key}.tla').write_text(wrapper)
        path = [dict(cursor=i,s=s) for i,s in enumerate([initial]+[e[1] for e in edges])]
        stats = {key:dict(invariant='Missing',witness_steps=8),partial[0]:{},purge[0]:{}}
        self.enterContext(patch('real_coverage.checked_run'))
        connected = self.enterContext(patch('real_coverage.connected', return_value=path))
        checked = self.enterContext(patch('real_coverage.checked_control'))
        result = {}
        proxy_readings(folder,stats,result,*args)
        self.assertEqual(result['Staging.Partial']['traces'], ['staging1.json[2]'])
        self.assertNotIn('Staging.Age', result)
        self.assertEqual([c.args[4] for c in checked.call_args_list], [partial[2],purge[2]])
        for i, field in ((0,'src'),(3,'q'),(4,'pc'),(6,'eligible'),(8,'log')):
            wrong = json.loads(json.dumps(path))
            wrong[i]['s'][field] = 999
            connected.return_value = wrong
            with self.assertRaisesRegex(ValueError, 'storage witness'):
                proxy_readings(folder,stats,{},*args)
        (folder/'staging1.json').write_text(json.dumps(samples[:2]+samples[3:]))
        with self.assertRaisesRegex(ValueError, 'barrier sequence'):
            list(staging(folder,1))

    def test_race_uses_individual_pending_and_receipt_masks(self):
        folder = Path(self.enterContext(TemporaryDirectory()))
        samples = []
        for i,k in enumerate([1,2,3,16,2,3,16,6,10,14,15]):
            n = min(i//3,2)
            mask = (1 << n)-1
            samples.append([k,int(i<1)+int(i<4),int(i>=1),int(i>=2),2-n,0,2,n,n,0,0,0,0,
                            int(i<9),int(i<9),3-mask,mask])
        (folder/'ProxyGC.json').write_text('[[4,2,0,1,1,0,0,1,0,2,0,2,0,2,0,1]]')
        (folder/'publication4.json').write_text(json.dumps(samples))
        self.assertEqual([s['receipts'] for a,s,_ in race(folder) if a.startswith('RaceCommit')], [[1],[1,2]])
        samples[3][-1] = 2  # Receipt for the still-blocked writer, same count.
        (folder/'publication4.json').write_text(json.dumps(samples))
        with self.assertRaisesRegex(ValueError, 'publisher identity'):
            list(race(folder))

    def test_legacy_finals_do_not_prove_transitions(self):
        for name in ('proxy_gc', 'monitoring'):
            self.assertEqual(proven(name, {'status': 'passed'}, None), {})

    def test_grant_must_be_visible_on_its_own_edge(self):
        stage = dict(pc=1, peer=1, cut=0, snapshot=[], published=[], granted=[], temps=[1], pending=[1],
                     receipts=[], blob=0, grant=0, confirmed=0, posts=1, quarantine=0,
                     locks=0, blocked=0, replay=0, server=True, proxy=True)
        rename = dict(stage, published=[1], temps=[], blob=1)
        grant = dict(rename, granted=[1], grant=1)
        states = [dict(pc=0, peer=0, cut=0, snapshot=[]), stage, rename, grant]
        rows = [[1, 1, 0, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0, 1, 1],
                [2, 0, 1, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0, 1, 1],
                [3, 0, 1, 1, 1, 0, 1, 0, 0, 0, 0, 0, 0, 1, 1]]
        self.assertEqual(list(publication('publication5', rows, states))[-1], (2, 'ProxyGC.Grant'))
        for index, column in ((0, 1), (1, 2), (1, 3), (2, 3)):
            bad = [row.copy() for row in rows]
            bad[index][column] ^= 1
            with self.assertRaises(ValueError):
                list(publication('publication5', bad, states))

    def test_observe_and_resume_snapshot_only_corruption(self):
        observed = dict(pc=4, peer=1, cut=5, published=[1], granted=[1], temps=[], pending=[1],
                        receipts=[], blob=1, grant=1, confirmed=1, posts=1, quarantine=0,
                        locks=0, blocked=0, replay=0, server=True, proxy=True, snapshot=[0, 1, 1, 1])
        resumed = dict(observed, pc=6, blob=0, quarantine=1, locks=2, snapshot=[0, 1, 1, 1, 2, 0, 1, 0])
        states = [dict(pc=0, peer=0, cut=0, snapshot=[]), observed, resumed]
        rows = [[6, 0, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 1, 1],
                [10, 0, 0, 1, 1, 1, 1, 0, 0, 1, 2, 0, 0, 1, 1]]
        self.assertEqual(list(publication('publication5', rows, states)),
                         [(0, 'ProxyGC.Observe'), (1, 'ProxyGC.Resume')])
        for index in (1, 2):
            for column in range(len(states[index]['snapshot'])):
                bad = states.copy()
                bad[index] = dict(states[index], snapshot=states[index]['snapshot'].copy())
                bad[index]['snapshot'][column] ^= 1
                with self.assertRaisesRegex(ValueError, 'wrong snapshot'):
                    list(publication('publication5', rows, bad))

    def test_dispatch_same_pc_and_identical_replay_reply(self):
        # Isolate attribution and observation checks. TLC checks reachability.
        events = [[0, 2], [6, 2, 9, 0, 0], [6, 2, 4, 1, 0], [6, 2, 4, 1, 0]]
        leased = dict(pc='race', scenario=2, seq=5, obs=1, failures=2, missing=0,
                      episode=1, retired=0, first=1, ack=0, queue=[1], leased=True,
                      settled=0, dispatch='wrong', event=events[0])
        settled = dict(leased, pc='settlement', dispatch='receipt', queue=[], leased=False,
                       settled=1, event=events[2])
        states = [dict(pc='start'), leased, dict(leased, dispatch='settle', event=events[1]),
                  settled, dict(settled, pc='done')]
        rows = [[5, 1, 2, 0, 1, 0, 1, 0, 1, 0, 1, 1]]*2 + [[5, 1, 2, 0, 1, 0, 1, 0, 0, 1, 0]]*2
        self.assertEqual(list(outbox('outbox2', rows, events, states)),
                         [(1, 'Monitor.Wrong'), (2, 'Monitor.Settle'), (3, 'Monitor.Replay')])
        for index, column in ((1, 8), (1, 11), (2, 9), (3, 9)):
            bad = [row.copy() for row in rows]
            bad[index][column] ^= 1
            with self.assertRaises(ValueError):
                list(outbox('outbox2', bad, events, states))
