"""Kill the offline GC sweep in a frozen build, then retry in fresh processes."""
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile
import time

from run_mutation_audit import mutate


def contract():
    expected = {(cut, peer) for cut in range(1, 11) for peer in (0, 1)
                if peer or cut not in (5, 6, 7)}
    fields = 'active entries staging blocked restored retained refused final remaining repeat'
    invariants = 'Moved Atomic Published Closed Retention Live Purged Stable'
    mutations = [('Moved', '!.active=@-bit', '!.active=@'),
                 ('Atomic', '!.temp=1', '!.temp=1, !.active=1'),
                 ('Published', '!.active=1, !.temp=0', '!.active=0, !.temp=0'),
                 ('Closed', 'IF Unsafe THEN 1 ELSE 0', '0'),
                 ('Retention', 'IF expired THEN 0 ELSE s.q', '0'),
                 ('Live', 'IF s.peer=1 THEN 1 ELSE s.active', 's.active'),
                 ('Purged', 'IF expired THEN 0 ELSE s.q', 's.q'),
                 ('Stable', '!.pc=8, !.again=s.blocked', '!.pc=8, !.again=1')]
    return expected, fields, invariants, mutations


def build(work, binary):
    server = work/'server.odin'
    gc = work/'attachment_gc.odin'
    probe = work/'gc_probe.odin'
    if (work/'.git').exists() or probe.exists():
        raise ValueError('GC instrumentation requires a disposable campaign snapshot')
    entry, original = server.read_text(), gc.read_text()
    text = original
    for cut, anchor in [
            (1, 'if !manifest_ok || !attachment_gc_sync_directory(batch_dir) do return false'),
            (2, 'if !moved do return false'),
            (3, 'complete_path := storage_layout_path(batch_dir, ATTACHMENT_GC_COMPLETE_NAME)\n\tcomplete_ok :='),
            (4, 'delete(complete_path)\n\treturn complete_ok'),
            (5, 'written_total += written'),
            (6, 'if !synced || source_close_err != nil || destination_close_err != nil do return false'),
            (7, 'stats.restored_files += 1'),
            (8, 'stats.purged_bytes += bytes'),
            (10, 'if apply && os.remove_all(batch_dir) != nil {delete(batch_dir); return false}')]:
        lines = anchor.split('\n')
        # The restore tail and pre-marker path have no separate model edge.
        guard = {3: 'if len(os.args) != 5 do ', 5: 'if total == 0 do '}.get(cut, '')
        lines.insert(1, guard+f'gc_cut("{cut}")')
        text = mutate(text, dict(name=f'GC cut {cut}', old=anchor, new='\n'.join(lines)))
    try:
        server.write_text(mutate(entry, dict(name='probe entry', old='main :: proc() {',
                                             new='original_entry :: proc() {')))
        gc.write_text(text)
        shutil.copyfile(work/'test/model_check/cli_recovery/gc_probe.odin.in', probe)
        subprocess.run([os.getenv('ODIN_BIN', 'odin'), 'build', '.', f'-out:{binary}'],
                       cwd=work, check=True)
    finally:
        probe.unlink(missing_ok=True)
        server.write_text(entry)
        gc.write_text(original)


FIRST = 'att_' + '1'*32
BLOBS = {FIRST: b'a'*65536 + b'tail', 'att_' + '2'*32: b'other'}
STAMP = '1800000000000000000'
BATCH = Path('.quarantine')/('batch-'+STAMP)
MANIFEST = (f'nrc-attachment-quarantine-v1\ncreated_unix_ns={STAMP}\n' + ''.join(
    f'{key}\t{len(data)}\n' for key, data in BLOBS.items())).encode()


