"""Replay paired, stopped-volume backups with an independently retained CLI journal."""
import argparse
from contextlib import closing, contextmanager
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import signal
import socket
import sqlite3
import subprocess
import tempfile
import time
import urllib.request

from browser_fixture import ports
from campaign_report import campaign_report
from run_browser_recovery import ROOT
from run_cli_recovery import check
from run_mutation_audit import mutate
from test_backup import BackupTests


WORKSPACE = 'operation-recovery'
VOLUMES = {'data': 'active-sqlite', 'files': 'shared'}
CONTENT = [b'original file\x00', b'later revision\xff']
BLOBS = ['att_' + hashlib.sha256(body).hexdigest()[:32] for body in CONTENT]


def build(work):
    tools = work.parent
    subprocess.run([os.getenv('ODIN_BIN', 'odin'), 'build', '.', f'-out:{tools}/server'], cwd=work, check=True)
    proxy = work/'services/auth/tailscale-proxy'
    shutil.copyfile(work/'test/model_check/cli_recovery/proxy_test.go.in', proxy/'publication_test.go')
    subprocess.run(['go', 'test', '-c', '-o', tools/'proxy', '.'], cwd=proxy, check=True)
    source = work/'cli/cmd/nrc/recovery.go'
    anchor = 'if err = os.Remove(path); err == nil {'
    source.write_text(mutate(source.read_text(), dict(name='confirmed before cleanup', old=anchor,
        new='if os.Getenv("STOP_CONFIRMED") == "1" { os.Exit(73) }; '+anchor)))
    subprocess.run(['go', 'build', '-o', tools/'nrc', './cmd/nrc'], cwd=work/'cli', check=True)


@contextmanager
def running(tools, directory, env, log):
    processes = []
    try:
        for command, port in [([tools/'server'], env['NRC_PORT']),
                              ([tools/'proxy', '-test.run=^TestPublicationProxy$'], env['LISTEN'].split(':')[1])]:
            proc = subprocess.Popen(command, cwd=directory, env=env, stdout=log, stderr=subprocess.STDOUT)
            processes.append(proc)
            deadline = time.monotonic()+90
            while True:
                if proc.poll() is not None or time.monotonic() > deadline:
                    raise RuntimeError(f'{command} unavailable; see processes.log')
                try:
                    with socket.create_connection(('127.0.0.1', int(port)), timeout=1) as sock:
                        sock.sendall(b'GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n')
                        if sock.recv(5, socket.MSG_WAITALL) == b'HTTP/':
                            break
                except OSError:
                    time.sleep(.05)
        yield
    finally:
        for proc in reversed(processes):
            proc.send_signal(signal.SIGINT if proc is processes[0] else signal.SIGTERM)
            try:
                proc.wait(timeout=15)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
        if len(processes) == 2 and [p.returncode for p in processes] != [0, -signal.SIGTERM]:
            raise RuntimeError(f'unexpected shutdown: {[p.returncode for p in processes]}')


def snapshot(directory, keys):
    rows = {}
    shards = list((directory/'data').glob('sharded-*/shard_*/workspace.sqlite3'))
    assert len(shards) == 256
    for path in shards:
        with closing(sqlite3.connect(path.as_uri()+'?mode=ro', uri=True)) as db:
            db.execute('BEGIN')
            if not db.execute('SELECT 1 FROM assets LIMIT 1').fetchone():
                continue
            assert db.execute('PRAGMA integrity_check').fetchall() == [('ok',)]
            assert not db.execute('PRAGMA foreign_key_check').fetchall()
            entries = db.execute('''SELECT r.operation_id, a.id, a.preview, f.file_id, f.size
                FROM operation_receipts r JOIN assets a ON a.workspace=r.workspace AND a.id=r.result
                JOIN asset_attachments f ON f.workspace=a.workspace AND f.asset_id=a.id
                WHERE r.workspace=? AND r.opcode=30 AND a.asset_type=3''', (WORKSPACE.encode(),)).fetchall()
            for table in ('operation_receipts', 'assets', 'asset_attachments'):
                assert db.execute('SELECT count(*) FROM '+table).fetchone()[0] == len(entries)
            for key, entity, preview, blob, size in entries:
                index = keys.index(key.hex())
                assert index not in rows and blob.decode() == BLOBS[index]
                assert int.from_bytes(size, 'big') == len(CONTENT[index])
                rows[index] = (int.from_bytes(entity, 'big'), preview)
    return rows


