"""Read one consistent, independent view of the shared shard for the Go probe."""
import json
from pathlib import Path
import sqlite3
import struct
import sys


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def graph(db, workspace, request, reply):
    ws = workspace.encode()
    tables = ('tasks', 'assets', 'edges', 'history', 'history_sequences', 'operation_receipts')
    rows = [db.execute(f'SELECT * FROM {t} WHERE workspace=? ORDER BY 2', (ws,)).fetchall() for t in tables]
    if not any(rows):
        return dict(ID=0)
    require(list(map(len, rows)) == [2, 1, 1, 4, 1, 1], rows)
    tasks, (asset,), (edge,), history, (floor,), (receipt,) = rows
    rank = int.from_bytes(asset[1], 'big')
    stamp = asset[6]
    require(1 <= rank <= 3 and stamp > 0, asset)
    ids = [2*rank-1, 2*rank, rank, rank]
    first, second, note, link = [n.to_bytes(8, 'big') for n in ids]
    for task, tid, suffix in zip(tasks, [first, second], [b'/first', b'/second']):
        require(task[1:3] == (tid, ws+suffix) and task[9:12] == (b'writer', stamp, stamp), task)
    require(asset[2:5] == (5, 0, bytes(8)) and asset[5:10] == (b'writer', stamp, stamp, 0, len(ws))
            and json.loads(asset[10])['title'] == workspace and asset[11] == ws, asset)
    require(edge == (ws, link, 2, second, 1, note, 2, stamp, b'writer'), edge)
    require(int.from_bytes(floor[1], 'big') == 4, floor)
    for seq, (row, kind, entity) in enumerate(zip(history, [1, 1, 2, 3], ids), 1):
        event = json.loads(row[4])
        expected = dict(id=str(seq), entityType=('', 'task', 'asset', 'edge')[kind], entityId=str(entity),
                        actorId='writer', actorName='writer', action='created', timestamp=str(stamp))
        require(row[5] == b'', row)
        if kind == 3:
            expected.update(sourceType='task', sourceId=str(2*rank), targetType='asset', targetId=str(rank),
                            sourceLabel=workspace+'/second', targetLabel=workspace)
            require(row[6:10] == (1, second, 2, note), row)
        else:
            expected['entityLabel'] = workspace + ('/first', '/second', '')[seq-1]
        require(row[1:4] == (seq.to_bytes(8, 'big'), kind, entity.to_bytes(8, 'big'))
                and all(event[k] == v for k, v in expected.items()), row)
    require(receipt[1:3] == (b'u:writer', bytes([1])+bytes(14)+bytes([7])) and receipt[4] == request, receipt)
    # The original correlation stays in the receipt. Only the reply uses the retry correlation.
    result = receipt[5]
    expected = struct.pack('>HBB', reply, 1, 0) + result[4:8] + struct.pack('>HH', 65535, 4)
    expected += b''.join(struct.pack('>BBQ', op, 0, n) for op, n in zip([1, 1, 3, 5], ids))
    require(result == expected, receipt)
    return dict(ID=rank, Stamp=stamp, Rows=repr(rows), Original=int.from_bytes(result[4:8], 'big'))


if __name__ == '__main__':
    path, request, reply, *names = sys.argv[1:]
    db = sqlite3.connect(Path(path).as_uri()+'?mode=ro', uri=True)
    db.execute('BEGIN')
    graphs = [graph(db, name, int(request), int(reply)) for name in names]
    n = sum(g['ID'] != 0 for g in graphs)
    for domain, expected in [('task', 2*n), ('asset', n), ('edge', n)]:
        value, = db.execute('SELECT high_water FROM sequences WHERE domain=?', (domain,)).fetchone()
        require(int.from_bytes(value, 'big') == expected, (domain, value, expected))
    for table in ('tasks', 'assets', 'edges', 'history', 'history_sequences', 'operation_receipts'):
        require(not db.execute(f'SELECT 1 FROM {table} WHERE workspace NOT IN (?,?,?)',
                               [name.encode() for name in names]).fetchone(), table)
    print(json.dumps(graphs))
