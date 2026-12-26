"""Project committed monitor pages and the two neighboring transaction receipts."""
import json
from pathlib import Path
import sqlite3
import struct
import sys


def require(value, detail):
    if not value:
        raise ValueError(detail)


def snapshot(path, size, reply, *writers):
    db = sqlite3.connect(Path(path).as_uri()+'?mode=ro', uri=True)
    db.execute('BEGIN')
    rows = db.execute('SELECT id, freshness, failures, recoveries, sequence, has_value, incident_open '
                      'FROM monitor_instances ORDER BY id').fetchall()
    require(len(rows) == size, len(rows))
    stale = sum(row[1] == 3 for row in rows)
    for i, row in enumerate(rows, 1):
        state = (3, 0) if i <= stale else (1, 1)
        require(row == (i.to_bytes(8, 'big'), *state, 0, (1).to_bytes(8, 'big'), 1, 0), row)
    counts = [db.execute('SELECT count(*) FROM '+table).fetchone()[0]
              for table in ('tasks', 'assets', 'edges', 'operation_receipts')]
    if size == 1 and writers:
        ws, total, aged = writers
        total = int(total)
        require(counts == [total, 1, 0, total] and stale == int(aged), (counts, stale))
        tasks = db.execute('SELECT workspace,id,title,created_at FROM tasks ORDER BY id').fetchall()
        receipts = db.execute('SELECT workspace,principal,operation_id,opcode,result FROM operation_receipts ORDER BY operation_id').fetchall()
        for i, (row, receipt) in enumerate(zip(tasks, receipts, strict=True), 1):
            n = i if i < 96 else i+1
            require(row[:3] == (ws.encode(), i.to_bytes(8, 'big'), f'pressure-{n}'.encode()), row)
            user = f'writer{(n-1)%48}'.encode()
            result = struct.pack('>QQHH', i, row[3], i-1, len(user))+user
            require(receipt == (ws.encode(), b'u:'+user, bytes(14)+bytes([n, 201]), reply, result), receipt)
        return [stale, total]
    count = counts[2]
    require(count in (0, 2) and counts == [2*count, count+1, count, count], counts)
    for i, name in enumerate(writers, 1):
        ws = name.encode()
        def query(cols, table):
            return db.execute(f'SELECT {cols} FROM {table} WHERE workspace=? ORDER BY 1', (ws,)).fetchall()
        if count == 0:
            require(not query('id', 'history') and not query('high_water', 'history_sequences'), name)
            continue
        ids = (2*i-1, 2*i, i+1, i)
        a, b, note, edge = [n.to_bytes(8, 'big') for n in ids]
        require(query('id,title', 'tasks') == [(a, ws+b'/first'), (b, ws+b'/second')], name)
        require(query('id,payload', 'assets') == [(note, ws)], name)
        require(query('id,source_id,target_id', 'edges') == [(edge, b, note)], name)
        require(len(query('id', 'history')) == 4, name)
        receipt, = query('*', 'operation_receipts')
        require(receipt[1:3] == (b'u:writer', bytes([1])+bytes(14)+bytes([5+2*i])), receipt)
        result = struct.pack('>HBBIHH', reply, 1, 0, 100+i, 65535, 4)
        result += b''.join(struct.pack('>BBQ', op, 0, n) for op, n in zip([1, 1, 3, 5], ids))
        require(receipt[5] == result, receipt)
    tables = ('tasks', 'assets', 'edges', 'history', 'history_sequences', 'operation_receipts')
    durable = [db.execute(f'SELECT * FROM {table} WHERE workspace=? ORDER BY 2', (name.encode(),)).fetchall()
               for name in writers for table in tables] if count else []
    return dict(stale=stale, graphs=count, rows=repr(durable) if durable else '')


if __name__ == '__main__':
    path, size, reply, *writers = sys.argv[1:]
    print(json.dumps(snapshot(path, int(size), int(reply), *writers)))
