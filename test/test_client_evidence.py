import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

import client_evidence as evidence
import run_browser_model as browser
import run_cli_model as cli


def comment():
    key = list(range(16))
    return dict(observation=[4], events=[30, 140, 2, 3, 30, 186], journalSteps=[
        dict(op='setItem', count=1, stored=key), dict(op='send', count=1, stored=key, key=key, correlation=7),
        dict(op='reopened', count=1, stored=key), dict(op='restore', count=1, stored=key, key=key),
        dict(op='send', count=1, stored=key, key=key, correlation=8),
        dict(op='replay', count=1, stored=key, opcode=186, originOpcode=30, correlation=8),
        dict(op='removeItem', count=0, stored=None)])


def delayed():
    payload = b'Recovery test for test\n'
    blob = 'att_'+hashlib.sha256(payload).hexdigest()[:32]
    create, link = [2]*16, [7]*16
    company, file, edge = (f'{n:016X}' for n in (1, 2, 3))

    def snapshot(linked=False):
        receipts = [[bytes(create).hex(), 30, file]]
        if linked:
            receipts.append([bytes(link).hex(), 40, edge])
        return dict(assets=[[company, 8], [file, 3]], attachments=[[file, blob]], receipts=receipts,
                    edges=[[edge, 1, company, 1, file, 2]] if linked else [])

    def step(op, **kw):
        return dict(op=op, stored=[create, link, blob], count=1, **kw)

    def lookup():
        return step('lookup', type=1, source='1', target='2', scoped=[], existing=False,
                    page=dict(type=1, source='1', more=False, edges=[]))

    return dict(observation=[5, 1, 2, 1, 2, 1, 1, 1, 1, 0], events=[1, 30, 140, 40, 2, 3, 30, 186, 150, 40, 186], journalSteps=[
        dict(op='upload', count=0, stored=None, workspace='test', fileId=blob, uploads=1, size=len(payload)),
        step('setItem'), step('send', opcode=30, key=create, correlation=7, held=False, reply=140),
        step('success', entity='2', correlation=7, replay=False, db=snapshot()),
        lookup(),
        step('send', opcode=40, key=link, correlation=8, held=True, reply=150),
        step('reopened'), step('restore', keys=[create, link]),
        step('send', opcode=30, key=create, correlation=9, held=False, reply=186),
        step('success', entity='2', correlation=9, replay=True, db=snapshot()),
        lookup(),
        step('late', key=link, opcode=150, correlation=8, entity='3', db=snapshot(True)),
        step('send', opcode=40, key=link, correlation=10, held=False, reply=186),
        step('success', entity='3', correlation=10, replay=True, db=snapshot(True)),
        dict(op='removeItem', count=0, stored=None)])


def task():
    return [['storeUpload', 1, 0, 101, 1, 0, 0, 1, 14], ['request', 1, 1, 101, 1, 0, 0],
            ['heldAck', 1, 1, 202, 1, 1, 1], ['killed', 1, 1, 202, 1, 1, 1],
            ['edited', 1, 1, 303, 1, 1, 1], ['head', 1, 1, 303, 1, 1, 1], ['wire', 1, 1, 303, 1, 1, 1],
            ['ack', 1, 1, 303, 1, 1, 1], ['returned', 0, 0, 303, 1, 1, 1]]


