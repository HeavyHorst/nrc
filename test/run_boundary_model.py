"""Disconnect an asset writer around the real SQLite group commit."""
import argparse
from contextlib import chdir, closing
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile

from browser_fixture import local_server
from campaign_report import campaign_report
from model_hunts import bfs
from run_browser_recovery import CFG, ROOT, vector
from run_mutation_audit import mutate


def snapshot(tmp, workspace):
    key = workspace.encode()
    for path in Path(tmp).rglob('workspace.sqlite3'):
        with closing(sqlite3.connect(path.as_uri()+'?mode=ro', uri=True)) as db:
            db.execute('BEGIN')
            assets = db.execute('SELECT id,preview,payload,payload_encoding,payload_raw_len FROM assets WHERE workspace=?', (key,)).fetchall()
            if not assets:
                continue
            (asset, value, payload, encoding, size), = assets
            receipts = db.execute('SELECT operation_id,result FROM operation_receipts WHERE workspace=? AND opcode=31', (key,))
            history = db.execute('SELECT body FROM history WHERE workspace=? ORDER BY id', (key,))
            return dict(id=int.from_bytes(asset,'big'), value=int(value),
                        payload=payload.hex(), encoding=encoding, size=size,
                        receipts=sorted([op.hex(),int.from_bytes(result,'big')] for op,result in receipts),
                        history=[[h['action'],h['actorName'],int(h['entityId'])] for body, in history
                                 for h in [json.loads(body)] if h['entityType']=='asset'])
    raise ValueError(workspace)


def instrument(tmp):
    def insert(file, anchor, replacement):
        path = Path(file+'.odin')
        source = path.read_text()
        if 'import "core:fmt"' not in source:
            source = source.replace('import ', 'import "core:fmt"\nimport ', 1)
        path.write_text(mutate(source, dict(name=file, old=anchor, new=replacement)))

    read = 'a, found, rc := sqlite_read_asset(store, request.workspace, request.actor, req.asset_id, true)'
    insert('sqlite_record_reads', read, read+'''
        if found && rc == sql.OK && request.actor == "writer1" {
            fmt.eprintln("sample", request.workspace, req.correlation_id, a.asset_id, string(a.preview))
        }''')
    commit = 'if rc == sql.OK do rc = commit(store, first.request.shard, count)'
    insert('workspace_db/executor_linux', commit, f'''
        gate := proc(first: ^Completion, phase: string, count: int, rc: c.int, store: ^Store) {{
            r := &first.request
            target := [16]byte{{0=42}}
            if r.opcode != .C_UpdateAsset || r.operation_id != target || !strings.has_prefix(r.workspace,phase) do return
            buf: [512]byte
            release := fmt.bprintf(buf[:], "{tmp}/%s.release", r.workspace)
            if os.exists(release) do return
            assert(count == 1 && rc == sql.OK && first.result.status == sql.OK)
            assert((sql.get_autocommit(store.db) == 0) == (phase == "inside"))
            fmt.eprintln("gate", r.workspace)
            for _ in 0 ..< 10000 {{
                if os.exists(release) {{
                    fmt.eprintln("released", r.workspace)
                    return
                }}
                time.sleep(time.Millisecond)
            }}
            panic("gate timeout")
        }}
        gate(first, "inside", count, rc, store)
        {commit}
        gate(first, "after", count, rc, store)''')
    detach = 'connection_detach_socket(c)\n\tnet.shutdown(c.sock, net.Shutdown_Manner.Both)'
    insert('connection', detach, detach+'\n\tif c.verified_username == "writer1" do fmt.eprintln("detached", c.workspace_id)')
    callback = 'pending.callback(c, pending.correlation, job)'
    insert('worker_db', callback, '''if job.request.opcode == .C_UpdateAsset {
        fmt.eprintln("callback", job.request.workspace, pending.correlation, c == nil)
    }
    '''+callback)
    publish = 'if send_shared_to_subscriber_entries(conv, net.TCP_Socket(-1), shared, excluded, frame.private_owner) < 0 {'
    insert('sqlite_task_commands', publish, '''if job.request.opcode == .C_UpdateAsset {
        fmt.eprintln("publish", job.request.workspace, correlation)
    }
    '''+publish)


CUTS = ('lost', 'inside', 'after', 'normal')
ORDERS = ('early', 'late', 'race')


