"""Replay two writers editing the same note against the SQLite version guard."""
import argparse
from contextlib import chdir
import json
from pathlib import Path
import subprocess
import tempfile

from browser_fixture import local_server
from campaign_report import campaign_report
from interval_replay import check_intervals
from model_hunts import bfs
from run_browser_recovery import CFG, ROOT, vector
from run_mutation_audit import mutate


def require(ok, field):
    if not ok:
        raise ValueError(field)


def receipt(packet, asset):
    wire = bytes(packet['bytes'])
    cid = packet['cid'].to_bytes(4, 'big')
    require(wire[:2] == b'\x00Q' and any(wire[2:18]) and wire[18:24] == bytes([0,27,1,0,0,1]) and
            wire[24:28] == cid and wire[28] == 4 and int.from_bytes(wire[46:54], 'big') == asset and
            int.from_bytes(wire[54:62], 'big') == int(packet['guard']) > 0, 'guarded asset patch')
    result = bytes([0,137,1,0])+cid+bytes([255,255,0,1,4,0])+asset.to_bytes(8, 'big')
    return dict(op=wire[2:18].hex().upper(), result=result.hex().upper())


def response(packet, saved, success):
    if success:
        return list(bytes.fromhex(saved['result']))
    return list(bytes([0,137,1,1])+packet['cid'].to_bytes(4,'big')+bytes(4))


def history(asset, *actors):
    return [['asset',str(asset),'created','writer1']]+[
        ['asset',str(asset),'updated',f'writer{i}'] for i in actors]


def editor(row):
    mode = 1 if row['mode']=='delayed' else ['body','format','metadata','late'].index(row['mode'])+1
    seed, peer, db, result = (row[k] for k in ('seed','peer','db','result'))
    asset = seed['id']
    require(peer['id'] == db['id'] == asset and peer['history'] == history(asset,2) and
            len(peer['receipts']) == 1 and int(peer['stamp']) > int(seed['stamp']), 'peer commit')
    patch, = row['peerPackets']['patches']
    saved = receipt(patch,asset)
    require(patch['guard']==seed['stamp'] and peer['receipts']==[saved] and
            row['peerPackets']['results']==[response(patch,saved,True)], 'peer operation')
    require(peer['fields']==[['preview','payload'] if mode in (1,4) else ['preview']], 'peer fields')
    for state in (peer,db):
        preview = state['preview']
        require(preview['title']=='Peer title' and preview['project']=='Research' and
                preview['tags']==['shared'] and preview['format'] in ('markdown','html'), 'peer metadata')
    require(result['draft'] == 'Local draft' and result['format'] == ('html' if mode==3 else 'markdown'), 'draft')
    sent = 0
    local = None
    if result['patches']:
        packet, = result['patches']
        sent = [seed['stamp'],peer['stamp']].index(packet['guard'])+1
        expected = receipt(packet,asset)
        local = expected
        require(result['results']==[response(packet,expected,db!=peer)], 'editor result')
    else:
        require(not result['results'], 'unsolicited result')
    if result['status']=='FAILED':
        require(result.get('toast')=='Note content changed. Copy your draft, then reopen the note to compare changes.', 'conflict notice')
    if db != peer:
        require(sent and db['history'] == history(asset,2,1) and int(db['stamp']) > int(peer['stamp']) and
                db['fields']==peer['fields']+[['preview','payload']] and
                db['receipts'] == sorted(peer['receipts']+[expected],key=lambda r:r['op']), 'editor commit')
    body = ['Original','Peer text','Local draft']
    def snapshot(state):
        return [len(state['history']),body.index(state['body']),int(state['preview']['format']=='html'),
                int(local in state['receipts']),int(saved in state['receipts']),0]
    return [[1,mode,int(row['peerPackets']['results'][0][3]==0)]+snapshot(peer),
            [2,sent,['FAILED','SAVED'].index(result['status']),int(result['dirty'])]+snapshot(db)]


VERSIONS = ['Original','Draft 1','Draft 2','Draft 1 + merged','Draft 2 + merged']