def fixtures(dest):
    def save(file, rows):
        (dest/(file+'.json')).write_text(json.dumps(rows))

    def sweep(operation, body):
        file = 'att_'+hashlib.sha256(body).hexdigest()[:32]
        batch = '.quarantine/batch-1800000000000000000/'
        manifest = f'nrc-attachment-quarantine-v1\ncreated_unix_ns=1800000000000000000\n{file}\t{len(body)}\n'
        same = dict(operation=operation, confirmed=file, journal='1'*64, database='2'*64)
        return [{**same, file: body.hex()}, {**same, batch+file: body.hex(),
                batch+'manifest.v1': manifest.encode().hex(), batch+'complete': '6f6b0a'}]

    save('journal', task())
    save('offline', [['crash', 1, 1, 101, 1, 0, 0], ['discard', 0, 0, 101, 1, 0, 0]])
    save('quarantine', [['crash', 1, 1, 101, 1, 0, 0], ['refused', 1, 1, 101, 1, 0, 0, 1, 0],
                        ['quarantine', 1, 1, 101, 1, 0, 0,
                         sweep('0123456789abcdef'*2, b'\0CLI recovery\xff')]])
    for child, family in enumerate(('Assets', 'Tickets')):
        save(family+'Steps', [['wire', 1, 0, 1, 0, 0, 10], ['fresh', 1, 0, 1, 1, child, 20],
                              ['lost', 1, 0, 0, 1, child, 20], ['edited', 1, 0, 0, 1, child, 30],
                              ['wire', 1, 0, 1, 1, child, 30], ['replay', 1, 0, 1, 1, child, 30], ['exit', 0, 0, 0, 1, child, 30]])
    for a in (1, 2):
        fault = ([['changed', 1, 1, 0, 1, 0, 1, 0, 0], ['refused', 1, 1, 0, 1, 0, 1, 0, 0]] if a == 1 else
                 [['removed', 1, 1, 0, 1, 0, 0, 0, 0], ['postfirst.bin', 1, 1, 1, 1, 0, 0, 0, 0], ['savedfirst.bin', 1, 1, 1, 2, 0, 1, 0, 0]])
        save(f'MultiFile{a}Steps', [['storeUpload', 1, 0, 1, 1, 0, 1, 0, 0], ['blocked', 1, 1, 1, 1, 0, 1, 0, 0], ['killed', 1, 1, 0, 1, 0, 1, 0, 0], *fault,
                                   ['postsecond.bin', 1, 1, 1, a, 0, 1, 0, 0], ['savedsecond.bin', 1, 1, 1, a, 1, 3, 0, 0],
                                   ['wire', 1, 2, 1, a, 1, 3, 0, 0], ['ack', 1, 2, 1, a, 1, 3, 1, 2], ['exit', 0, 0, 0, a, 1, 3, 1, 2]])
    prefix = [['post', 1, 0, 1, 1, 1, 0, 0, 0], ['cliKilled', 1, 0, 0, 1, 1, 0, 0, 0],
              ['wire', 1, 1, 1, 2, 1, 0, 0, 0], ['busy', 1, 1, 1, 2, 1, 1, 0, 0], ['cliKilled', 1, 1, 0, 2, 1, 1, 0, 0]]
    for r in (0, 1):
        n = 3-r
        ack = 'replay' if r else 'fresh'
        removed = [] if r else [['removed', 1, 1, 0, 2, 0, 1, 0, 0, sweep('0'*30+'d2', b'File '+b'0'*30+b'd2')]]
        save(f'Retry{1+2*r}Steps', [*prefix, *removed, ['ack' if r else 'post', 1, 1, 1, n, 1, 1, r, r],
                                  ['busy', 1, 1, 1, n, 1, 2, r, r], ['cliKilled', 1, 1, 0, n, 1, 2, r, r],
                                  ['owner', 1, 1, 1, n, 1, 2, r, r], ['submit0', 1, 1, 1, n, 1, 2, r, r],
                                  ['probe', 1, 1, 1, n, 1, 3, r, r], [ack, 1, 1, 1, n, 1, 3, 1, 1],
                                  ['probe', 1, 1, 1, n, 1, 4, 1, 1], ['exit0', 0, 0, 0, n, 1, 4, 1, 1]])
        save(f'Retry{4+r}Steps', [*prefix, ['committed' if r else 'precommit', 1, 1, 1, 2, 1, 1, r, r],
                                 ['cliKilled', 1, 1, 0, 2, 1, 1, r, r], ['serverKilled', 1, 1, 0, 2, 1, 1],
                                 ['reopened', 1, 1, 0, 2, 1, 1, r, r], ['copy', 1, 1, 0, 2, 1, 1, r, r],
                                 ['submit0', 1, 1, 1, 2, 1, 2, r, r], ['submit1', 1, 1, 1, 2, 1, 3, r, r],
                                 [ack, 1, 1, 1, 2, 1, 3, 1, 1], ['replay', 1, 1, 1, 2, 1, 3, 1, 1],
                                 ['exit0', 0, 0, 0, 2, 1, 4, 1, 1], ['exit1', 0, 0, 0, 2, 1, 5, 1, 1]])


