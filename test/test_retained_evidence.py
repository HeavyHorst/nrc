"""Worker evidence must survive a join to the complete retained replay."""
from copy import deepcopy
import unittest

from retained_evidence import DAY, SHORT, readings, replay


def archive(run, sites):
    return [{key: [run, generation, index, *fields] for index, (key, fields) in enumerate(process.items(), 1)}
            for generation, process in enumerate(sites)]


class RetainedEvidenceTests(unittest.TestCase):
    def test_inventory(self):
        self.assertEqual(readings({}, None), {})
        with self.assertRaisesRegex(ValueError, 'inventory'):
            readings(dict(retained_evidence=dict(version=2, runs=8), replays={}), None)

    def test_after_sync_cut(self):
        states = [dict(cursor=0, s=dict(pc='start', run=0, pending=[], rows=[], synced=0, acked=[],
                                      sealed=0, reading=False, broadcasts=0, alice=0, bob=0,
                                      left=False, floor=0, event=[]))]
        events = []

        def step(pc, *event, **changes):
            if event:
                events.append(list(event))
            states.append(dict(cursor=len(events), s=dict(states[-1]['s'], pc=pc, event=list(event), **changes)))

        step('stage', 0, 2, run=2)
        step('write', pending=[41])
        step('sync', pending=[], rows=[41])
        step('exit', synced=1)
        step('restart', 4, 82)
        step('page', 3)
        step('retry', 2, 0, 1, 1, 41)
        step('conflict', 1, 21, 1, acked=[1])
        step('verify', 9)
        step('observer', 2, 0, 1, 1, 41)
        step('broadcasts', 2, 0, 1, 1, 41)
        step('done', 19, 0)
        raw = [{'open-0': [0, 0, 0, 0, DAY], 'stage-1': [11, 41, 1, 1, 0],
                'result-11': [1, 41, 1, 0, 0], 'write-1': [1, 0, 0, 0, 1], 'sync-1': [1, 1, 0], 'exit-82': [1, 0, 1]},
               {'recovered-1': [41], 'open-0': [1, 1, 0, 0, DAY], 'result-21': [1, 41, 0, 0, 0]}]
        sites = archive(2, raw)
        result = {}
        replay(2, states, events, sites, result)
        self.assertEqual(set(result), {'Retained.'+action for action in
                                      ('Stage', 'Write', 'Sync', 'Restart', 'Retry', 'Conflict', 'Observe')})
        self.assertEqual(result['Retained.Sync']['traces'], ['sites2.json[0].sync-1'])
        # Leave the successful histories, ACK and exit code intact.
        for process, group in enumerate(sites):
            for site, fields in group.items():
                for field in range(len(fields)):
                    altered = deepcopy(sites)
                    altered[process][site][field] += 1
                    with self.subTest(site=site, field=field), self.assertRaises(ValueError):
                        replay(2, states, events, altered, {})
        for path in (states[:-1], states[:2]+states[3:], states+[states[-1]]):
            with self.assertRaises(ValueError):
                replay(2, path, events, sites, {})
        # Same WAL payloads, but case 3 held the callback instead of exiting.
        held = deepcopy(raw)
        del held[0]['exit-82'], held[0]['sync-1']
        held[0].update({'due-1': [1, 0], 'resumed-1': [1, 0], 'sync-1': [1, 1, 0]})
        with self.assertRaisesRegex(ValueError, 'scenario'):
            replay(2, states, events, archive(3, held), {})
        with self.assertRaisesRegex(ValueError, 'exit-82'):
            replay(2, states, events, archive(2, held), {})
        held_states = deepcopy(states)
        for index, frame in enumerate(held_states[1:], 1):
            frame['s']['run'] = 3
            if index >= 3:
                frame['cursor'] += 1
            if index >= 5:
                frame['s']['acked'] = [1]
        held_states[1]['s']['event'] = [0, 3]
        held_states[3]['s']['event'] = [16]
        held_states[4]['s']['pc'] = 'ack'
        held_states[5]['s']['event'] = [1, 11, 1]
        held_events = [[0, 3], [16], [1, 11, 1], *events[2:]]
        replay(3, held_states, held_events, archive(3, held), {})
        with self.assertRaisesRegex(ValueError, 'due-1'):
            replay(3, held_states, held_events, archive(3, raw), {})
        with self.assertRaisesRegex(ValueError, 'generation'):
            replay(2, states, events, sites[::-1], {})
        swapped = archive(3, held)
        swapped[0]['due-1'][2], swapped[0]['resumed-1'][2] = 6, 5
        with self.assertRaisesRegex(ValueError, 'worker order'):
            replay(3, held_states, held_events, swapped, {})
        states[3]['s']['synced'] = 1
        with self.assertRaises(ValueError):
            replay(2, states, events, sites, {})

    def test_departing_writer_and_reader(self):
        events = [[0, 8], [6], [1, 11, 1], [12], [13], [7], [1, 12, 2], [14],
                  [3], [8, 0], [15, 1], [3], [6], [2, 0, 2, 2, 2, 1, 1]]
        states = [dict(cursor=0, s=dict(pc='start', run=0, pending=[], rows=[], synced=0, acked=[],
                                      sealed=0, reading=False, broadcasts=0, alice=0, bob=0,
                                      left=False, floor=0, event=[]))]

        def step(pc, cursor, **changes):
            event = events[cursor-1] if cursor != states[-1]['cursor'] else []
            states.append(dict(cursor=cursor, s=dict(states[-1]['s'], pc=pc, event=event, **changes)))

        step('pair', 1, run=8)
        step('stage', 2, alice=1, bob=1)
        step('write', 2, pending=[1])
        step('sync', 2, rows=[1], pending=[])
        step('ack', 2, synced=1)
        step('hold', 3, acked=[1])
        step('read', 4, pending=[2])
        step('leave', 5, reading=True)
        step('peer', 6, alice=0, left=True, reading=False)
        step('deny', 7, rows=[1, 2], pending=[], acked=[1, 2], synced=2)
        step('restart', 8, reading=False)
        step('list', 9)
        step('partner', 10)
        step('offline', 11)
        step('rejoin', 12)
        step('dmPage', 13, alice=1)
        step('done', 14)
        sites = [{'open-0': [0, 0, 0, 0, DAY], 'membership-61': [1, 1, 1], 'stage-1': [11, 1, 1, 1, 0],
                  'result-11': [1, 1, 1, 0, 0], 'write-1': [1, 0, 0, 0, 1], 'sync-1': [1, 1, 0],
                  'hold-12': [2, 0, 1], 'pin-52': [1, 1, 1], 'membership-62': [0, 1, 1], 'release-52': [1, 0],
                  'stage-2': [12, 2, 1, 1, 1], 'result-12': [2, 2, 1, 0, 0], 'write-2': [1, 0, 0, 0, 1],
                  'sync-2': [1, 1, 0], 'seal-1': [1, 1]},
                 {'recovered-2': [2], 'open-0': [2, 1, 0, 1, DAY]},
                 {'recovered-2': [2], 'open-0': [2, 1, 0, 1, DAY], 'membership-61': [1, 1, 0]}]
        bob = deepcopy(sites)
        bob[0]['hold-12'][1] = bob[0]['result-12'][3] = 1
        bob_states = deepcopy(states)
        for frame in bob_states[1:]:
            frame['s']['run'] = 6
        bob_states[1]['s']['event'] = [0, 6]
        replay(6, bob_states, [[0, 6], *events[1:]], archive(6, bob), {})
        sites = archive(8, sites)
        result = {}
        replay(8, states, events, sites, result)
        self.assertIn('sites8.json[0].release-52', result['Retained.Leave']['traces'])
        self.assertNotIn('sites8.json[0].release-52', result['Retained.Deny']['traces'])
        self.assertNotIn('sites8.json[2].membership-61', result['Retained.Offline']['traces'])
        late = deepcopy(states)
        late[9]['s']['reading'] = late[10]['s']['reading'] = True
        with self.assertRaises(ValueError):
            replay(8, late, events, sites, {})
        for other in ('membership-62', 'stage-2', 'sync-2'):
            swapped = deepcopy(sites)[0]
            swapped[other][2], swapped['release-52'][2] = swapped['release-52'][2], swapped[other][2]
            with self.subTest(other=other), self.assertRaisesRegex(ValueError, 'worker order'):
                replay(8, states, events, [swapped, *sites[1:]], {})
        for key in ('membership-62', 'pin-52', 'hold-12', 'release-52', 'result-12'):
            altered = deepcopy(sites)
            altered[1][key] = altered[0].pop(key)
            with self.subTest(key=key), self.assertRaises(ValueError):
                replay(8, states, events, altered, {})

    def test_rotation_and_expiry(self):
        states = [dict(cursor=0, s=dict(pc='start', run=0, pending=[], rows=[], synced=0, acked=[],
                                      sealed=0, reading=False, broadcasts=0, alice=0, bob=0,
                                      left=False, floor=0, event=[]))]
        events = []

        def step(pc, *event, **changes):
            if event:
                events.append(list(event))
            states.append(dict(cursor=len(events), s=dict(states[-1]['s'], pc=pc, event=list(event), **changes)))

        step('stage', 0, 5, run=5)
        step('write', pending=[41])
        step('sync', rows=[41], pending=[])
        step('ack', synced=1)
        step('append', 1, 11, 1, acked=[1])
        step('append', 1, 12, 2, acked=[1, 2], rows=[41, 2], synced=2)
        step('append', sealed=1)
        step('read', 1, 13, 3, acked=[1, 2, 3], rows=[41, 2, 3], synced=3)
        step('read', sealed=2)
        step('blocked', 13, reading=True)
        step('release', 18)
        step('fourth', 2, 3, 3, 2, 2, 1, 41, reading=False)
        step('index', 1, 14, 4, acked=[1, 2, 3, 4], rows=[41, 2, 3, 4], synced=4)
        step('index', sealed=3)
        step('restart', 5)
        step('page', 3)
        page = [4, 4, 3, 3, 2, 2, 1, 41]
        step('retry', 2, 0, 4, *page)
        step('conflict', 1, 21, 1)
        step('verify', 9)
        step('observer', 2, 0, 4, *page)
        step('broadcasts', 2, 0, 4, *page)
        step('fresh', 19, 0)
        step('shrink', 1, 19, 5, acked=[1, 2, 3, 4, 5], rows=[41, 2, 3, 4, 55], synced=5)
        step('shrink', sealed=4)
        step('snapshot', 20, reading=True)
        step('expire', 2, 0, 5, 5, 55, *page, reading=False)
        step('adopted', 21, floor=4)
        step('config', 3)
        step('short', 10)
        step('expand', 2, 0, 5, 5, 55)
        step('long', 3)
        step('done', 2, 0, 5, 5, 55)
        sites = [{'open-0': [0, 0, 0, 0, DAY]},
                 {'recovered-4': [4], 'open-0': [4, 1, 0, 3, DAY], 'result-21': [1, 41, 0, 0, 0]},
                 {'recovered-5': [55], 'open-0': [5, 1, 0, 0, SHORT], 'config-51': [SHORT]},
                 {'recovered-5': [55], 'open-0': [5, 1, 0, 0, DAY]}]
        for seq, msg in enumerate([41, 2, 3, 4, 55], 1):
            generation = sites[int(seq == 5)]
            cid = 19 if seq == 5 else 10+seq
            generation[f'stage-{seq}'] = [cid, msg, 1, 1, seq-1]
            generation[f'result-{cid}'] = [seq, msg, 1, 0, 0]
            generation[f'write-{seq}'] = [1, 0, 0, 0, 1]
            generation[f'sync-{seq}'] = [1, 1, 0]
            if seq > 1:
                generation[f'seal-{seq-1}'] = [seq-1, seq-1]
            if seq == 3:
                generation.update({'pin-52': [1, 3, 2], 'block-52': [1, 2, 1], 'release-52': [1, 0]})
        sites[1].update({'pin-53': [1, 5, 5], 'block-53': [1, 4, 0], 'release-53': [1, 0], 'expire-4': [4, 0, 0, 5]})
        sites = archive(5, sites)
        result = {}
        replay(5, states, events, sites, result)
        self.assertEqual(len(result['Retained.Seal']['traces']), 4)
        # Publishing the segment before the new sync is legal; publishing it
        # only after the next append started violates the Go wait barrier.
        for other in ('sync-2', 'stage-3'):
            changed = deepcopy(sites)
            process = changed[0]
            process[other][2], process['seal-1'][2] = process['seal-1'][2], process[other][2]
            if other == 'sync-2':
                replay(5, states, events, changed, {})
            else:
                with self.assertRaisesRegex(ValueError, 'seal-1'):
                    replay(5, states, events, changed, {})
        for generation, key, index in [(0, 'block-52', 2), (1, 'expire-4', 2), (1, 'block-53', 1),
                                       (1, 'seal-4', 1), (2, 'open-0', 4), (3, 'open-0', 4)]:
            altered = deepcopy(sites)
            altered[generation][key][index+3] += 1
            with self.subTest(key=key), self.assertRaises(ValueError):
                replay(5, states, events, altered, {})
