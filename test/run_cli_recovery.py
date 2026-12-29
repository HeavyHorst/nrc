"""Match real CLI kill histories before exploring the bounded recovery model."""
import argparse
import json
import os
from pathlib import Path
import subprocess

import browser_storage_contract
import client_evidence
import durable_upload
import gc_crashes
import storage_retry
from campaign_report import campaign_report
from model_hunts import bfs, bfs_result
from run_browser_recovery import CFG, ROOT, vector
from run_cli_model import FAMILIES
from run_mutation_audit import mutate


TRACE_CFG = 'INIT Start\nNEXT Step\nINVARIANT Missing\n'


def contract(family):
    if family == 'Recovery':
        expected = {(a, b) for a in range(1, 7) for b in range(3)}
        fields = 'before receipt task file post pending outcome account gc'
        invariants = 'Once Guard Cleanup Replay Uploads Isolation Available'
        mutations = [('Once', '!.writes=@+1', '!.writes=@+2'),
                     ('Guard', 'IF s.rev=1', 'IF s.rev>=1'),
                     ('Cleanup', 'IF s.result>=3', 'IF FALSE'),
                     ('Replay', 'IF s.receipts>0', 'IF FALSE'),
                     ('Isolation', 'IF other THEN', 'IF FALSE THEN'),
                     ('Available', 's.blob=1 \\/ s.rev#1', 'TRUE'),
                     ('Uploads', 'IF s.checkpoint=1', 'IF FALSE')]
    elif family == 'BrowserStorage':
        expected, fields, invariants, mutations = browser_storage_contract.contract()
    elif family == 'RestoreGate':
        expected = {(cut, fault) for cut in (1, 2) for fault in range(1, 8)}
        fields = 'ready stable matched denied pending rows posts'
        invariants = 'Generation Pair Content Journal Stable Channels'
        mutations = [('Generation', 'IF s.peer=4', 'IF FALSE'),
                     ('Pair', 'IF s.peer \\in {2,3}', 'IF FALSE'),
                     ('Content', 'IF s.peer \\in {5,6}', 'IF FALSE'),
                     ('Channels', '!.matched=s.epoch', '!.matched=IF s.pc=7 THEN 0 ELSE s.epoch'),
                     ('Journal', '!.epoch=1', '!.epoch=0'),
                     ('Stable', '!.stable=s.epoch', '!.stable=0')]
    elif family == 'BackupRestore':
        expected = {(a,b) for a in (1,2) for b in (1,2,3)}
        fields = 'partialData partialFiles initialRows initialBlobs blocked posts replay finalRows pending downloads'
        invariants = 'Offline Paired Source Once Replay Cleanup Available'
        mutations = [('Offline', '!.partial= <<d,f>>', '!.partial= <<d,f>>, !.online=TRUE'),
                     ('Paired', '!.files=s.cut', '!.files=1'),
                     ('Source', 'IF s.blocked=0 THEN 4 ELSE 5', '5'),
                     ('Once', '!.rows=@+(2-s.rows)', '!.rows=@+1'),
                     ('Replay', '!.replay=s.rows-1', '!.replay=0'),
                     ('Cleanup', '!.pending=0', '!.pending=1'),
                     ('Available', '!.downloads=s.files', '!.downloads=1')]
    elif family == 'BackupPublish':
        expected = {(a,1) for a in range(1,9)}
        fields = 'stop resumed preserved archives success'
        invariants = 'Discovery Exclusive Restart Verified Published'
        mutations = [('Discovery', 'IF s.cut=2', 'IF FALSE'),
                     ('Exclusive', 'IF s.cut \\in {3,4}', 'IF FALSE'),
                     ('Restart', '!.resumed=1', '!.resumed=0'),
                     ('Verified', 's.cut=6', 'FALSE'),
                     ('Published', 'IF s.cut>=7', 'IF s.cut=7')]
    elif family == 'DurableUpload':
        expected, fields, invariants, mutations = durable_upload.contract()
    elif family == 'GCCrashes':
        expected, fields, invariants, mutations = gc_crashes.contract()
    elif family == 'StorageRetry':
        expected, fields, invariants, mutations = storage_retry.contract()
    elif family == 'Staging':
        expected = {(1, 0), (2, 1)}
        fields = 'initial dry dryQ stopped stoppedQ retry retryQ expired expiredQ repeat repeatQ'
        invariants = 'Preview Atomic Retained Purged Stable'
        mutations = [('Preview', 'PreviewStep == Record(2,s.src,s.q)', 'PreviewStep == Record(2,0,s.q)'),
                     ('Atomic', 'Record(3,s.src-f,f)', 'Record(3,s.src,f)'),
                     ('Retained', 'Record(5,0,s.src+IF s.eligible THEN 0 ELSE s.q)', 'Record(5,0,s.src)'),
                     ('Purged', 'Record(7,s.src,IF s.eligible THEN 0 ELSE s.q)', 'Record(7,s.src,s.q)'),
                     ('Stable', 'Record(8,s.src,s.q)', 'Record(8,1,s.q)')]
    elif family == 'ProxyGC':
        expected = {(cut, 2 if cut == 4 else 1) for cut in range(1, 7)}
        fields = 'temp active grant confirmed locks remaining quarantine before blocked posts replay receipts pending blob'
        invariants = 'Publication Exclusion Offline Live Distinct Restored Replay'
        mutations = [('Publication', '!.published=@ \\cup {i}, !.blob=1', '!.published=@ \\cup {i}, !.blob=0'),
                     ('Exclusion', '!.locks=@+1, !.proxy=FALSE', '!.locks=@, !.proxy=FALSE'),
                     ('Offline', r's.pc=7 /\ ~s.server /\ ~s.proxy', 's.pc=7'),
                     ('Live', '!.pc=5, !.blob=IF s.receipts={} THEN 0 ELSE @', '!.pc=5, !.blob=0'),
                     ('Distinct', '!.pc=8, !.blob=', '!.pc=8, !.receipts={1}, !.blob='),
                     ('Restored', 's.blob=0 /\\ s.blocked=1', 's.blob=0'),
                     ('Replay', '!.replay=Cardinality(s.receipts)', '!.replay=0')]
    elif family == 'Combined':
        expected = {(cut, order, first) for cut in (4, 5) for order in (0, 1) for first in (1, 2)}
        fields = 'saved1 posts1 saved2 reopened posts2 busy posts fresh replay pending receipt'
        invariants = 'Boundary Once Checkpoint Responses Journal CleanupOrder'
        mutations = [('Boundary', 'restored == s.receipt', 'restored == 0'),
                     ('Once', '!.writes=@+(1-s.receipt)', '!.writes=@+1'),
                     ('Checkpoint', '!.posts=@+(1-s.saved)', '!.posts=@+1'),
                     ('Responses', '!.replay=@+s.receipt', '!.replay=@'),
                     ('Journal', '!.pending=Clients', '!.pending={0}'),
                     ('CleanupOrder', '!.pending=@ \\ {i}', '!.pending={}')]
    elif family == 'Retries':
        expected = {(a, n, b) for a in range(1, 4) for n in (0, 1) for b in range(1, 4)
                    if (a, b) != (3, 1)}
        fields = 'saved1 receipt1 posts1 saved2 receipt2 posts2 removed busy posts fresh replay pending receipt'
        invariants = 'Exclusive Released Once Confirmed Responses Journals Held Durable'
        mutations = [('Exclusive', '!.busy=@+1', '!.busy=@+1, !.locked=FALSE'),
                     ('Released', '!.round=@+1, !.locked=FALSE', '!.round=@+1, !.locked=TRUE'),
                     ('Once', '!.writes=@+(1-s.receipt), !.receipt=1,', '!.writes=@+1, !.receipt=1,'),
                     ('Confirmed', '!.saved=1', '!.saved=0'),
                     ('Responses', '!.replay=@+s.receipt', '!.replay=@'),
                     ('Journals', '!.pending=@ \\ {i}', '!.pending={}'),
                     ('Held', '!.replied=@ \\cup {i}', '!.replied=@ \\cup {i}, !.owners=@ \\ {i}'),
                     ('Durable', '!.confirmed=@ \\cup {i}', '!.confirmed=@')]
    elif family == 'MultiFile':
        expected = {(cut, fault) for cut in range(1, 5) for fault in range(3) if fault != 2 or cut >= 3}
        fields = 'checkpoint first second receipt attachments pending blocked'
        invariants = 'Atomic Available Digest Prefix'
        mutations = [('Atomic', '!.files=s.saved', '!.files=1'),
                     ('Available', '(s.saved=0 \\/ 1 \\in s.blobs)', 'TRUE'),
                     ('Digest', '(s.fault#1 \\/ s.blocked=1)', 'TRUE'),
                     ('Prefix', 'IF s.saved=1 THEN 3 ELSE 1', '1')]
    else:
        existing = {2} if family == 'Assets' else {2, 3}
        expected = {(cut, peer, kind) for cut in (1, 2) for kind in range(1, 4)
                    for peer in range(3) if not peer or kind in existing}
        fields = 'before receipt target outcome pending child'
        invariants = 'Once Replay Cleanup Deleted '
        if family == 'Assets':
            invariants += 'Guard Created Attachment'
            mutations = [('Guard', 'IF s.peer=1 THEN 3', 'IF FALSE THEN 3'),
                         ('Attachment', 'Execute(Refusal,s.kind=3)', 'Execute(Refusal,FALSE)'),
                         ('Deleted', 'IF s.live=0 THEN 4', 'IF FALSE THEN 4')]
        else:
            invariants += 'Recipient Internal Parent'
            mutations = [('Recipient', 'IF s.kind=2', 'IF FALSE'),
                         ('Internal', 'IF s.kind=2', 'IF s.kind#1'),
                         ('Parent', 'Execute(Refusal,s.kind#1)', 'Execute(Refusal,FALSE)')]

    controls = {family: mutations}
    if family in ('Assets', 'Tickets'):
        controls['Records'] = [('Once', '!.writes=@+1', '!.writes=@+2'),
                               ('Replay', 'IF s.receipts=1', 'IF FALSE'),
                               ('Cleanup', 'IF s.result>=3', 'IF FALSE')]
    return expected, fields.split(), invariants, controls