def observations(row, mutant=False):
    workspace, asset = row['workspace'], row['id']
    cut, order = row['cut'], row['order']
    normal = cut == 'normal'
    a, b = row['a'], row['b']
    def require(ok, field):
        if not ok:
            raise ValueError(f'{workspace}: {field}')

    packets = []
    refused = False
    for entry in row['sent']:
        if isinstance(entry,dict):
            require(not refused and packets and entry['cid'] == int.from_bytes(packets[-1][-4:],'big') and
                    entry['code'] in ('db_connection_overloaded','db_worker_overloaded'), 'admission')
            refused = True
        elif refused:
            require(bytes.fromhex(entry) == packets[-1], 'admission retry changed')
            refused = False
        else:
            packets.append(bytes.fromhex(entry))
    require(not refused, 'missing admission retry')
    original, retry, conflict = packets
    keys = [42,44 if mutant else 42,42]
    for packet, key, cid in zip((original,retry,conflict),keys,(7101,7102,7103),strict=True):
        require(packet[:20] == bytes([0,81,key])+bytes(15)+bytes([0,31]) and
                int.from_bytes(packet[28:36],'big') == asset and int.from_bytes(packet[-4:],'big') == cid, 'envelope')
    require(original[18:-4] == retry[18:-4] != conflict[18:-4], 'payload')
    prefix = {'lost':['detached'], 'normal':['callback 7101 false','publish 7101']}.get(cut,
              ['gate','detached','released','callback 7101 true','publish 7101'])
    samples = [line.split() for line in row['log'] if line.startswith('sample ')]
    log = [line.replace(' '+workspace,'') for line in row['log'] if not line.startswith('sample ')]
    edit = ['callback 7201 false','publish 7201']
    attempt = ['callback 7102 false']+(['publish 7102'] if cut=='lost' or mutant else [])
    early = log[len(prefix):][:2] == edit
    require(log == prefix+(edit+attempt if early else attempt+edit)+['callback 7103 false'], 'worker order')
    require(order == 'race' or early == (order == 'early'), 'forced order')

    def db(state, final=False, peer_only=False):
        require(state['encoding'] in (0,1) and state['size'] == 6 and state['body'] == f"body-{state['value']}", 'stored body')
        created, *updates = state['history']
        require(state['id'] == asset and created == ['created','writer1',asset], 'seed')
        history = [{'writer1':2,'writer2':3}[actor] for action,actor,id_ in updates
                   if action == 'updated' and id_ == asset]
        require(len(history) == len(updates), 'history')
        receipts = state['receipts']
        expected = [[(bytes([key])+bytes(15)).hex(),asset] for key in
                    ([42,43,44] if mutant else [42,43])]
        if peer_only:
            require(receipts in (expected[1:2],expected[:2]) and history in ([3],[2,3]), 'peer receipt')
        elif final:
            require(receipts == expected, 'receipts')
        else:
            require(receipts in ([],expected[:1]), 'receipts')
            require(history in ([],[2]), 'first update')
        return [state['value'],len(receipts)-int(final or peer_only),len(history)],history

    first, reply, rejected = a['replies']
    require(first == ([7101,1,asset,2] if normal else
            [7101,0,'Connection closed before the server acknowledged the request']), 'first callback')
    initial = [[141,7101,asset,2]] if normal else []
    value = 1+int(normal)
    require(row['first'] == dict(frames=initial,replies=[first],value=value,body=f'body-{value}'), 'cut')
    require(row['atCut'] == dict(frames=[[141,0,asset,2]] if normal else [],replies=[],value=value,body=f'body-{value}'), 'publication')
    require(reply[:3] == [7102,reply[1],asset] and reply[1] in (1,2), 'retry callback')
    require(rejected == [7103,0,'Operation ID already used with different data'], 'conflict')
    require(b['replies'] == [[7201,1,asset,3]], 'peer callback')
    ack = [[186,7102,asset,31]] if reply[1] == 2 else [[141,7102,asset,2]]
    peer = [] if order == 'early' and not normal else [[141,0,asset,3]]
    frames = a['frames']
    require([f for f in frames if f[0]!=143] == initial+(peer+ack if early else ack+peer), 'writer frames')
    reads = [f for f in frames if f[0]==143]
    require(len(reads) == int(reply[1]==2), 'replay reads')
    broadcasts = [f[3] for f in b['frames']]
    require(b['frames'] == [[141,7201 if v==3 else 0,asset,v] for v in broadcasts], 'peer frames')
    final, history = db(row['db'],True)
    require(a['value'] == b['value'] == final[0], 'convergence')
    require(a['body'] == b['body'] == row['db']['body'], 'cached body')
    events = [[1,CUTS.index(cut)+1,first[1],*db(row['boundary'])[0]], [2,*db(row['published'])[0]]]
    if early:
        events.append([3])
    events.append([4,reply[1]])
    if order == 'early':
        points = row['checkpoints']
        completed = points['complete']
        edited = points['peer']
        retried = points['retry']
        require(completed['frames'] == b['frames'][:int(cut!='lost')] and not completed['replies'], 'complete audience')
        require(edited['b']['frames'] == completed['frames']+[[141,7201,asset,3]] and
                edited['b']['replies'] == b['replies'], 'peer audience')
        require(retried == dict(db=row['db'],a=dict(a,replies=[first,reply]),b=b), 'conflict changed state')
        for point, state in [(completed,row['published']), (edited['b'],edited['db'])]:
            require((point['value'],point['body']) == (state['value'],state['body']), 'peer cache')
        events[1].extend(f[3] for f in completed['frames'])
        snap, edits = db(edited['db'],peer_only=True)
        events[2].extend([*snap,*edits,*(f[3] for f in edited['b']['frames'])])
        # Only a fresh retry finishes without a separate reader snapshot.
        if reply[1] == 1:
            events[3].extend([*final,*history,*broadcasts])
    if reads:
        read, = reads
        require(read[1] == row['readId'] and read[2] == asset and frames.index(read)>frames.index(ack[0]), 'refresh')
        between = not early and frames.index(peer[0]) < frames.index(read)
        if order in ('middle','stale'):
            require(between and read[3] == (2 if order=='stale' else 3), 'forced refresh')
            sample, = [s for s in samples if s[2] == str(row['readId'])]
            require(sample == ['sample',workspace,str(read[1]),str(asset),str(read[3])], 'SQLite sample')
            position = row['log'].index(' '.join(sample))
            require(position > row['log'].index(f'callback {workspace} 7102 false') and
                    (position < row['log'].index(f'callback {workspace} 7201 false')) == (order == 'stale'), 'sample order')
            if order == 'stale':
                events.append([7,int(sample[4])])
        if between:
            require(order != 'late', 'peer before forced read')
            events.append([3])
        if order == 'middle':
            events.append([7,int(sample[4])])
        events.append([5,read[3],reply[3]])
    if not any(event[0] == 3 for event in events):
        events.append([3])
    return events+[[6,int(rejected[1]==0)], [*final,reply[3],len(broadcasts),*history,*broadcasts]]