def verify_pair(backup, other, output):
    # The operator must use one checksum list, never two independently valid lists.
    with tempfile.TemporaryDirectory() as tmp:
        stage = Path(tmp)
        for item in backup.glob('*.tar.gz'):
            (stage/item.name).symlink_to(item)
        sums = backup/'SHA256SUMS'
        volumes, = [line.split('=', 1)[1].split() for line in (backup/'manifest.txt').read_text().splitlines()
                    if line.startswith('volumes=')]
        assert set(VOLUMES.values()) <= set(volumes)
        assert {line.split()[1] for line in sums.read_text().splitlines()} == {f'./{v}.tar.gz' for v in volumes}
        def valid():
            return subprocess.run(['sha256sum', '-c', sums], cwd=stage,
                                  stdout=output, stderr=subprocess.STDOUT).returncode == 0
        assert valid()
        for volume in VOLUMES.values():
            path = stage/(volume+'.tar.gz')
            path.unlink()
            assert not valid()
            path.symlink_to(other/path.name)
            assert not valid()
            path.unlink()
            path.symlink_to(backup/path.name)
        assert valid()


def restore(backup, target, order):
    # Model the manual restore in an empty installation. Interrupt between
    # archives, discard the partial installation, then repeat from the same pair.
    partial = target.with_suffix('.partial')
    observed = [0, 0]
    if order != 1:
        name = 'data' if order == 2 else 'files'
        (partial/name).mkdir(parents=True)
        result = subprocess.run(['bash', '-ec', 'tar -xzf "$1" -C "$2"; kill -KILL $$', 'restore',
                                 backup/(VOLUMES[name]+'.tar.gz'), partial/name])
        assert result.returncode == -signal.SIGKILL and not target.exists()
        observed = [int((partial/item).is_dir() and any((partial/item).iterdir())) for item in VOLUMES]
        shutil.rmtree(partial)
    for name, volume in VOLUMES.items():
        (partial/name).mkdir(parents=True)
        subprocess.run(['tar', '-xzf', backup/(volume+'.tar.gz'), '-C', partial/name], check=True)
    partial.rename(target)
    return observed


def publication(cut, mutant=False):
    fixture = BackupTests()
    fixture.setUp()
    try:
        stamp = '20260101T000000Z'
        final = fixture.backups/stamp
        existing = fixture.backups/(stamp+'.partial') if cut == 3 else final
        bindir = fixture.root/'bin'
        date = bindir/'date'
        date.write_text(f'#!/bin/sh\necho {stamp}\n')
        date.chmod(0o755)
        if cut in (3,4):
            existing.mkdir(parents=True)
            (existing/'manifest.txt').write_text('original')
        if cut == 6:
            gzip = bindir/'gzip'
            gzip.write_text('''#!/bin/sh
set -e
/usr/bin/gzip "$1"
if [ "$1" = ./stopped-sqlite.tar ]; then printf bad > "$1.gz"; fi
''')
        if cut in (7,8):
            mv = bindir/'mv'
            mv.write_text('''#!/bin/bash
set -eu
dest=${!#}
mkdir "$dest"
stat -c %i "$dest" > "$BACKUP_TEST_ROOT/inode"
if [[ $LATE_EMPTY == 0 ]]; then printf original > "$dest/manifest.txt"; fi
exec /usr/bin/mv "$@"
''')
            mv.chmod(0o755)
        if mutant and cut == 8:
            fixture.script.write_text(mutate(fixture.script.read_text(), dict(name='clobber', old='mv -nT', new='mv -T')))
        elif mutant:
            anchor = 'running_services=$(docker compose "${COMPOSE_ARGS[@]}" ps --services --filter status=running)'
            ignored = mutate(fixture.script.read_text(), dict(name='ignore discovery failure',
                             old=anchor, new=anchor+' || true'))
            fixture.script.write_text(mutate(ignored, dict(name='omit stop list check',
                                      old='if service not in sys.argv[1].splitlines():', new='if False:')))
        result = fixture.run_backup(BACKUP_TEST_FAILURE={2:'partial-services',5:'late-copy'}.get(cut,''),
                                    LATE_EMPTY=str(int(cut == 8)), LC_ALL='C')
        if not mutant and cut in (2,5):
            assert result.returncode == {2:13,5:9}[cut], result
        if cut == 6:
            assert result.stdout.count('.tar.gz: OK') == 4 and 'tar:' in result.stderr, result
        stopped = (fixture.root/'stop-called').exists()
        for marker in ('stop-called', 'start-called'):
            path = fixture.root/marker
            assert path.exists() == stopped
            if stopped:
                expected = ['websocket-server'] if cut == 2 else ['tailscale-proxy', 'websocket-server']
                assert sorted(path.read_text().split()) == expected
        preserved = cut not in (3,4,7) or (list(existing.iterdir()) == [existing/'manifest.txt'] and
                                           (existing/'manifest.txt').read_text() == 'original')
        if cut in (7,8):
            preserved &= final.stat().st_ino == int((fixture.root/'inode').read_text())
            if cut == 8:
                preserved &= not any(final.iterdir())
        if cut != 3:
            assert not list(fixture.backups.glob('*.partial'))
        return [cut, 1, int(stopped), int(stopped and not (fixture.root/'stopped').exists()),
                int(preserved), len(list(final.rglob('*.tar.gz'))), int(result.returncode == 0)]
    finally:
        fixture.doCleanups()


