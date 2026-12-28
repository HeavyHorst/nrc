"""Recheck bounded family archives without launching a campaign or TLC."""
import json
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest.mock import patch

import run_cli_recovery as recovery


def record_run(runner, module, cfg, folder, stem, violation=None):
    base = str(folder/stem)
    code = 12 if violation else 0
    args = ['java', 'tlc2.TLC', '-dumptrace', 'json', base+'.log.trace.json', '-config', base+'.cfg', module.name]
    start = dict(log=base+'.log', receipt=base+'.log.run.json')
    (folder/f'{stem}.cfg').write_text(cfg)
    (folder/f'{stem}.log.run.json').write_text(json.dumps(dict(command=args, exit_code=code)))
    (folder/f'{stem}.runner').write_text(json.dumps(start)+'\n'+json.dumps(dict(start, exit_code=code)))
    log = folder/f'{stem}.log'
    if violation:
        log.write_text(f'Invariant {violation} is violated')
        (folder/f'{stem}.log.trace.json').write_text(json.dumps(dict(counterexample=dict(state=[[1, {}], [2, {}]]))))
        return dict(invariant=violation, witness_steps=1)
    log.write_text('Model checking completed. No error has been found.\n'
                   '4 distinct states found, 0 states left on queue\ndepth of the complete state graph search is 3')
    return dict(distinct=4, depth=3, exhausted=True)


class FamilyArchiveTests(unittest.TestCase):
    def archive(self, name, families):
        self.dest = Path(self.enterContext(tempfile.TemporaryDirectory()))
        spec = shutil.copytree(recovery.ROOT/'test/model_check/cli_recovery/spec', self.dest/'spec')
        self.child = {}
        self.name = name
        with patch.object(recovery, 'bfs', record_run):
            for family in families:
                schedules, fields, _, _ = recovery.contract(family)
                rows = [list(pair)+[1]*len(fields) for pair in sorted(schedules)]
                if family == 'Retries':
                    for row in rows:
                        row[9] = int((row[0], row[2]) == (2, 1))
                if family == 'DurableUpload':
                    (self.dest/'missing-directory-sync.json').write_text('[[0,0,119,1,3,0,34,1,3]]')
                filename = 'cli-recovery' if family == 'Recovery' else family
                (self.dest/f'{filename}.json').write_text(json.dumps(rows))
                block = self.child
                if family not in ('Recovery', 'ProxyGC'):
                    block = self.child['staging' if family == 'Staging' else family] = {}
                recovery.check(None, spec, self.dest, block, family)
        recovery.audit_families(name, self.child, self.dest)

    def reject_file(self, filename, replacement=None):
        path = self.dest/filename
        original = path.read_text()
        with self.subTest(filename=filename, replacement=replacement):
            if replacement is None:
                path.unlink()
            else:
                path.write_text(replacement)
            with self.assertRaises((ValueError, FileNotFoundError)):
                recovery.audit_families(self.name, self.child, self.dest)
        path.write_text(original)

    def test_cli(self):
        self.archive('cli_recovery', ('Recovery', 'Assets', 'Tickets', 'MultiFile', 'Retries', 'Combined'))
        self.reject_file('baseline.tla', 'changed')
        self.reject_file('Assets/Once.log.trace.json')
        self.reject_file('Tickets/search.cfg', 'changed')
        self.reject_file('MultiFile/late.runner')
        self.reject_file('Retries/saved1.tla', 'changed')
        self.reject_file('Combined.json')
        rows = json.loads((self.dest/'Combined.json').read_text())
        rows[0] = rows[1]
        self.reject_file('Combined.json', json.dumps(rows))
        del self.child['Combined']['negative']
        with self.assertRaises(KeyError):
            recovery.audit_families(self.name, self.child, self.dest)

    def test_proxy(self):
        self.archive('proxy_gc', ('ProxyGC', 'DurableUpload', 'GCCrashes', 'StorageRetry', 'Staging'))
        self.reject_file('ProxyGC/baseline.log.run.json')
        self.reject_file('Staging.json')
        self.reject_file('StorageRetry/search.log')
        self.reject_file('GCCrashes/Atomic.cfg', 'changed')
        self.reject_file('missing-directory-sync.json')
        self.reject_file('missing-directory-sync.json', '[[0,0,118,1,3,0,34,1,3]]')
        self.reject_file('DurableUpload/missing-directory-sync.tla')
        self.reject_file('DurableUpload/missing-directory-sync.log.run.json')
        self.child['DurableUpload']['implementation_mutant']['distinct'] += 1
        with self.assertRaises(ValueError):
            recovery.audit_families(self.name, self.child, self.dest)
        del self.child['DurableUpload']['implementation_mutant']
        with self.assertRaises(KeyError):
            recovery.audit_families(self.name, self.child, self.dest)