def controls(logs):
    for name,case,step,col,value in [('lost',0,1,1,2),('staged',3,0,4,1),('receipt',6,0,4,0),('ack',7,0,2,1),
                                     ('retry',6,3,1,1),('refresh',6,4,1,2),('broadcast',4,-1,-1,2),
                                     ('conflict',9,-2,1,0),('merge',13,5,2,2),('peer_receipt',6,2,2,0),
                                     ('sample',13,3,1,3),('late_sample',12,4,1,2),
                                     ('fresh_history',0,3,5,2),('complete_audience',6,1,4,3)]:
        wrong = [v.copy() for v in logs[case]]
        wrong[step][col] = value
        if name == 'lost':
            wrong[step] = [2,2,1,1]
        yield name, wrong


def check(runner, spec, output, report):
    rows = json.loads((output/'baseline.json').read_text())
    schedules = [(c,o) for c in CUTS for o in ORDERS]+[('after','middle'),('after','stale')]
    if [(r['cut'],r['order']) for r in rows] != schedules:
        raise ValueError('missing boundary schedule')
    logs = list(map(observations,rows))
    trace = spec/'BoundaryTrace.tla'

    def replay(name, cases, reject=False):
        data = ',\n'.join('<<'+','.join(map(vector,log))+'>>' for log in cases)
        trace.write_text(rf'''---- MODULE BoundaryTrace ----
EXTENDS Boundary
VARIABLE i,j
Log == <<{data}>>
Start == Init /\ i=1 /\ j=1
Match == Done /\ j=Len(Log[i]) /\ Final=Log[i][j]
Measured == CASE s.event=2 -> Observation \o s.broadcasts
              [] s.event=3 \/ s.event=4 -> Observation \o Snapshot \o s.history \o s.broadcasts
              [] OTHER -> Observation
Step == \/ Action /\ UNCHANGED i /\ j<Len(Log[i]) /\ (Log[i][j]=Observation' \/ Log[i][j]=Measured') /\ j'=j+1
        \/ Sample /\ UNCHANGED i /\ j<Len(Log[i])
           /\ IF Log[i][j][1]=7 THEN Log[i][j] = <<7,s'.raw>> /\ j'=j+1 ELSE j'=j
        \/ Match /\ i<Len(Log) /\ s'=Initial /\ i'=i+1 /\ j'=1
        \/ UNCHANGED <<s,i,j>>
Missing == ~(i=Len(Log) /\ Match)
====
''')
        (output/(name+'.tla')).write_text(trace.read_text())
        return bfs(runner,trace,'INIT Start\nNEXT Step\nINVARIANT Missing\n',output,name,None if reject else 'Missing')

    report['histories'] = len(logs)
    report['orders'] = [''.join(str(step[0]) for step in log[2:-2]) for log in logs]
    report['replay'] = replay('boundary',logs)
    bad, = json.loads((output/'mutant.json').read_text())
    wrong = observations(bad,True)
    if wrong[:3] != logs[6][:3] or wrong[-1] != [2,2,3,2,3,2,3,2,2,3,2]:
        raise ValueError('changed retry ID did not reproduce duplicate write')
    report['client_mutant'] = replay('different_key',[wrong],True)
    stale = rows[6]
    try:
        observations(dict(stale,db=dict(stale['db'],body='body-2')))
    except ValueError as error:
        if not str(error).endswith(': stored body'):
            raise
        report['body_only'] = 'rejected'
    else:
        raise ValueError('stale body accepted')
    report['negative'] = {}
    for name, wrong in controls(logs):
        report['negative'][name] = replay(name,[wrong],True)
    model = spec/'Boundary.tla'
    report['search'] = bfs(runner,model,CFG+'INVARIANTS Atomic Once Audience Preserve Rejected Detached Latest Merged\n',output,'search')
    for inv in ('NoStaged','NoLate','NoFresh','NoStale'):
        report[inv] = bfs(runner,model,CFG+f'INVARIANT {inv}\n',output,inv,inv)
    source = model.read_text()
    report['mutants'] = {}
    for inv,old,new in [('Once','hit == s.receipt>0','hit == FALSE'), ('Audience','ELSE Publish(v)','ELSE v'),
                        ('Atomic','!.receipt=@+1','!.receipt=@'), ('Detached','IF c=4','IF c>=3'),
                        ('Latest','!.db=2, !.receipt','!.db=@, !.receipt'),
                        ('Merged','IF s.peer THEN 3 ELSE s.raw','s.raw'),
                        ('Preserve','IF hit THEN s ELSE','IF hit THEN [s EXCEPT !.db=2] ELSE'),
                        ('Rejected','!.conflict=IF s.receipt>0 THEN 1 ELSE 0','!.conflict=0')]:
        model.write_text(mutate(source,dict(name=inv,old=old,new=new)))
        report['mutants'][inv] = bfs(runner,model,CFG+f'INVARIANT {inv}\n',output,inv,inv)
    model.write_text(source)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output',type=Path,required=True)
    with campaign_report(ROOT,'boundary',parser.parse_args()) as (work,output,report), chdir(work):
        suite = work / 'test/model_check/multi_client'
        runner = subprocess.check_output(['bash','test/fetch_specular_lite.sh'],text=True).strip()
        (work/'node_modules').symlink_to(ROOT/'node_modules',target_is_directory=True)
        with tempfile.TemporaryDirectory() as tmp:
            instrument(tmp)
            log = output/'fixture.log'
            with local_server(tmp,log) as (_,env):
                for name in ('baseline','mutant'):
                    if name == 'mutant':
                        path = work/'client/db-retry.js'
                        anchor = 'return window.NRCFrames.encodeOperation(packet, id, revision);'
                        path.write_text(mutate(path.read_text(),dict(name=name,old=anchor,new='''
                            if (new DataView(packet).getUint32(packet.byteLength-4) === 7102) id[0] = 44;
                            '''+anchor)))
                        env['NRC_MUTANT'] = name
                    env.update(NRC_BROWSER_TRACE=str(output/(name+'.json')), NRC_GATE_LOG=str(log), PYTHON=sys.executable)
                    subprocess.run(['node',suite/'cascade.mjs','boundary'],env=env,check=True,timeout=150)
        check(runner,suite/'spec',output,report)
        report['status']='passed'


if __name__ == '__main__':
    if sys.argv[1:2] == ['snapshot']:
        print(json.dumps(snapshot(*sys.argv[2:])))
    else:
        main()