def projections(family, output):
    expected, fields, invariants, controls = contract(family)
    filename = 'cli-recovery' if family == 'Recovery' else family
    rows = json.loads((output / (filename+'.json')).read_text())
    width = len(next(iter(expected)))
    if not isinstance(rows, list) or len(rows) != len(expected) or {tuple(r[:width]) for r in rows
            if isinstance(r, list) and len(r) == width + len(fields)} != expected:
        raise ValueError(f'{family}: incomplete schedules or observations')
    if family == 'Retries' and any(r[9] != int((r[0], r[2]) == (2, 1)) for r in rows):
        raise ValueError('unexpected removal schedule')
    scenario = 'fault' if family == 'MultiFile' else 'peer'

    def wrapper(log):
        data = ',\n'.join(map(vector, log))
        return rf'''---- MODULE RecoveryTrace ----
EXTENDS {family}
VARIABLE i
Log == <<{data}>>
Start == Init /\ i=0
Step == \/ /\ i<Len(Log) /\ Action /\ UNCHANGED i
           /\ s'.cut \in {{0,Log[i+1][1]}} /\ s'.{scenario} \in {{0,Log[i+1][2]}}
        \/ /\ i<Len(Log) /\ s.pc=8 /\ Obs=Log[i+1] /\ s'=Initial /\ i'=i+1
        \/ UNCHANGED <<s,i>>
Missing == i#Len(Log)
====
'''

    baseline = wrapper(rows)
    implementation = {}
    if family == 'BackupPublish':
        for name, row in [('ignored-discovery', [2,1,1,1,1,4,1]), ('clobber', [8,1,1,1,0,4,1])]:
            mutant = json.loads((output/(name+'.json')).read_text())
            if mutant != [row]:
                raise ValueError(f'{name}: unexpected publication outcome: {mutant}')
            implementation[name] = wrapper(mutant)
    if family == 'DurableUpload':
        mutant = json.loads((output/'missing-directory-sync.json').read_text())
        if mutant != [[0, 0, 119, 1, 3, 0, 34, 1, 3]]:
            raise ValueError('expected only the four directory syncs to be missing from each attempt')
        implementation['missing-directory-sync'] = wrapper(mutant)
    negative = {}
    for col, name in enumerate(fields, width):
        bad = [row.copy() for row in rows]
        if name == 'account':
            bad[0][col] = 2
        elif name == 'gc':
            bad[6][col] = 0
        else:
            row = next((r for r in bad if r[col]), bad[0])
            row[col] ^= 1
        negative[name] = wrapper(bad)
    return len(rows), baseline, implementation, negative, invariants, controls