class ClientEvidence(unittest.TestCase):
    def test_delayed_link_requires_local_callback_and_matching_commit(self):
        self.assertEqual(browser.file_rows(delayed())[13], [1, 186, 1, 1, 1, 11, 1])
        for index, change in [(0, dict(fileId='other')), (5, dict(held=False)), (9, dict(entity='3')),
                              (10, dict(target='3')), (11, dict(correlation=9)), (12, dict(key=[2]*16)),
                              (13, dict(replay=False)), (13, dict(stored=None))]:
            row = delayed()
            row['journalSteps'][index].update(change)
            with self.subTest(index=index, change=change), self.assertRaises(ValueError):
                browser.file_rows(row)
        for index, table, field in [(3, 'attachments', 1), (9, 'receipts', 0), (11, 'edges', 4), (13, 'receipts', 2)]:
            row = delayed()
            row['journalSteps'][index]['db'][table][-1][field] = 'other'
            with self.subTest(index=index, table=table), self.assertRaises(ValueError):
                browser.file_rows(row)

    def test_lookup_is_not_the_last_page(self):
        row = delayed()
        lookup = row['journalSteps'][10]
        lookup['scoped'] = [[1, '1', 1, '2', 3], [1, '2', 1, '1', 2], [1, '1', 1, '3', 2]]
        self.assertEqual(browser.file_rows(row)[10], [1, 0, 0, 0])
        for change in [dict(existing=True), dict(scoped=[[1, '1', 1, '2', 2]]),
                       dict(existing=True, scoped=[[1, '1', 1, '2', 2]]),
                       dict(page=dict(lookup['page'], more=True))]:
            bad = delayed()
            bad['journalSteps'][10].update(change)
            with self.subTest(change=change), self.assertRaises(ValueError):
                browser.file_rows(bad)

    def test_reconcile_preserves_keys_and_receipts(self):
        for field, value in [('key', 0), ('saved', 0), ('createKeys', []), ('linkKeys', []), ('receipts', [])]:
            states = list(evidence.witness_path())
            states[20]['s'][field] = value
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, 'state at 20'):
                evidence.verify_witness(states)

    def test_retry_wire_identity_independent_of_saved_slot(self):
        row = comment()
        row['journalSteps'][4]['key'] = [7]*16
        with self.assertRaises(ValueError):
            evidence.browser_rows(row)
        row = comment()
        row['journalSteps'].pop(2)
        with self.assertRaises(ValueError):
            evidence.browser_rows(row)

    def test_finish_requires_correlated_replay_before_removal(self):
        self.assertEqual(evidence.browser_rows(comment())[5], [1, 1, 186])
        for change in [dict(count=0, stored=None), dict(stored=[7]*16), dict(correlation=7),
                       dict(originOpcode=40), dict(opcode=140)]:
            row = comment()
            row['journalSteps'][5].update(change)
            with self.subTest(change=change), self.assertRaises(ValueError):
                evidence.browser_rows(row)
        row = comment()
        steps = row['journalSteps']
        steps[5], steps[6] = steps[6], steps[5]
        with self.assertRaises(ValueError):
            evidence.browser_rows(row)

    def test_task_revision_not_derived_from_phase(self):
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp)
            fixtures(dest)
            steps = task()
            steps[4][3] = steps[3][3]
            (dest/'journal.json').write_text(json.dumps(steps))
            self.assertEqual(cli.plan('Recovery', dest).edges[6][1]['rev'], 2)
            (dest/'journal.json').write_text(json.dumps(steps[::-1]))
            with self.assertRaises(ValueError):
                cli.plan('Recovery', dest)

    def test_cli_sweep_requires_exact_movement_and_unchanged_checkpoint(self):
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp)
            fixtures(dest)
            for family, filename, index in [('Recovery', 'quarantine', 2), ('Retries', 'Retry1Steps', 5)]:
                path = dest/(filename+'.json')
                original = path.read_text()
                for side in (0, 1):
                    for key in json.loads(original)[index][-1][side]:
                        rows = json.loads(original)
                        row = rows[index][-1][side]
                        row[key] = 'a'*len(row[key])
                        path.write_text(json.dumps(rows))
                        with self.subTest(family=family, side=side, key=key), self.assertRaises(ValueError):
                            cli.plan(family, dest)
                for field in (1, 2, -2, -1):
                    rows = json.loads(original)
                    if field == -1:
                        rows[index].pop()
                    else:
                        rows[index][field] ^= 1
                    path.write_text(json.dumps(rows))
                    with self.subTest(family=family, field=field), self.assertRaises(ValueError):
                        cli.plan(family, dest)

    def test_cli_witness_includes_silent_fields_and_lock_boundaries(self):
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp)
            fixtures(dest)
            for family in cli.FAMILIES:
                path = cli.plan(family, dest)
                states = [dict(i=i, s=dict(state)) for i, state in enumerate(path.states)]
                path.verify(states)
                refs = [ref for action in path.credit.values() for ref in action['traces']]
                self.assertEqual(len(refs), len(set(refs)))
                if family == 'Combined':
                    self.assertNotIn('receipt', path.credit['Combined.Kill']['fields'])
                if family == 'Recovery':
                    self.assertEqual([op for op, _ in path.edges[-3:]], ['Crash', 'Resume(TRUE)', 'Quarantine'])
                    self.assertEqual([row['s']['foreign'] for row in states[-3:]], [0, 1, 1])
                    self.assertEqual(path.edges[3], ('Execute', {}))
                    self.assertEqual(path.credit['Recovery.Reply']['traces'], ['journal.json[2]'])
                    self.assertEqual(path.credit['Recovery.Execute']['traces'], ['journal.json[7]'])
                    self.assertEqual(path.credit['Recovery.Publish']['traces'], ['journal.json[0]'])
                if family == 'MultiFile':
                    self.assertEqual(path.credit['MultiFile.SaveA']['traces'], ['MultiFile1Steps.json[0]', 'MultiFile2Steps.json[0]'])
                states[1]['s']['cut'] = False
                with self.assertRaises(ValueError):
                    path.verify(states)
            for family, file, index, field in [('Recovery', 'quarantine', 1, -1), ('Recovery', 'quarantine', 1, -2),
                                               ('Retries', 'Retry1Steps', 0, 3), ('Combined', 'Retry5Steps', 7, 3),
                                               ('Assets', 'AssetsSteps', 2, 3), ('Tickets', 'TicketsSteps', 1, 3),
                                               ('MultiFile', 'MultiFile1Steps', -2, 1)]:
                raw = dest/(file+'.json')
                original = raw.read_text()
                rows = json.loads(original)
                rows[index][field] ^= 1
                raw.write_text(json.dumps(rows))
                with self.subTest(family=family), self.assertRaises(ValueError):
                    cli.plan(family, dest)
                raw.write_text(original)

    @unittest.skipUnless(os.getenv('NRC_TEST_TLC') == '1', 'requires real TLC')
    def test_cli_archive(self):
        runner = subprocess.check_output(['bash', Path(__file__).with_name('fetch_specular_lite.sh')], text=True).strip()
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp)
            fixtures(dest)
            spec = dest/'spec'
            shutil.copytree(Path(__file__).parent/'model_check/cli_recovery/spec', spec)
            block = evidence.match('cli_recovery', runner, spec, dest)
            child = dict(client_evidence=block)
            actions = evidence.readings('cli_recovery', child, dest)
            self.assertEqual({a.split('.')[0] for a in actions}, set(cli.FAMILIES))
            self.assertIn('Recovery.Publish', actions)
            self.assertEqual(actions['Recovery.Discard']['traces'], ['offline.json[1]'])
            for family, action, ref in [('Recovery', 'Quarantine', 'quarantine.json[2]'), ('Retries', 'Remove', 'Retry1Steps.json[5]')]:
                reading = actions[family+'.'+action]
                self.assertEqual(reading['traces'], [ref])
                for field in ('blob', 'removed'):
                    self.assertIn(field, reading['fields'])
                    self.assertTrue(block[family][f'journal_{family}_{action}_{field}']['exhausted'])
                stem = f'journal_{family}_{action}_removed'
                saved = block[family].pop(stem)
                with self.assertRaisesRegex(ValueError, 'changed CLI replay controls'):
                    evidence.readings('cli_recovery', child, dest)
                block[family][stem] = saved
                filename, index = ref[:-1].split('[')
                path = dest/filename
                original = path.read_bytes()
                rows = json.loads(original)
                before, after = rows[int(index)][-1]
                after[before['confirmed']] = before[before['confirmed']]
                path.write_text(json.dumps(rows))
                block[family]['sha256'][filename] = hashlib.sha256(path.read_bytes()).hexdigest()
                with self.assertRaisesRegex(ValueError, 'wrong GC movement'):
                    evidence.readings('cli_recovery', child, dest)
                path.write_bytes(original)
                block[family]['sha256'][filename] = hashlib.sha256(original).hexdigest()
            self.assertEqual(actions['Recovery.Checkpoint']['traces'], ['journal.json[1]'])
            control = block['Combined']['journal_Combined_busy']
            control['distinct'] += 1
            with self.assertRaises(ValueError):
                evidence.readings('cli_recovery', child, dest)
            control['distinct'] -= 1
            (dest/'journal_Retries.tla').write_text('Missing == FALSE')
            with self.assertRaises(ValueError):
                evidence.readings('cli_recovery', child, dest)

    @unittest.skipUnless(os.getenv('NRC_TEST_TLC') == '1', 'requires real TLC')
    def test_match_and_audit(self):
        runner = subprocess.check_output(['bash', Path(__file__).with_name('fetch_specular_lite.sh')], text=True).strip()
        for name, file, raw, expected in [
            ('browser_recovery', 'traces.json', [None]*4+[comment(), delayed()],
             'Save Create Restart Resume Finish Upload Store Reconcile Link Late StoreEdge'),
        ]:
            with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp:
                dest = Path(tmp)
                spec = dest/'spec'
                shutil.copytree(Path(__file__).parent/'model_check'/name/'spec', spec)
                (dest/file).write_text(json.dumps(raw))
                block = evidence.match(name, runner, spec, dest)
                child = dict(client_evidence=block)
                actions = evidence.readings(name, child, dest)
                self.assertEqual([a.split('.')[1] for a in actions], expected.split())
                if name == 'browser_recovery':
                    self.assertTrue(block['journal_earlyRemoval']['exhausted'])
                    self.assertTrue(block['journal_edgeReplay']['exhausted'])
                    for control in ['page', 'scopedMatches', 'lookupBranch']:
                        self.assertTrue(block['journal_'+control]['exhausted'])
                    self.assertEqual(actions['MC.Late']['traces'], ['traces.json[5].journalSteps[11]'])
                    self.assertEqual(actions['MC.Finish']['traces'], [f'traces.json[4].journalSteps[{i}]' for i in (4, 5, 6)])
                trace = dest/'journal.log.trace.json'
                original = trace.read_bytes()
                for field in ['linkKeys', 'receipts']:
                    archive = json.loads(original)
                    path = archive['counterexample']
                    for state in [path['state'][20], path['action'][19][2], path['action'][20][0]]:
                        state[1]['s'][field] = []
                    trace.write_text(json.dumps(archive))
                    with self.subTest(field=field), self.assertRaisesRegex(ValueError, 'state at 20'):
                        evidence.readings(name, child, dest)
                trace.write_bytes(original)
                (dest/'journal.tla').write_text('Missing == FALSE')
                with self.assertRaises(ValueError):
                    evidence.readings(name, child, dest)