def competition(row):
    seed, first, merged, db = (row[k] for k in ('seed','first','merged','db'))
    asset = seed['id']
    replies = row['replies']
    w = ['Draft 1','Draft 2'].index(first['body'])
    require(row['order'] in ('race',['first','second'][w]), 'forced order')
    require(row['between']==(None if row['order']=='race' else first), 'second writer changed SQLite')
    require(first == row['refused'] and merged == db and int(seed['stamp']) < int(first['stamp']) < int(db['stamp']),
            'stale retry or receipt replay changed SQLite')
    require(first['history'] == history(asset,w+1) and merged['history'] == history(asset,w+1,2-w) and
            first['id'] == merged['id'] == asset and first['preview'] == seed['preview'] == merged['preview'], 'history')
    require(first['fields']==[['payload']] and merged['fields']==[['payload']]*2, 'patch fields')
    read = row['rebase']
    require(read['cid'] and read['frames']==[[read['cid'],asset,first['stamp'],first['body']]], 'rebase GET frame')
    require(len(row['clients'])==2 and len(replies)==5 and len(row['streams'])==4, 'schedule length')
    receipts = []
    for i, client in enumerate(row['clients']):
        require(client['cid'] and client['frames']==[[client['cid'],asset,db['stamp'],db['body']]], 'final GET frame')
        require(client['stamp'] == db['stamp'] and client['body'] == db['body'], 'final read')
        event = merged if i == w else first
        require(client['events'] == [[asset,event['stamp'],event['body'],0]], 'subscriber stream')
        require([stream[i] for stream in row['streams']] ==
                ([[],[]] if i==w else [])+[client['events']]*(2 if i==w else 4), 'publication order')
        packets = client['patches']
        slots = [i,4] if i == w else [i,2,3]
        require(len({p['cid'] for p in packets}) == len(slots), 'correlation reuse')
        for p, slot, raw in zip(packets,slots,client['results'],strict=True):
            saved = receipt(p,asset)
            require(saved['op'] == f'{3 if slot==3 else i+1:02X}'*16 and
                    p['guard'] == (first if slot==3 else seed)['stamp'], 'operation identity')
            cid = p['cid']
            success = slot in (w,3,4)
            require(raw==response(p,saved,success) and replies[slot]==(
                [cid,1,asset] if success else [cid,0,0,'Transaction rejected at operation 0']), 'result')
            if slot in (w,3):
                receipts.append(saved)
        a,b = [bytes(p['bytes']) for p in packets[:2]]
        require(a[:24]+a[28:] == b[:24]+b[28:], 'retry payload')
    receipts.sort(key=lambda r:r['op'])
    require(first['receipts'] == receipts[:1] and db['receipts'] == receipts, 'receipt identity')
    def event(n, slot, state):
        prefix = [3,w+1,replies[w][1]] if n==3 else [n,replies[slot][1]]
        if state is None:
            return prefix  # No intermediate SQLite observation during a race.
        keys = {r['op'] for r in state['receipts']}
        return prefix+[len(state['history']),VERSIONS.index(state['body']),int(state['preview']['format']=='html'),
                       *(int(f'{k:02X}'*16 in keys) for k in (1,2,3))]
    return [event(3,w,row['between']),event(4,1-w,first),event(5,2,row['refused']),event(6,3,merged),event(7,4,db)]


def race_intervals(row):
    # Invocation order, not commit order. A zero operation key denotes a GET.
    spans = row['intervals']
    winner = 0 if row['replies'][0][1] else 1
    loser = 1-winner
    require([s[0] for s in spans] == [1,2,loser+1,loser+1,loser+1,winner+1,1,2], 'race owners')
    require(max(s[1] for s in spans[:2]) < min(s[2] for s in spans[:2]), 'no concurrent patches')
    require(max(s[2] for s in spans[:2]) < spans[2][1] and
            all(a[2] < b[1] for a,b in zip(spans[2:],spans[3:])), 'race barriers')
    stamps = [row[k]['stamp'] for k in ('seed','first','merged')]
    packets = [iter(c['patches']) for c in row['clients']]
    rows = []
    for span, slot in zip(spans, [0,1,2,'rebase',3,4,'final','final'], strict=True):
        owner = span[0]-1
        if slot in ('rebase','final'):
            read = row['rebase'] if slot=='rebase' else row['clients'][owner]
            rows.append(span+[0,stamps.index(read['stamp'])+1,VERSIONS.index(read['body']),1])
        else:
            packet = next(packets[owner])
            wire = bytes(packet['bytes'])
            require(wire[62:64]==b'\x02\x00', 'plain payload-only patch')
            rows.append(span+[wire[2],stamps.index(packet['guard'])+1,VERSIONS.index(wire[70:].decode()),
                              row['replies'][slot][1]])

    db = row['db']
    keys = ','.join(str(int(r['op'][:2],16)) for r in db['receipts'])
    model = r'''
Initial == [rev |-> 1, body |-> 0, receipts |-> {}]
Apply(v,e) ==
    LET key == e[4]
        guard == e[5]
        body == e[6]
        ok == e[7]
    IN IF key=0 THEN IF guard=v.rev /\ body=v.body THEN {v} ELSE {}
       ELSE IF key \in v.receipts THEN IF ok=1 THEN {v} ELSE {}
       ELSE IF guard=v.rev THEN
           IF ok=1 THEN {[rev |-> v.rev+1, body |-> body, receipts |-> v.receipts \cup {key}]} ELSE {}
       ELSE IF ok=0 THEN {v} ELSE {}
''' + rf'''Accept(v) == /\ v.rev={len(db['history'])}
             /\ v.body={VERSIONS.index(db['body'])}
             /\ v.receipts={{{keys}}}
'''
    bad = {name:[r.copy() for r in rows] for name in ('guard','receipt','state','time')}
    bad['guard'][2][4] = 2  # A fresh guard cannot give the observed stale rejection.
    bad['receipt'][5][-1] = 0
    bad['state'][-1][5] = 0
    # Force the rejected call to finish before the successful call starts. Keep
    # an overlap with the retry, changing neither observations nor owner order.
    bad['time'][winner][1:3] = rows[2][1:3]
    return rows, model, bad