def check(runner, spec, output, report, family):
    count, baseline, implementation, negative, invariants, controls = projections(family, output)
    report['histories'] = count
    if family != 'Recovery':
        output = output / family
        output.mkdir()

    def replay(name, text, violation=None):
        trace = spec / 'RecoveryTrace.tla'
        trace.write_text(text)
        (output / (name+'.tla')).write_text(text)
        return bfs(runner, trace, TRACE_CFG, output, name, violation)

    report['replay'] = replay('baseline', baseline, 'Missing')
    if family == 'BackupPublish':
        report['implementation_mutants'] = {k: replay(k, v) for k, v in implementation.items()}
    if family == 'DurableUpload':
        report['implementation_mutant'] = replay('missing-directory-sync', implementation['missing-directory-sync'])
    report['negative'] = {k: replay(k, v) for k, v in negative.items()}
    model = spec / (family+'.tla')
    report['search'] = bfs(runner, model, CFG+f'INVARIANTS {invariants}\n', output, 'search')
    report['late'] = bfs(runner, model, CFG+'INVARIANT NoLate\n', output, 'late', 'NoLate')
    report['mutants'] = {}

    for name, mutations in controls.items():
        module = spec / (name+'.tla')
        source = module.read_text()
        try:
            for inv, old, new in mutations:
                module.write_text(mutate(source, dict(name=inv, old=old, new=new)))
                report['mutants'][inv] = bfs(runner, model, CFG+f'INVARIANT {inv}\n', output, inv, inv)
        finally:
            module.write_text(source)


