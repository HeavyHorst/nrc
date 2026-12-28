"""Run the filtered Odin binary directly: the parent must distinguish SIGKILL from test failure."""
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
         'crash_event(3, i64(rc))'),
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


def capture_one(binary, env, folder, mode, cwd):
    events = []

    def record(owner, op, job, value, history=0, floor=0, history_floor=0, receipts=0, queue_empty=False):
        events.append((owner, dict(op=op, job=job, value=value, receipts=receipts, history=history, floor=floor,
                                   history_floor=history_floor, queue_empty=queue_empty, start=len(events), stop=len(events))))

    def run(cut, generation):
        proc = subprocess.run([binary], cwd=cwd, env=dict(env, NRC_CRASH_CUT=str(cut), NRC_CRASH_LEGACY=str(int(mode == 6))),
                              capture_output=True, text=True, timeout=60)
        raw = folder/f'{mode}-{generation}.log'
        raw.write_text(proc.stdout+proc.stderr+f'\nreturncode={proc.returncode}\n')
        if proc.returncode != (-signal.SIGKILL if generation == 1 else 0):
            raise RuntimeError(f'Unexpected child exit: {raw}')
        for line in proc.stderr.splitlines():
            if line.startswith('NRC_CRASH '):
                _, point, value, *sample = line.split()
                op = ['stage', 'header', 'sync', 'commit', 'publish', 'receive', 'reopen', 'replay'][int(point)]
                if sample not in ([['0'], ['1']] if op == 'receive' else [[]]):
                    raise ValueError(f'Invalid crash queue sample: {line}')
                record(2 if op in ('receive', 'reopen') else 0, op, generation, int(value), queue_empty=sample == ['1'])
        return proc.returncode

    code = run({6: 3, 7: 5}.get(mode, mode), 1)
    record(1, 'kill', 1, -code)
    db = cwd/'workspace.db'
    wal = cwd/'workspace.db-wal'
    size = wal.stat().st_size if wal.exists() else 0
    (folder/f'{mode}-wal.json').write_text(json.dumps(dict(bytes=size)))
    if size > 56:
        with wal.open('rb') as stream:
            header = stream.read(32)
            page = int.from_bytes(header[8:12], 'big')
            if not page or (size-32) % (24+page):
                raise RuntimeError('Unexpected WAL frame length')
            stream.seek(size-page-20)
            if not int.from_bytes(stream.read(4), 'big'):
                raise RuntimeError('No commit marker on final WAL frame')
    elif size not in (0, 56):
        raise RuntimeError('Unexpected partial WAL')
    record(1, 'wal', 1, 2 if size > 56 else int(size == 56))
    copy = cwd/'copy.db'
    shutil.copyfile(db, copy)
    if size:
        shutil.copyfile(wal, cwd/'copy.db-wal')
    record(1, 'recover', 1, **inspect_db(copy))
    received = any(e['op'] == 'receive' for _, e in events)
    run(-2 if received and mode != 7 else -1, 2)
    record(1, 'check', 2, **inspect_db(db))
    for lane in range(3):
        (folder/f'{mode}-{lane}.ndjson').write_text(''.join(json.dumps(e)+'\n' for t, e in events if t == lane))
