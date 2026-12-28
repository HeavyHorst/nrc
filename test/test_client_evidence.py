import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

import client_evidence as evidence
import run_cli_model as cli


def comment():
    key = list(range(16))
    return dict(observation=[4], events=[30, 140, 2, 3, 30, 186], journalSteps=[
        dict(op='setItem', count=1, stored=key), dict(op='send', count=1, stored=key, key=key, correlation=7),
        dict(op='reopened', count=1, stored=key), dict(op='restore', count=1, stored=key, key=key),
        dict(op='send', count=1, stored=key, key=key, correlation=8),
        dict(op='replay', count=1, stored=key, opcode=186, originOpcode=30, correlation=8),
        dict(op='removeItem', count=0, stored=None)])


def task():
    return [['storeUpload', 1, 0, 101, 1, 0, 0, 1, 14], ['request', 1, 1, 101, 1, 0, 0],
            ['heldAck', 1, 1, 202, 1, 1, 1], ['killed', 1, 1, 202, 1, 1, 1],
            ['edited', 1, 1, 303, 1, 1, 1], ['head', 1, 1, 303, 1, 1, 1], ['wire', 1, 1, 303, 1, 1, 1],
            ['ack', 1, 1, 303, 1, 1, 1], ['returned', 0, 0, 303, 1, 1, 1]]


def fixtures(dest):
    def save(file, rows):
        (dest/(file+'.json')).write_text(json.dumps(rows))
    save('journal', task())
    save('offline', [['crash', 1, 1, 101, 1, 0, 0], ['discard', 0, 0, 101, 1, 0, 0], ['removed', 1, 1, 101, 1, 0, 0]])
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
        removed = [] if r else [['removed', 1, 1, 0, 2, 0, 1, 0, 0]]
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
                    self.assertEqual(path.edges[3], ('Execute', {}))
                    self.assertEqual(path.credit['Recovery.Reply']['traces'], ['journal.json[2]'])
                    self.assertEqual(path.credit['Recovery.Execute']['traces'], ['journal.json[7]'])
                    self.assertEqual(path.credit['Recovery.Publish']['traces'], ['journal.json[0]'])
                if family == 'MultiFile':
                    self.assertEqual(path.credit['MultiFile.SaveA']['traces'], ['MultiFile1Steps.json[0]', 'MultiFile2Steps.json[0]'])
                states[1]['s']['cut'] = False
                with self.assertRaises(ValueError):
                    path.verify(states)
            for family, file, index, field in [('Retries', 'Retry1Steps', 0, 3), ('Combined', 'Retry5Steps', 7, 3),
                                               ('Assets', 'AssetsSteps', 2, 3), ('Tickets', 'TicketsSteps', 1, 3),
                                               ('MultiFile', 'MultiFile1Steps', -2, 1)]:
                raw = dest/(file+'.json')
                rows = json.loads(raw.read_text())
                rows[index][field] ^= 1
                raw.write_text(json.dumps(rows))
                with self.subTest(family=family), self.assertRaises(ValueError):
                    cli.plan(family, dest)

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
            self.assertNotIn('Recovery.Quarantine', actions)
            self.assertNotIn('Retries.Remove', actions)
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
            ('browser_recovery', 'traces.json', [None]*4+[comment()], 'Save Create Restart Resume Finish'),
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
                    self.assertEqual(actions['MC.Finish']['traces'], [f'traces.json[4].journalSteps[{i}]' for i in (4, 5, 6)])
                (dest/'journal.tla').write_text('Missing == FALSE')
                with self.assertRaises(ValueError):
                    evidence.readings(name, child, dest)
