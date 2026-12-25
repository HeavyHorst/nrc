"""Stage an NRC database and attachment pair in a new directory. Never start services."""
import argparse
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import sqlite3
import subprocess
import tarfile
import tempfile


def validate_references(data, files):
    # The server's offline scan already checked the layout checksum, schema,
    # SQLite integrity and retained message logs. Only inspect its active generation.
    generation = int.from_bytes((data/'storage-layout.manifest').read_bytes()[8:16], 'big')
    root = data/f'sharded-{generation:020d}'
    checked = {}
    for shard in range(256):
        path = root/f'shard_{shard:03d}'/'workspace.sqlite3'
        with closing(sqlite3.connect(path.as_uri()+'?mode=ro', uri=True)) as db:
            for workspace, raw, size in db.execute('''
                SELECT workspace, file_id, size FROM task_attachments UNION ALL
                SELECT workspace, file_id, size FROM asset_attachments UNION ALL
                SELECT workspace, file_id, size FROM customer_project_files'''):
                blob = raw.decode('ascii')
                if not re.fullmatch(r'att_[0-9a-f]{32}', blob):
                    raise ValueError('invalid attachment ID')
                if blob not in checked:
                    with (files/blob).open('rb') as stream:
                        if hashlib.file_digest(stream, 'sha256').hexdigest()[:32] != blob[4:]:
                            raise ValueError(f'wrong contents: {blob}')
                        checked[blob] = os.fstat(stream.fileno()).st_size
                if checked[blob] != (size if isinstance(size, int) else int.from_bytes(size, 'big')):
                    raise ValueError(f'wrong size: {blob}')
                grant = files/'.workspace-access'/blob/hashlib.sha256(workspace).hexdigest()
                if grant.read_bytes() != workspace:
                    raise ValueError(f'wrong workspace grant: {blob}')


def restore(backup, target, server):
    if target.exists() or target.is_symlink():
        raise ValueError('restore destination already exists')
    pair = json.loads((backup/'pair.json').read_text())
    if (pair['version'] != 1 or not re.fullmatch(r'20[0-9]{6}T[0-9]{6}Z', backup.name)
            or pair['timestamp'] != backup.name or pair['data']['volume'] == pair['files']['volume']):
        raise ValueError('invalid backup generation or roles')
    manifest = (backup/'manifest.txt').read_text().splitlines()
    if [line for line in manifest if line.startswith('timestamp=')] != ['timestamp='+backup.name]:
        raise ValueError('wrong manifest generation')
    sums = (backup/'SHA256SUMS').read_text().splitlines()
    with tempfile.TemporaryDirectory(dir=target.parent, prefix='.restore-') as scratch:
        stage = Path(scratch)/'pair'
        stage.mkdir(mode=0o700)
        for role in ('data', 'files'):
            volume = pair[role]['volume']
            if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]*', volume):
                raise ValueError('invalid volume name')
            name = volume+'.tar.gz'
            with (backup/name).open('rb') as stream:
                digest = hashlib.file_digest(stream, 'sha256').hexdigest()
                if digest != pair[role]['sha256'] or [s for s in sums if s.endswith('  ./'+name)] != [digest+'  ./'+name]:
                    raise ValueError(f'archive mismatch: {role}')
                stream.seek(0)
                (stage/role).mkdir()
                with tarfile.open(fileobj=stream, mode='r:gz') as archive:
                    for member in archive:
                        if not (member.isdir() or member.isfile()):
                            raise ValueError(f'unexpected archive entry: {member.name}')
                        archive.extract(member, stage/role, filter='data')
        subprocess.run([server, 'attachment-gc', '--attachments-dir', stage/'files'], cwd=stage, check=True)
        validate_references(stage/'data', stage/'files')
        # Every restoration, even a second restore of the same snapshot, has a
        # distinct recovery scope. Keep it stable across ordinary proxy restarts.
        (stage/'files/.nrc-restore-epoch').write_text(secrets.token_hex(16)+'\n')
        subprocess.run(['mv', '-nT', '--', stage, target], check=True)
        if stage.exists():
            raise ValueError('restore destination appeared during validation')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('backup', type=Path)
    parser.add_argument('target', type=Path)
    parser.add_argument('--server', type=Path, required=True, help='matching NRC server binary')
    args = parser.parse_args()
    try:
        restore(args.backup.absolute(), args.target.absolute(), args.server.resolve(strict=True))
    except (OSError, ValueError, KeyError, TypeError, sqlite3.Error, tarfile.TarError, subprocess.CalledProcessError) as error:
        parser.exit(1, f'Restore refused: {error}\n')
    print(f'Validated pair staged at {args.target}. Services remain stopped.')