def check_staged(work, output, backups, originals, keys, journal, cli, addr, env, log):
    rows, scopes = [], set()
    tools = work.parent
    saved = journal.read_bytes()
    for cut, original in enumerate(backups, 1):
        for fault in range(1, 8):
            print('Stage', cut, fault, flush=True)
            with tempfile.TemporaryDirectory(dir=tools) as tmp:
                backup = Path(tmp)/original.name
                shutil.copytree(original, backup)
                target = Path(tmp)/'validated'
                pair = json.loads((backup/'pair.json').read_text())
                assert {k: pair[k]['volume'] for k in VOLUMES} == VOLUMES
                if fault in (2, 3):
                    name = ('active-sqlite' if fault == 2 else 'shared')+'.tar.gz'
                    shutil.copyfile(backups[2-cut]/name, backup/name)
                elif fault == 4:
                    shutil.copyfile(backups[2-cut]/'pair.json', backup/'pair.json')
                elif fault in (5, 6):
                    # A self-consistent archive can already be broken at backup time.
                    files = Path(tmp)/'broken'
                    files.mkdir()
                    archive = backup/'shared.tar.gz'
                    subprocess.run(['tar', '-xzf', archive, '-C', files], check=True)
                    if fault == 5:
                        grant, = (files/'.workspace-access'/BLOBS[0]).iterdir()
                        grant.write_bytes(b'wrong')
                    else:
                        (files/BLOBS[0]).write_bytes(b'X'*len(CONTENT[0]))
                    subprocess.run(['tar', '-czf', archive, '-C', files, '.'], check=True)
                    sums = backup/'SHA256SUMS'
                    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
                    sums.write_text(sums.read_text().replace(pair['files']['sha256'], digest))
                    pair['files']['sha256'] = digest
                    (backup/'pair.json').write_text(json.dumps(pair))
                command = ['python3', '-B', work/'docker/restore.py', backup, target, '--server', tools/'server']
                result = subprocess.run(command, env=env, text=True, stdout=log, stderr=subprocess.PIPE)
                log.write(result.stderr)
                if fault not in (1, 7):
                    reason = {2:'archive mismatch: data', 3:'archive mismatch: files', 4:'invalid backup generation',
                              5:'wrong workspace grant', 6:'wrong contents'}[fault]
                    assert result.returncode == 1 and reason in result.stderr, result
                    assert not target.exists() and not list(Path(tmp).glob('.restore-*'))
                    rows.append([cut, fault, int(target.exists()), 0, 0, 0, int(journal.exists()), 0, 0])
                    continue
                assert result.returncode == 0, result
                assert snapshot(target, keys) == originals[cut-1]
                epoch = (target/'files/.nrc-restore-epoch').read_text()
                assert len(epoch) == 33 and epoch.endswith('\n')
                again = subprocess.run(command, env=env, text=True, stdout=log, stderr=subprocess.PIPE)
                assert again.returncode == 1 and 'already exists' in again.stderr
                prior = None
                for restart in range(2):
                    with running(tools, target, env, log):
                        with urllib.request.urlopen(f'http://{addr}/api/features', timeout=5) as response:
                            scope = response.headers['X-NRC-Recovery-Scope']
                        assert re.fullmatch('[0-9a-f]{64}', scope) and scope != hashlib.sha256(b'writer@example.com').hexdigest()
                        if not restart:
                            assert scope not in scopes
                            scopes.add(scope)
                            prior = scope
                        # Check where the CLI actually locked its journal using the
                        # independently observed browser header, including after restart.
                        identity = json.dumps([f'ws://{addr}/', WORKSPACE, f'http://{addr}', scope], separators=(',', ':'))
                        lock = journal.parent.parent/hashlib.sha256(identity.encode()).hexdigest()/'lock'
                        assert not lock.exists()
                        result = cli('recovery', 'retry', keys[1])
                        assert result.returncode and 'no pending operation in this recovery scope' in result.stderr, result
                        matched = int(lock.is_file())
                        assert matched, list(journal.parent.parent.glob('*/lock'))
                        lock.unlink()
                        assert journal.read_bytes() == saved and not (target/'posts').exists()
                        assert snapshot(target, keys) == originals[cut-1]
                        for blob, body in zip(BLOBS[:cut], CONTENT):
                            with urllib.request.urlopen(f'http://{addr}/files/{blob}', timeout=5) as response:
                                assert response.read() == body
                rows.append([cut, fault, int(target.exists()), int(scope == prior), matched, int(result.returncode != 0),
                             int(journal.exists()), len(snapshot(target, keys)), int((target/'posts').exists())])
    (output/'RestoreGate.json').write_text(json.dumps(rows))


