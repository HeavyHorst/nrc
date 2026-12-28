"""Run the filtered Odin binary directly: the parent must distinguish SIGKILL from test failure."""
import fcntl
import hashlib
import json
import shutil
import signal
import sqlite3
import subprocess
import tempfile
from pathlib import Path

from run_mutation_audit import mutate


def instrument_crash(db, model):
    subprocess.run(['cc', '-std=c11', '-Wall', '-Werror', '-fPIC', '-c', model/'harness/crash.c',
                    '-o', db/'crash.o'], check=True)
    shutil.copyfile(model/'harness/crash.odin', db/'crash_test.odin')
    path = db/'executor_linux.odin'
    source = path.read_text()
    for anchor, before, after in [
        ('if rc == sql.OK do rc = commit(store, first.request.shard, count)',
         '''assert(count == 1 && rc == sql.OK && first.result.status == sql.OK)
         assert(sql.get_autocommit(store.db) == 0)
         crash_event(first.result.replayed ? 7 : 0, i64(first.request.task.id))''',
         'crash_commit(rc, i64(first.request.task.id), sql.get_autocommit(store.db))'),
        ('pushed := spsc.try_push(port.completions, completed); assert(pushed)', '',
         '''crash_event(4, i64(completed.result.task.id))
         sync.atomic_store(&crash_published, true)'''),
    ]:
        source = mutate(source, dict(name='crash', old=anchor, new=f'{before}\n{anchor}\n{after}'))
    path.write_text(source)


def inspect_db(path):
    db = sqlite3.connect(path.as_uri()+'?mode=rw', uri=True)
    try:
        if db.execute('PRAGMA integrity_check').fetchall() != [('ok',)] or db.execute('PRAGMA foreign_key_check').fetchall():
            raise RuntimeError('Inconsistent recovered database')
        tasks = db.execute('SELECT workspace,id,title,order_index FROM tasks ORDER BY id').fetchall()
        history = db.execute('SELECT workspace,id,entity_kind,entity_id FROM history ORDER BY id').fetchall()
        receipts = db.execute('SELECT workspace,principal,operation_id,result,opcode FROM operation_receipts').fetchall()
        for receipt in receipts:
            result = receipt[3]
            if receipt[:3] != (b'w', b'u:subject-1', (71).to_bytes(16, 'big')) or receipt[4] != 20 or result[:8] != (1).to_bytes(8, 'big'):
                raise RuntimeError(f'Unexpected operation receipt: {receipt}')
            metadata = int.from_bytes(result[8:16], 'big'), int.from_bytes(result[16:18], 'big')
            if metadata != db.execute('SELECT created_at,order_index FROM tasks WHERE id=?', (result[:8],)).fetchone():
                raise RuntimeError('Receipt differs from the committed task')
        for i, task in enumerate(tasks, 1):
            if task != (b'w', i.to_bytes(8, 'big'), b'crash', i-1):
                raise RuntimeError(f'Unexpected task: {task}')
        for i, event in enumerate(history, 1):
            key = i.to_bytes(8, 'big')
            if event != (b'w', key, 1, key):
                raise RuntimeError(f'Unexpected history link: {event}')
        task_floor, = db.execute("SELECT high_water FROM sequences WHERE domain='task'").fetchone()
        history_floor = db.execute("SELECT high_water FROM history_sequences WHERE workspace=x'77'").fetchone()
        return dict(value=len(tasks), receipts=len(receipts), history=len(history), floor=int.from_bytes(task_floor, 'big'),
                    history_floor=int.from_bytes(history_floor[0], 'big') if history_floor else 0)
    finally:
        db.close()


def capture(work, env, folder, modes):
    binary = work/'crash-test'
    subprocess.run([env.get('ODIN_BIN', 'odin'), 'build', 'workspace_db', '-build-mode:test',
                    '-define:ODIN_TEST_NAMES=workspace_db.test_crash_recovery', '-define:HEGEL_REQUIRED=true',
                    '-define:ODIN_TEST_TRACK_MEMORY=true', '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true',
                    f'-out:{binary}'], cwd=work, env=env, check=True, timeout=300)
    for mode in modes:
        with tempfile.TemporaryDirectory(dir=work) as tmp:
            capture_one(binary, env, folder, mode, Path(tmp))


def child_samples(text, generation):
    body, separator, exit_line = text.rpartition('\nreturncode=')
    expected = -signal.SIGKILL if generation == 1 else 0
    if not separator or 'returncode=' in body or exit_line != f'{expected}\n':
        raise ValueError(f'Unexpected child exit in generation {generation}')
    ops = ('stage', 'header', 'sync', 'commit', 'publish', 'receive', 'reopen', 'replay')
    samples = []
    for line in body.splitlines():
        if not line.startswith('NRC_CRASH'):
            continue
        prefix, point, value, *sample = line.split()
        if prefix != 'NRC_CRASH' or len(point) != 1 or point not in '01234567':
            raise ValueError(f'Invalid crash point: {line}')
        op = ops[int(point)]
        width = {'commit': 2, 'receive': 1, 'reopen': 3}.get(op, 0)
        if len(sample) != width or (width and sample[-1] not in ('0', '1')):
            raise ValueError(f'Invalid crash sample: {line}')
        samples.append((op, int(value), *map(int, sample)))
    if not samples or samples[0][0] != ('stage' if generation == 1 else 'reopen'):
        raise ValueError(f'Missing initial crash sample in generation {generation}')
    return samples, int(exit_line)