def history(binary, root, cut, peer, output):
    root.mkdir()
    for key, data in BLOBS.items():
        (root/key).write_bytes(data)
    capture = (cut, peer) in {(2, 0), (4, 1), (7, 1)}
    samples = []

    def sweep(point=0, live=peer, expired=False, prepare=False):
        cmd = [binary, str(point), FIRST if live else '-', 'expired' if expired else 'young']
        if point == 9:
            # Interrupt the real os.remove_all after three of four unlinks. Directory
            # order varies; at least one blob and one metadata file must be gone.
            cmd = ['strace', '-o', output/f'purge-{peer}.log', '-e', 'trace=unlinkat',
                   '-e', 'inject=unlinkat:signal=SIGKILL:error=EINTR:when=4', *cmd]
        if capture and prepare:
            # Stop after every individual move, manifest, marker, copy chunk,
            # sync and restore rename. Observe again after the actual SIGKILL.
            with subprocess.Popen([*cmd, 'measure'], cwd=root) as proc:
                try:
                    deadline = time.monotonic()+30
                    while time.monotonic() < deadline:
                        pid, status = os.waitpid(proc.pid, os.WUNTRACED | os.WNOHANG)
                        if not pid:
                            time.sleep(.005)
                        elif os.WIFSTOPPED(status) and os.WSTOPSIG(status) == signal.SIGSTOP:
                            samples.append([1, *observe(), 0])
                            proc.send_signal(signal.SIGCONT)
                        else:
                            rc = proc.returncode = os.waitstatus_to_exitcode(status)
                            break
                    else:
                        raise TimeoutError(cmd)
                finally:
                    if proc.returncode is None:
                        proc.kill()
        else:
            rc = subprocess.run(cmd, cwd=root, timeout=30).returncode
        if rc not in ([-signal.SIGKILL] if point else [0, 2]):
            raise ValueError(f'GC {cut}/{peer} point={point} unexpected exit {rc}')
        return int(rc == 2)

    def snapshot():
        return {p.relative_to(root): p.read_bytes() if p.is_file() else None for p in root.rglob('*')}

    def observe():
        files = snapshot()
        active = sum(1 << i for i, key in enumerate(BLOBS) if Path(key) in files)
        entries = sum(p.parent == BATCH for p in files)
        staging = 0
        for path, data in files.items():
            if path.parent == BATCH:
                expected = {**BLOBS, 'manifest.v1': MANIFEST, 'complete': b'ok\n'}[path.name]
            elif path.name in BLOBS and path.parent == Path('.'):
                expected = BLOBS[path.name]
            elif data is not None and path.name.startswith('.upload-') and path.parent == Path('.'):
                staging += 1 if len(data) < len(BLOBS[FIRST]) else 2
                expected = BLOBS[FIRST][:65536] if len(data) < len(BLOBS[FIRST]) else BLOBS[FIRST]
            elif path.parent == Path('.upload-quarantine'):
                expected = BLOBS[FIRST][:65536] if cut == 5 else BLOBS[FIRST]
            elif path in (BATCH, BATCH.parent, Path('.upload-quarantine')):
                expected = None
            else:
                raise ValueError(f'unexpected GC entry {path}')
            if data != expected:
                raise ValueError(f'GC {cut}/{peer}: incorrect bytes at {path}')
        if not entries and BATCH in files:
            raise ValueError('empty batch left behind')
        return active, entries, staging

    if cut > 4 and sweep(live=0, prepare=True):
        raise ValueError('initial quarantine refused')
    sweep(cut, peer if cut > 4 else 0, cut >= 8, prepare=True)
    stopped = snapshot()
    row = [cut, peer, *observe()]
    samples.append([2, *row[2:], 0])
    leftovers = {Path('.upload-quarantine')/(STAMP+'-blob'+p.name): data
                 for p, data in stopped.items() if p.name.startswith('.upload-') and data is not None}
    for attempt, expired in enumerate((False, True, True)):
        blocked = sweep(expired=expired)
        active, entries, staging = observe()
        samples.append([3+int(attempt == 2), active, entries, staging, blocked])
        held = {p: data for p, data in snapshot().items() if p.parent == Path('.upload-quarantine')}
        if held != ({} if expired else leftovers):
            raise ValueError(f'GC {cut}/{peer}: wrong restore staging retention')
        if staging or (blocked and stopped != snapshot()):
            raise ValueError(f'GC {cut}/{peer}: unexpected retry mutation or staging residue')
        if attempt < 2:
            row.extend([blocked, active, entries])
            previous = snapshot()
        else:
            if previous != snapshot():
                raise ValueError(f'GC {cut}/{peer}: repeat changed files')
            row.append(blocked)
    if capture:
        (output/f'collector{cut}.json').write_text(json.dumps(samples))
    return row


def collect(work, output):
    with tempfile.TemporaryDirectory(dir=work.parent) as tmp:
        binary = Path(tmp)/'probe'
        build(work, binary)
        rows = [history(binary, Path(tmp)/f'{cut}-{peer}', cut, peer, output)
                for cut, peer in sorted(contract()[0])]
        (output/'GCCrashes.json').write_text(json.dumps(rows, indent=2)+'\n')