def audit_families(name, child, dest):
    """Rebuild the original bounded-history checks independently of the step evidence."""
    from real_coverage import checked_control, checked_run

    families = {'cli_recovery': FAMILIES,
                'proxy_gc': ('ProxyGC', 'DurableUpload', 'GCCrashes', 'StorageRetry', 'Staging')}
    for family in families[name]:
        folder = dest if family == 'Recovery' else dest/family
        block = child if family in ('Recovery', 'ProxyGC') else child['staging' if family == 'Staging' else family]
        count, baseline, implementation, negative, invariants, controls = projections(family, dest)
        mutants = {inv for mutations in controls.values() for inv, _, _ in mutations}
        if (block['histories'] != count or block['negative'].keys() != negative.keys()
                or block['mutants'].keys() != mutants or (folder/'baseline.tla').read_text() != baseline):
            raise ValueError(f'{family}: changed history projection or controls')

        def result(stem, module, cfg, violation, stats):
            checked_run(folder, stem, module, cfg, violation)
            actual = bfs_result(folder/f'{module}.tla', cfg, folder/f'{stem}.log', stem, violation,
                                12 if violation else 0)
            if actual != stats or actual.get('witness_steps', actual.get('distinct')) < 1:
                raise ValueError(f'{family}/{stem}: inconsistent TLC statistics')

        result('baseline', 'RecoveryTrace', TRACE_CFG, 'Missing', block['replay'])
        for stem, text in negative.items():
            checked_control(folder, stem, 'RecoveryTrace', TRACE_CFG, text, block['negative'][stem])
        for stem, text in implementation.items():
            checked_control(folder, stem, 'RecoveryTrace', TRACE_CFG, text, block['implementation_mutant'])
        result('search', family, CFG+f'INVARIANTS {invariants}\n', None, block['search'])
        result('late', family, CFG+'INVARIANT NoLate\n', 'NoLate', block['late'])
        for inv in mutants:
            result(inv, family, CFG+f'INVARIANT {inv}\n', inv, block['mutants'][inv])