def collect(work, output):
    tools = work.parent
    if not __debug__ or not tools.name.startswith('nrc-backup-restore-') or (work/'.git').exists():
        raise RuntimeError('requires a frozen campaign checkout and enabled assertions')
    (output/'BackupPublish.json').write_text(json.dumps([publication(i) for i in range(1,9)]))
    (output/'ignored-discovery.json').write_text(json.dumps([publication(2, mutant=True)]))
    (output/'clobber.json').write_text(json.dumps([publication(8, mutant=True)]))
    build(work)
    backend, port = ports()
    addr = f'127.0.0.1:{port}'
    home = tools/'home'
    config = home/'.config/nrc'
    config.mkdir(parents=True)
    (config/'config.yaml').write_text(f'server: ws://{addr}/\nworkspace_id: {WORKSPACE}\nproxy_url: http://{addr}\n')
    env = dict(HOME=str(home), PATH=os.environ['PATH'], NRC_PORT=str(backend), NRC_THREAD_COUNT='1',
               NRC_DISABLE_CPU_AFFINITY='1', NRC_LOG_LEVEL='error', NRC_JWT_SECRET=secrets.token_hex(32),
               LISTEN=addr, BACKEND=f'http://127.0.0.1:{backend}')
    keys = [secrets.token_hex(16) for _ in CONTENT]
    def cli(*args, stop=False):
        return subprocess.run([tools/'nrc', *args], cwd=home, env=dict(env, STOP_CONFIRMED=str(int(stop))),
                              capture_output=True, text=True, timeout=45)

    fixture = BackupTests()
    fixture.setUp()
    try:
        with (output/'processes.log').open('w') as log:
            live = tools/'live'
            live.mkdir()
            (live/'files').mkdir()
            backups, originals, histories = [], [], []
            source = home/'second.bin'
            for i, body in enumerate(CONTENT):
                path = source if i else home/'first.bin'
                path.write_bytes(body)
                with running(tools, live, env, log):
                    result = cli('file', 'upload', path, '--recoverable', '--operation-id', keys[i], stop=bool(i))
                    assert result.returncode == (73 if i else 0), result
                if not i:
                    (live/'files/.upload-123').write_bytes(b'incomplete')
                    subprocess.run([tools/'server', 'attachment-gc', '--attachments-dir', live/'files', '--apply'],
                                   cwd=live, env=env, stdout=log, stderr=subprocess.STDOUT, check=True)
                originals.append(snapshot(live, keys))
                assert set(originals[-1]) == set(range(i+1))
                for name, volume in VOLUMES.items():
                    mount = fixture.root/'volumes'/volume
                    if not i:
                        shutil.rmtree(mount)
                        mount.symlink_to(live/name)
                result = fixture.run_backup()
                assert result.returncode == 0, result
                backup, = set(fixture.backups.iterdir()) - set(backups)
                assert not backup.name.endswith('.partial')
                backups.append(backup)
            journal, = config.glob('recovery-v1/*/*.pending')
            saved = journal.read_bytes()
            check_staged(work, output, backups, originals, keys, journal, cli, addr, env, log)
            for cut, backup in enumerate(backups, 1):
                verify_pair(backup, backups[2-cut], log)
                for order in (1, 2, 3):
                    print('Restore', cut, order, flush=True)
                    journal.write_bytes(saved)
                    source.unlink(missing_ok=True)
                    with tempfile.TemporaryDirectory(dir=tools) as tmp:
                        target = Path(tmp)/'restored'
                        partial = restore(backup, target, order)
                        before = snapshot(target, keys)
                        assert before == originals[cut-1]
                        files = target/'files'
                        staged, = (files/'.upload-quarantine').iterdir()
                        assert staged.read_bytes() == b'incomplete'
                        active = {p.name for p in files.glob('att_*')}
                        assert active == set(BLOBS[:cut])
                        assert {p.name for p in (files/'.workspace-access').iterdir()} == active
                        for blob in active:
                            assert (files/blob).read_bytes() == CONTENT[BLOBS.index(blob)]
                            grant, = (files/'.workspace-access'/blob).iterdir()
                            assert grant.read_bytes() == WORKSPACE.encode()
                        with running(tools, target, env, log):
                            result = cli('recovery', 'retry', keys[1])
                            blocked = 0
                            if result.returncode:
                                for attempt in range(2):
                                    if attempt:
                                        source.write_bytes(CONTENT[1])
                                        result = cli('recovery', 'retry', keys[1])
                                    assert 'checking saved upload: 403 Forbidden' in result.stderr and result.returncode, result
                                    assert journal.read_bytes() == saved and snapshot(target, keys) == before
                                    assert not (target/'posts').exists()
                                    blocked += 1
                                # A missing grant is not a 404. Only an explicit, authorized upload
                                # can restore the original bytes before retrying this same operation.
                                subprocess.run(['curl', '-q', '-fsS', '--max-time', '10', '-F', f'file=@{source}',
                                                f'http://{addr}/upload?workspace={WORKSPACE}'],
                                               env=env, stdout=log, check=True)
                                result = cli('recovery', 'retry', keys[1])
                            assert result.returncode == 0, result
                            reply = json.loads(result.stdout)
                            assert reply['details']['operation_id'] == keys[1]
                            after = snapshot(target, keys)
                            assert after[1][0] == reply['id'] and all(after[k] == v for k,v in before.items())
                            downloaded = 0
                            for blob, body in zip(BLOBS, CONTENT):
                                with urllib.request.urlopen(f'http://{addr}/files/{blob}', timeout=5) as response:
                                    downloaded += response.read() == body
                        assert snapshot(target, keys) == after
                        posts = target/'posts'
                        histories.append([cut, order, *partial, len(before), len(active), blocked,
                                          posts.stat().st_size if posts.exists() else 0, int(reply['details']['replayed']),
                                          len(after), int(journal.exists()), downloaded])
            (output/'BackupRestore.json').write_text(json.dumps(histories))
    finally:
        fixture.doCleanups()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    with campaign_report(ROOT, 'backup-restore', parser.parse_args()) as (work, output, report):
        runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'], cwd=work, text=True).strip()
        subprocess.run(['python3', '-B', '-c', 'import sys, run_backup_model as m; m.collect(m.ROOT, m.Path(sys.argv[1]))',
                        output], cwd=work/'test', check=True)
        for family in ('BackupPublish', 'BackupRestore', 'RestoreGate'):
            report[family] = {}
            check(runner, work/'test/model_check/backup/spec', output, report[family], family)
        report['status'] = 'passed'