def wal_class(wal):
    size = wal['bytes']
    if type(size) is not int:
        raise ValueError('Invalid WAL size')
    if size in (0, 56):
        return int(size == 56)
    page = wal['page']
    if (size < 56 or type(page) is not int or page <= 0 or (size-32) % (24+page)
            or type(wal['commit']) is not int or wal['commit'] <= 0):
        raise ValueError('Unexpected WAL frame length or missing commit marker')
    return 2


def reconstruct(folder, mode):
    """Read only original observations, never a lane or a TLC projection."""
    events = []
    digests = {}

    def read(suffix):
        path = folder/f'{mode}-{suffix}'
        data = path.read_bytes()
        digests[path.name] = hashlib.sha256(data).hexdigest()
        return data.decode()

    def record(owner, op, job, value, history=0, floor=0, history_floor=0, receipts=0, queue_empty=False,
               returned=0, autocommit=False, retry=False, marker=0, unlocked=False):
        events.append((owner, dict(op=op, job=job, value=value, receipts=receipts, history=history, floor=floor,
                                   returned=returned, autocommit=autocommit, retry=retry, marker=marker, unlocked=unlocked,
                                   history_floor=history_floor, queue_empty=queue_empty, start=len(events), stop=len(events))))

    def snapshot(data):
        if (not isinstance(data, dict) or set(data) != {'value', 'floor', 'history', 'history_floor', 'receipts'}
                or any(type(n) is not int or n < 0 for n in data.values())):
            raise ValueError(f'{mode}: invalid SQLite snapshot')
        return data

    parent = json.loads(read('parent.json'))
    if type(parent['unlocked']) is not bool:
        raise ValueError(f'{mode}: invalid lock observation')
    for generation in (1, 2):
        samples, code = child_samples(read(f'{generation}.log'), generation)
        for op, value, *sample in samples:
            if op == 'sync':
                record(0, op, generation, marker=value, **snapshot(json.loads(read(f'{generation}-sync.json'))))
            elif op == 'commit':
                returned, auto = sample
                record(0, op, generation, value, returned=returned, autocommit=bool(auto))
            elif op == 'reopen':
                history, receipts, retry = sample
                record(2, op, generation, value, history=history, receipts=receipts, retry=bool(retry))
            elif op == 'receive':
                record(2, op, generation, value, queue_empty=bool(sample[0]))
            else:
                record(0, op, generation, value)
        if generation == 1:
            record(1, 'kill', 1, -code, unlocked=parent['unlocked'])
            record(1, 'wal', 1, wal_class(json.loads(read('wal.json'))))
            record(1, 'recover', 1, **snapshot(parent['recover']))
    record(1, 'check', 2, **snapshot(parent['check']))
    lanes = [''.join(json.dumps(e)+'\n' for t, e in events if t == lane) for lane in range(3)]
    return lanes, digests


def audit(folder, mode):
    try:
        lanes, digests = reconstruct(folder, mode)
        if json.loads((folder/f'{mode}-originals.json').read_text()) != digests:
            raise ValueError(f'{mode}: changed crash observations')
        for lane, expected in enumerate(lanes):
            if (folder/f'{mode}-{lane}.ndjson').read_bytes() != expected.encode():
                raise ValueError(f'{mode}: crash lane {lane} differs from original observations')
    except (OSError, KeyError, TypeError) as exc:
        raise ValueError(f'{mode}: missing or invalid crash evidence: {exc}') from exc


def capture_one(binary, env, folder, mode, cwd):
    def run(cut, generation):
        child_env = dict(env, NRC_CRASH_CUT=str(cut), NRC_CRASH_LEGACY=str(int(mode == 6)))
        proc = subprocess.run([binary], cwd=cwd, env=child_env, capture_output=True, text=True, timeout=60)
        text = proc.stdout+proc.stderr+f'\nreturncode={proc.returncode}\n'
        (folder/f'{mode}-{generation}.log').write_text(text)
        samples, _ = child_samples(text, generation)
        if any(s[0] == 'sync' for s in samples):
            (folder/f'{mode}-{generation}-sync.json').write_text(json.dumps(inspect_db(cwd/'sync.db')))
        return samples

    first = run({6: 3, 7: 5}.get(mode, mode), 1)
    db = cwd/'workspace.db'
    # Test all SQLite POSIX lock ranges before opening the original database.
    with db.open('r+b') as main, (cwd/'workspace.db-shm').open('r+b') as shm:
        try:
            for stream in (main, shm):
                fcntl.lockf(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
            unlocked = True
        except BlockingIOError:
            unlocked = False
    wal = cwd/'workspace.db-wal'
    size = wal.stat().st_size if wal.exists() else 0
    sample = dict(bytes=size)
    if size > 56:
        with wal.open('rb') as stream:
            header = stream.read(32)
            page = int.from_bytes(header[8:12], 'big')
            if page > size-56:
                raise ValueError('Unexpected WAL page size')
            stream.seek(size-page-20)
            sample.update(page=page, commit=int.from_bytes(stream.read(4), 'big'))
    wal_class(sample)
    (folder/f'{mode}-wal.json').write_text(json.dumps(sample))
    copy = cwd/'copy.db'
    shutil.copyfile(db, copy)
    if size:
        shutil.copyfile(wal, cwd/'copy.db-wal')
    recovered = inspect_db(copy)
    received = any(s[0] == 'receive' for s in first)
    run(-2 if received and mode != 7 else -1, 2)
    parent = dict(unlocked=unlocked, recover=recovered, check=inspect_db(db))
    (folder/f'{mode}-parent.json').write_text(json.dumps(parent))
    lanes, digests = reconstruct(folder, mode)
    (folder/f'{mode}-originals.json').write_text(json.dumps(digests))
    for lane, text in enumerate(lanes):
        (folder/f'{mode}-{lane}.ndjson').write_text(text)
