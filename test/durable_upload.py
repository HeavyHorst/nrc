"""Observe the upload handler from outside Go, including failed Linux syscalls."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

from run_mutation_audit import mutate


def contract():
    # cut: syscall position in a fresh publication. peer: fault class.
    expected = {(0, 0), (1, 3)} | {(i, j) for i in range(1, 11) for j in (1, 2)}
    expected |= {(i, j) for i in (2, 4, 6, 8, 9, 10) for j in (4, 5)}
    fields = 'operations ack names partial retried retryAck finalNames'
    invariants = 'Durable Refusal Complete Restart'
    mutations = [('Durable', 's.done \\cup {s.op}', 'IF s.op=9 THEN s.done ELSE s.done \\cup {s.op}'),
                 ('Refusal', '!.failed=TRUE', '!.failed=FALSE'),
                 ('Complete', 'IF s.op=3 THEN 1', 'IF s.op=1 THEN 1'),
                 ('Restart', '!.op=IF s.names=0 THEN 1 ELSE 2', '!.op=11')]
    return expected, fields, invariants, mutations


def paths(directory):
    body, workspace = b'durable fixture', b'storage'
    name = 'att_' + hashlib.sha256(body).hexdigest()[:32]
    root = directory/'files'
    access = root/'.workspace-access'
    grant = access/name/hashlib.sha256(workspace).hexdigest()
    blob = root/name
    return body, workspace, root, access, grant, blob


def attempt(binary, directory, log, cut=0, fault=0):
    body, workspace, root, _, grant, blob = paths(directory)

    def visible():
        names = 0
        for bit, path, expected in [(1, blob, body), (2, grant, workspace)]:
            if path.exists():
                if path.read_bytes() != expected:
                    raise ValueError(f'incomplete publication: {path}')
                names |= bit
        if list(root.rglob('.upload-*')):
            raise ValueError(f'staging residue: {log}')
        return names

    initial = visible()
    command = ['strace', '-f', '-qq', '-yy', '-s', '512', '-o', log,
               '-e', 'trace=write,fsync,renameat,rename,renameat2', '-e', 'signal=none']
    if fault in (1, 2, 4, 5):
        call, ordinal = {1: ('write', 1), 5: ('write', 2), 3: ('renameat', 1), 7: ('renameat', 2),
                         **{n: ('fsync', i) for i, n in enumerate((2, 4, 6, 8, 9, 10), 1)}}[cut]
        error = 'ENOSPC' if fault in (1, 4) else 'EIO'
        command += ['-e', f'inject={call}:error={error}:when={ordinal}']
    output = subprocess.check_output([*command, binary, '-test.run=^TestDurablePublication$'],
                                     cwd=directory, text=True, timeout=20,
                                     env=dict(os.environ, GOMAXPROCS='1', SHORT_WRITE=str(int(fault == 3))))
    lines = output.splitlines()
    if len(lines) != 3 or lines[0] != 'reply' or lines[2] != 'PASS':
        raise ValueError(output)
    log.with_suffix('.disk.json').write_text(json.dumps([str(directory), initial, visible(), *json.loads(lines[1])]))
    return observation(log, cut, fault)[0]


def observation(log, cut=0, fault=0):
    directory, initial, names, status, ident = json.loads(log.with_suffix('.disk.json').read_text())
    directory = Path(directory)
    body, workspace, root, access, grant, blob = paths(directory)
    if (status, ident) not in ((200, blob.name), (500, '')):
        raise ValueError(log)
    error = 'ENOSPC' if fault in (1, 4) else 'EIO'
    events, failed, partial, stdout = [], [], 0, []
    staged, references = {}, {}
    for number, line in enumerate(log.read_text().splitlines(), 1):
        if 'write(1<' in line:
            match = re.search(r'write\(1<[^>]+>, (".*"), (\d+)\) = (\d+)$', line)
            if not match or match[2] != match[3] or len(json.loads(match[1])) != int(match[2]):
                raise ValueError(line)
            stdout.append(json.loads(match[1]))
            continue
        if str(root) not in line and '"files/' not in line:
            continue
        if stdout or failed:
            raise ValueError(f'unexpected storage activity: {line}')
        if re.search(r'\brename(?:at2?)?\(', line):
            op = 7 if '.workspace-access/' in line else 3
            destination = grant if op == 7 else blob
            if re.findall(r'"([^"]+)"', line) != [str(p.relative_to(directory)) for p in (staged[op-2], destination)]:
                raise ValueError(line)
        else:
            match = re.search(r'(write|fsync)\(\d+<([^>]+)>', line)
            if not match:
                raise ValueError(line)
            path = Path(match[2])
            if match[1] == 'write':
                op = {root: 1, grant.parent: 5}[path.parent]
                payload = body[partial:] if op == 1 else workspace
                if (not re.fullmatch(r'\.upload-\d+', path.name) or staged.setdefault(op, path) != path
                        or f'>, "{payload.decode()}", {len(payload)})' not in line):
                    raise ValueError(line)
            elif path == root:
                op = 10 if 9 in events else 4
            elif path in (access, grant.parent):
                op = 9 if path == access else 8
            else:
                op = {root: 2, grant.parent: 6}[path.parent]
                if path != staged.get(op-1, blob if op == 2 else grant):
                    raise ValueError(f'sync of wrong file: {line}')
        references[op] = f'{log.name}:{number}'
        if ' = -1 ' in line:
            if fault == 0 or (fault == 3 and 'EFBIG' not in line) or (
                    fault != 3 and (error not in line or '(INJECTED)' not in line)):
                raise ValueError(line)
            failed.append(op)
        elif fault == 3 and op == 1 and line.endswith(' = 3'):
            partial += 3
        else:
            size = {1: len(body), 5: len(workspace)}.get(op, 0)
            if not line.endswith(f' = {size}'):
                raise ValueError(line)
            events.append(op)
    if (stdout != ['reply\n', f'[{status},"{ident}"]\n', 'PASS\n'] or failed != ([cut] if cut else [])
            or events != sorted(set(events))):
        raise ValueError((log, events, failed, cut))
    return [sum(1 << (n-1) for n in events), int(status == 200), names, partial], initial, events, failed, directory, references


def collect(work, output):
    proxy = work/'services/auth/tailscale-proxy'
    shutil.copyfile(work/'test/model_check/cli_recovery/durable_test.go.in', proxy/'durable_test.go')
    binary = work.parent/'upload-probe'
    source = proxy/'main.go'
    original = source.read_text()
    rows = []
    try:
        for variant in ('baseline', 'missing-directory-sync'):
            if variant != 'baseline':
                source.write_text(mutate(original, dict(name=variant, old='return dir.Sync()', new='return nil')))
            subprocess.run(['go', 'test', '-c', '-o', binary, '.'], cwd=proxy, check=True)
            schedules = sorted(contract()[0]) if variant == 'baseline' else [(0, 0)]
            for cut, fault in schedules:
                with tempfile.TemporaryDirectory(dir=work.parent) as tmp:
                    directory = Path(tmp)
                    (directory/'files').mkdir()
                    label = f'{variant}-{cut}-{fault}'
                    if fault >= 4 and attempt(binary, directory, output/(label+'-seed.trace')) != [1023, 1, 3, 0]:
                        raise ValueError('incomplete reuse fixture')
                    first = attempt(binary, directory, output/(label+'.trace'), cut, fault)
                    retry = attempt(binary, directory, output/(label+'-retry.trace'))
                    row = [cut, fault, *first, *retry[:3]]
                    if variant == 'baseline':
                        rows.append(row)
                    else:
                        (output/'missing-directory-sync.json').write_text(json.dumps([row]))
    finally:
        source.write_text(original)
        (proxy/'durable_test.go').unlink()
    (output/'DurableUpload.json').write_text(json.dumps(rows))