def check(runner, spec, output, report):
    rows = json.loads((output/'baseline.json').read_text())
    rows, deletes = rows[:-4], rows[-4:]
    require(deletes==[dict(kind=k,stale=s,status=int(s)) for k in ('task','note') for s in (False,True)], 'delete controls')
    report['delete_controls'] = deletes
    require([r.get('mode',r.get('order')) for r in rows] ==
            ['body','format','metadata','late','first','second','race','delayed','typing','refresh','afterAck',
             'checkbox','staleCheckbox'], 'schedules')
    rows, checkboxes = rows[:-2], rows[-2:]
    for row in checkboxes:
        seed, before, db, result = (row[k] for k in ('seed','before','db','result'))
        stale = row['mode']=='staleCheckbox'
        packet, = result['patches']
        saved = receipt(packet,seed['id'])
        require(packet['guard']==seed['stamp'] and result['results']==[response(packet,saved,not stale)], 'checkbox ACK')
        require(db['history']==history(seed['id'],2 if stale else 1) and int(db['stamp'])>int(seed['stamp']), 'checkbox history')
        if stale:
            require(db==before and db['body']=='Peer text' and len(db['receipts'])==1 and saved not in db['receipts'], 'lost edit')
        else:
            require(before==seed and db['body']=='- [x] Done' and db['receipts']==[saved], 'checkbox write')
    report['checkbox_controls'] = [r['mode'] for r in checkboxes]
    rows, controls = rows[:-3], rows[-3:]
    report['editor_controls'] = {r['mode']:r['state'] for r in controls}
    for control in controls:
        first, db = control['first'], control['db']
        writer = 2 if control['mode']=='afterAck' else 1
        require(first['history']==history(first['id'],1) and db['history']==history(first['id'],1,writer) and
                len(first['receipts'])==1 and len(db['receipts'])==2 and first['receipts'][0] in db['receipts'] and
                int(first['stamp'])<int(db['stamp']), 'second save')
    for row in rows:
        seed = row['seed']
        require(seed['body']=='Original' and seed['preview']=={'title':'Plan','format':'markdown'} and
                seed['history']==history(seed['id']) and not seed['receipts'], 'initial note')
    logs = [editor(r) if 'mode' in r else competition(r) for r in rows]
    race, = (r for r in rows if r.get('order')=='race')
    check_intervals(runner, spec, output, report, 'optimisticRace', *race_intervals(race))
    trace = spec/'OptimisticTrace.tla'

    def replay(name, cases, reject=False):
        values = ',\n'.join('<<'+','.join(map(vector,log))+'>>' for log in cases)
        trace.write_text(rf'''---- MODULE OptimisticTrace ----
EXTENDS Optimistic
VARIABLE i,j
Log == <<{values}>>
Start == Init /\ i=1 /\ j=1
Seen == IF s.event=3 /\ Len(Log[i][1])=3 THEN Observation ELSE Observation \o Final
Match == Done /\ j=Len(Log[i])+1
Step == \/ Action /\ UNCHANGED i /\ j<=Len(Log[i]) /\ Seen'=Log[i][j] /\ j'=j+1
        \/ Match /\ i<Len(Log) /\ s'=Initial /\ i'=i+1 /\ j'=1
        \/ UNCHANGED <<s,i,j>>
Missing == ~(i=Len(Log) /\ Match)
====
''')
        (output/(name+'.tla')).write_text(trace.read_text())
        return bfs(runner,trace,'INIT Start\nNEXT Step\nINVARIANT Missing\n',output,name,None if reject else 'Missing')

    report['histories'] = len(logs)
    report['replay'] = replay('optimistic',logs)
    bad, = json.loads((output/'mutant.json').read_text())
    wrong = editor(bad)
    require(wrong == [logs[0][0],[2,2,1,0,3,2,0,1,1,0]], 'expected stale draft overwrite')
    report['client_mutant'] = replay('overwrite',[wrong],True)
    report['negative'] = {}
    for name,case,step,col in [('draft',0,1,3),('format',1,1,6),('saved',2,1,2),('late',3,1,2),
                               ('peerReceipt',0,0,-2),('winnerRevision',4,0,3),('mergeReceipt',5,3,-1),
                               ('stale',4,1,1),('retry',5,2,1),('receipt',6,-1,-1),('replay',5,4,1)]:
        wrong = [v.copy() for v in logs[case]]
        wrong[step][col] ^= 1
        report['negative'][name] = replay(name,[wrong],True)
    model = spec/'Optimistic.tla'
    report['search'] = bfs(runner,model,CFG+'INVARIANTS Draft Metadata Single Idempotent\n',output,'search')
    for inv in ('NoLate','NoMerge','NoReplay'):
        report[inv] = bfs(runner,model,CFG+f'INVARIANT {inv}\n',output,inv,inv)
    source = model.read_text()
    report['mutants'] = {}
    for inv,old,new in [('Draft','s.body=0','TRUE'),('Metadata','ELSE s.rev','ELSE 1'),
                        ('Single','guard=v.rev','TRUE'),('Idempotent',r'key \in v.receipts','FALSE')]:
        model.write_text(mutate(source,dict(name=inv,old=old,new=new)))
        report['mutants'][inv] = bfs(runner,model,CFG+f'INVARIANT {inv}\n',output,inv,inv)
    model.write_text(source)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output',type=Path,required=True)
    with campaign_report(ROOT,'optimistic',parser.parse_args()) as (work,output,report), chdir(work):
        suite = work/'test/model_check/multi_client'
        # The two Playwright promises can overlap even when the wire requests
        # don't. Hold only the first writer until both keys reached the queue.
        executor = work/'workspace_db/executor_linux.odin'
        anchor = 'published = true\n\tif rejection != nil do rejection^ = .None'
        source = mutate(executor.read_text(), dict(name='race admission', old=anchor, new=anchor+'''
    if request.workspace == "optimistic-race" && request.opcode == .C_ApplyTransaction {
        marker := request.operation_id[0] == 1 ? "patch-one" : "patch-two"
        if os.write_entire_file(marker, nil) != nil do panic("race admission")
    }'''))
        start = 'execute_group :: proc(store: ^Store, port: ^Worker_Lane, first: ^Completion) {'
        executor.write_text(mutate(source, dict(name='race gate', old=start, new=start+'''
    if first.request.workspace == "optimistic-race" && first.request.opcode == .C_ApplyTransaction && !os.exists("both-admitted") {
        for _ in 0..<8000 {
            if os.exists("patch-one") && os.exists("patch-two") do break
            time.sleep(time.Millisecond)
        }
        if !os.exists("patch-one") || !os.exists("patch-two") do panic("missing racing writer")
        if os.write_entire_file("both-admitted", nil) != nil do panic("race marker")
    }''')))
        runner = subprocess.check_output(['bash','test/fetch_specular_lite.sh'],text=True).strip()
        (work/'node_modules').symlink_to(ROOT/'node_modules',target_is_directory=True)
        with tempfile.TemporaryDirectory() as tmp, local_server(tmp,output/'fixture.log') as (_,env):
            for name in ('baseline','mutant'):
                if name == 'mutant':
                    path = work/'client/notes.js'
                    path.write_text(mutate(path.read_text(),dict(name=name,old='current.payload !== base.payload',new='false')))
                    env['NRC_MUTANT'] = name
                env['NRC_BROWSER_TRACE'] = str(output/(name+'.json'))
                subprocess.run(['node',suite/'cascade.mjs','optimistic'],env=env,check=True,timeout=120)
        check(runner,suite/'spec',output,report)
        report['status']='passed'


if __name__ == '__main__':
    main()