def client_control(work, output):
    source = work/'cli/cmd/nrc/recovery.go'
    original = source.read_text()
    for case in ('baseline', 'omit-workspace'):
        if case != 'baseline':
            source.write_text(mutate(original, dict(name=case, old='s.Config.Server, s.Config.WorkspaceID,',
                                                    new='s.Config.Server,')))
        run = subprocess.run(['go', 'test', '-count=1', '-run', '^TestRecoveryCommands$', '-v', './cmd/nrc'],
                             cwd=work/'cli', text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        (output / f'client-{case}.log').write_text(run.stdout)
        if case == 'baseline':
            run.check_returncode()
            if '--- PASS: TestRecoveryCommands' not in run.stdout:
                raise ValueError('CLI test did not execute')
        elif run.returncode != 1 or 'exposed workspace:' not in run.stdout:
            raise ValueError('CLI mutant did not expose the pending entry')
    source.write_text(original)
    return 'workspace omission detected'


def upload_probe(work, scratch):
    proxy = work/'services/auth/tailscale-proxy'
    overlay = scratch/'cli-upload.json'
    fixture = work/'test/model_check/cli_recovery/cli_upload_test.go.in'
    overlay.write_text(json.dumps({'Replace': {str(proxy/'cli_upload_test.go'): str(fixture)}}))
    binary = scratch/'cli-upload'
    subprocess.run(['go', 'test', '-overlay', overlay, '-c', '-o', binary, '.'], cwd=proxy, check=True)
    return binary


def sweep_probe(work):
    # Reuse the fixed-clock entry point, not the proxy campaign's crash hooks.
    server, probe = work/'server.odin', work/'gc_probe.odin'
    if (work/'.git').exists() or probe.exists():
        raise ValueError('GC probe requires a disposable campaign snapshot')
    binary = work.parent/'cli-gc'
    original = server.read_text()
    try:
        server.write_text(mutate(original, dict(name='probe entry', old='main :: proc() {',
                                                new='original_entry :: proc() {')))
        probe.write_bytes((work/'test/model_check/cli_recovery/gc_probe.odin.in').read_bytes())
        subprocess.run([os.getenv('ODIN_BIN', 'odin'), 'build', '.', f'-out:{binary}'], cwd=work, check=True)
    finally:
        probe.unlink(missing_ok=True)
        server.write_text(original)
    return binary


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    with campaign_report(ROOT, 'cli-recovery', parser.parse_args()) as (work, output, report):
        runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'], cwd=work, text=True).strip()
        subprocess.run(['go', 'test', '-count=1', '-run', '^TestCLIRecovery$', '.'], cwd=work/'test/e2e',
                       env=dict(os.environ, NRC_OPERATION_TRACE_DIR=str(output),
                                NRC_CLI_GC=str(sweep_probe(work)),
                                NRC_CLI_UPLOAD=str(upload_probe(work, work.parent))), check=True)
        spec = work/'test/model_check/cli_recovery/spec'
        report['client_evidence'] = client_evidence.match('cli_recovery', runner, spec, output)
        for family in FAMILIES:
            block = report if family == 'Recovery' else report.setdefault(family, {})
            check(runner, spec, output, block, family)
        report['client_control'] = client_control(work, output)
        report['status'] = 'passed'
