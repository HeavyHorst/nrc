"""Two CLI writers submit guarded task and document transactions to a disposable server."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import chdir, closing
from copy import deepcopy
from itertools import product
import json
from pathlib import Path
import sqlite3
import subprocess
import tempfile

from browser_fixture import local_server
from campaign_report import campaign_report
from model_hunts import bfs
from run_browser_recovery import CFG, ROOT, vector
from run_mutation_audit import mutate
from run_optimistic_model import require


def snapshot(tmp, workspace):
    key = workspace.encode()
    for path in Path(tmp).rglob('workspace.sqlite3'):
        with closing(sqlite3.connect(path.as_uri()+'?mode=ro', uri=True)) as db:
            db.execute('BEGIN')
            def query(fields, table, order='id'):
                return db.execute(f'SELECT {fields} FROM {table} WHERE workspace=? ORDER BY {order}', (key,))
            history = [json.loads(body) for body, in query('body','history')]
            if not history:
                continue
            records = [[kind,int.from_bytes(i,'big'),stamp,value.decode()]
                       for kind,field in [('task','title'),('asset','preview')]
                       for i,stamp,value in query('id,updated_at,'+field,kind+'s')]
            preserved = [[k,body.hex()] for k,body in query('asset_type,payload','assets')]
            preserved += [[0,desc.hex()] for desc, in query('description','tasks')]
            receipts = {op:result for op,result in query('hex(operation_id),hex(result)','operation_receipts','operation_id')}
            floors = {domain:int.from_bytes(v,'big') for domain,v in db.execute(
                "SELECT domain,high_water FROM sequences WHERE domain IN ('task','asset')")}
            return dict(records=records, preserved=preserved, floors=floors, history=[[h['entityType'],h['entityId'],h['action'],h.get('fields')]
                                                   for h in history], receipts=receipts)
    raise ValueError(workspace)


def key(n):
    return f'{n:02X}'*16


def probe(cli, env, kind, pair, order, direct=False):
    workspace = f'guard-{kind}-{pair}-{order}-{int(direct)}'
    tmp = env['TMPDIR']
    isolated = dict(env, HOME=tmp, XDG_CONFIG_HOME=tmp+'/.config')
    for name,value in [('server',"ws://127.0.0.1:"+env['NRC_TEST_HTTP_PORT']+'/'),('workspace',workspace)]:
        subprocess.run([cli,'config','set',name,value],env=isolated,check=True,stdout=subprocess.DEVNULL)

    def apply(n, *ops):
        doc = dict(operation_id=key(n),operations=list(ops))
        run = subprocess.run([cli,'batch','apply','--atomic'],env=isolated,input=json.dumps(doc),
                             text=True,capture_output=True,timeout=20)
        if not run.stdout:
            raise ValueError((doc,run.stderr))
        reply = json.loads(run.stdout)
        require(reply.get('atomic') and run.returncode==int(not reply['committed']), (doc,reply,run.stderr))
        return dict(request=doc, reply=reply)

    def write(n, op):
        if not direct:
            return apply(n,op)
        args = [kind, op['op'].split('.')[1], str(entity)]
        if field in op:
            if kind=='task':
                args.append('--title')
            args.append(op[field])
        args.extend(['--if-updated-at',str(op['if_updated_at']),'--operation-id',key(n)])
        run = subprocess.run([cli,*args],env=isolated,text=True,capture_output=True,timeout=20)
        require(run.returncode in (0,1) and bool(run.stdout)==(run.returncode==0), (args,run.stderr))
        return dict(request=dict(operation_id=key(n),operations=[op]),argv=args,
                    exit=run.returncode,reply=json.loads(run.stdout or run.stderr))

    field = 'title' if kind=='task' else 'preview'
    create = dict(op=kind+'.create', **{field:'Original'})
    if kind=='asset':
        create.update(asset_type=2,content='Keep')
    else:
        create.update(description='Keep')
    seed = apply(1, create)
    read = lambda: snapshot(tmp,workspace)
    start = read()
    (_,entity,guard,_), = start['records']
    def operation(i):
        if pair[i]=='D':
            return dict(op=kind+'.delete',id=entity,if_updated_at=guard)
        return dict(op=kind+'.update',id=entity,if_updated_at=guard,**{field:f'Edit {i}'})
    def send(i):
        return write(2+i,operation(i))
    between = None
    if order=='race':
        with ThreadPoolExecutor(2) as pool:
            writes = list(pool.map(send,range(2)))
    else:
        i = int(order)
        writes = [None,None]
        writes[i] = send(i)
        between = read()
        writes[1-i] = send(1-i)
    first = read()
    row = dict(kind=kind,pair=pair,order=order,direct=direct,seed=seed,start=start,writes=writes,between=between,first=first,steps=[])
    wins = [i for i,w in enumerate(writes) if committed(w)]
    if len(wins)!=1:
        return row
    winner, = wins
    def record(call):
        row['steps'].append([call,read()])
    record(send(1-winner))
    record(apply(4,dict(op='task.create',title='Must roll back'),operation(1-winner)))
    if first['records']:
        record(write(5,dict(op=kind+'.delete',id=entity,if_updated_at=first['records'][0][2])))
    record(send(winner))
    return row


def committed(call):
    return call['exit']==0 if 'argv' in call else call['reply']['committed']


def project(row):
    kind, pair, order = (row[k] for k in ('kind','pair','order'))
    start, first, writes = (row[k] for k in ('start','first','writes'))
    (target,entity,guard,value), = start['records']
    require(start['preserved']==[[2 if kind=='asset' else 0,b'Keep'.hex()]], 'seed content')
    require(target==kind and guard>0 and value=='Original' and len(start['history'])==1 and
            start['history'][0][:3]==[kind,str(entity),'created'], 'seed')
    codes = {'task.create':1,'task.update':2,'asset.create':3,'asset.update':4,'task.delete':6,'asset.delete':7}
    def receipt(op):
        return (bytes.fromhex('0089010000000001FFFF0001')+bytes([codes[op],0])+entity.to_bytes(8,'big')).hex().upper()

    def result(call):
        reply = call['reply']
        ok = committed(call)
        ops = call['request']['operations']
        if 'argv' in call:
            op, = ops
            if ok:
                require(reply['resource_type']==kind and reply['id']==entity and
                        reply['operation']==op['op'].split('.')[1]+'d', ('direct ACK',call))
            else:
                require(reply['error']['code']=='transaction_rejected' and not reply['error']['retryable'],call)
            return int(ok)
        if not ok:
            require(reply['failed_operation']==len(ops)-1, 'rejection index')
        for i,(op,r) in enumerate(zip(ops,reply['results'],strict=True)):
            require(r['op']==op['op'] and r['index']==i and r['ok']==ok, 'operation result')
            if ok:
                require(r['id']==entity, 'result identity')
            elif i==len(ops)-1:
                require(r['error']['code']=='transaction_rejected', 'rejection reason')
            else:
                require(r['skipped'], 'batch prefix')
        return int(ok)

    require(result(row['seed']) and start['receipts']=={key(1):receipt(kind+'.create')}, 'seed receipt')
    outcomes = list(map(result,writes))
    require(sum(outcomes)==1, 'both writers committed or neither did')
    w = outcomes.index(1)
    require(order in ('race',str(w)), 'forced order')
    require(order=='race' or row['between']==first, 'first rejection changed state')
    require(set(start['floors'])=={'task','asset'} and start['floors'][kind]==entity, 'seed sequence')
    field = 'title' if kind=='task' else 'preview'
    for i,call in enumerate(writes):
        require(('argv' in call)==row['direct'], 'sender')
        op = dict(id=entity,if_updated_at=guard,op=kind+('.delete' if pair[i]=='D' else '.update'))
        if pair[i]=='U':
            op[field] = f'Edit {i}'
        require(call['request']==dict(operation_id=key(2+i),operations=[op]), 'guard or target')
    args = [['task','asset'].index(kind)+1,['UU','UD','DD'].index(pair)+1,w+1]
    log = []
    expected = start['receipts'].copy()
    expected[key(w+2)] = receipt(writes[w]['request']['operations'][0]['op'])
    history = start['history'].copy()
    deletion = [kind,str(entity),'deleted',[]]
    history.append(deletion if pair[w]=='D' else [kind,str(entity),'updated',[field]])

    def observe(phase, ok, state):
        require(state['floors']==start['floors'], 'sequence changed')
        require(state['history']==history and state['receipts']==expected, ('history/receipt',phase,state))
        records = state['records']
        require(state['preserved']==(start['preserved'] if records else []), 'omitted field changed')
        value = 0
        if records:
            (k,i,stamp,text), = records
            require(k==kind and i==entity and stamp>guard, 'target revision')
            value = ['Original','Edit 0','Edit 1'].index(text)+1
        extra = sum((k,i)!=(kind,entity) for k,i,_,_ in records)
        log.append(args+[phase,ok,value,len(state['history']),
                         *(int(key(n) in state['receipts']) for n in (2,3,5)),extra,2 if records else 0])

    if order == 'race':
        require(row['between'] is None, 'race has no intermediate sample')
        log.append(args+[1,outcomes[w]])
    else:
        observe(1,outcomes[w],row['between'])
    observe(2,outcomes[1-w],first)
    retry, batch, *rest = row['steps']
    require(retry[0]['request']==writes[1-w]['request'], 'stale retry identity')
    require(batch[0]['request']==dict(operation_id=key(4),operations=[dict(op='task.create',title='Must roll back'),
            writes[1-w]['request']['operations'][0]]), 'stale batch')
    for phase,(call,state) in enumerate((retry,batch),3):
        require(state==first, 'refusal changed state')
        observe(phase,result(call),state)
    last = first
    if pair[w]=='U':
        fresh,last = rest.pop(0)
        require(fresh['request']==dict(operation_id=key(5),operations=[dict(op=kind+'.delete',id=entity,
                if_updated_at=first['records'][0][2])]), 'fresh guard')
        expected[key(5)] = receipt(kind+'.delete')
        history.append(deletion)
        observe(5,result(fresh),last)
    (replay,final), = rest
    require(replay==writes[w] and final==last, 'replay after delete')
    observe(6,result(replay),final)
    return log


def check(runner, spec, output, report):
    rows = json.loads((output/'baseline.json').read_text())
    require([(r['kind'],r['pair'],r['order'],r['direct']) for r in rows]==
            list(product(['task','asset'],['UU','UD','DD'],['0','1','race'],[False,True])), 'schedule coverage')
    logs = [project(r) for r in rows]
    report['histories'] = len(logs)
    report['snapshot_controls'] = []
    for fault in ('prefix','floor'):
        bad = deepcopy(rows[9])  # Task delete won, so even one task is a leak.
        state = bad['steps'][1][1]
        require(not state['records'], 'deleted target')
        if fault=='prefix':
            state['records'].append(['task',state['floors']['task']+1,1,'Must roll back'])
        else:
            state['floors']['task'] += 1
        try:
            project(bad)
        except ValueError as error:
            if str(error)!='refusal changed state':
                raise
            report['snapshot_controls'].append(fault)
        else:
            raise ValueError(f'undetected snapshot change: {fault}')
    def replay(name, cases, reject=False):
        trace = spec/'GuardedTrace.tla'
        data = ',\n'.join('<<'+','.join(map(vector,case))+'>>' for case in cases)
        trace.write_text(rf'''---- MODULE GuardedTrace ----
EXTENDS Guarded
VARIABLE i,j
Log == <<{data}>>
Start == Init /\ i=1 /\ j=1
Seen == IF s.phase=1 /\ Len(Log[i][1])=5 THEN SubSeq(Obs,1,5) ELSE Obs
Match == s.phase=6 /\ j=Len(Log[i])+1
Step == \/ Action /\ UNCHANGED i /\ j<=Len(Log[i]) /\ Seen'=Log[i][j] /\ j'=j+1
        \/ Match /\ i<Len(Log) /\ s'=Initial /\ i'=i+1 /\ j'=1
        \/ UNCHANGED <<s,i,j>>
Missing == ~(i=Len(Log) /\ Match)
====
''')
        (output/(name+'.tla')).write_text(trace.read_text())
        return bfs(runner,trace,'INIT Start\nNEXT Step\nINVARIANT Missing\n',output,name,None if reject else 'Missing')

    report['replay'] = replay('guarded',logs)
    report['negative'] = {}
    for name,case,index,col in [('firstReceipt',9,0,8),('firstRevision',9,0,11),
                                ('double',1,1,4),('resurrection',9,2,5),('prefix',24,3,10),
                                ('receipt',19,-1,9),('duplicate',30,-1,6),('missingAck',3,-1,4)]:
        bad = [step.copy() for step in logs[case]]
        bad[index][col] ^= 1
        report['negative'][name] = replay(name,[bad],True)
    model = spec/'Guarded.tla'
    report['search'] = bfs(runner,model,CFG+'INVARIANTS Single Unchanged Atomic Stable\n',output,'search')
    for inv in ('NoStaleDelete','NoMissing','NoFreshReplay'):
        report[inv] = bfs(runner,model,CFG+f'INVARIANT {inv}\n',output,inv,inv)
    source = model.read_text()
    report['mutants'] = {}
    for inv,old,new in [('Single','v.rev=guard','TRUE'),('Atomic','THEN v.ok','THEN 1'),
                        ('Unchanged','ELSE [v EXCEPT !.ok=0]','ELSE [v EXCEPT !.ok=0, !.rev=@+1]'),
                        ('Stable',r'i \in v.receipts','FALSE')]:
        model.write_text(mutate(source,dict(name=inv,old=old,new=new)))
        report['mutants'][inv] = bfs(runner,model,CFG+f'INVARIANT {inv}\n',output,inv,inv)
    model.write_text(source)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output',type=Path,required=True)
    with campaign_report(ROOT,'guarded',parser.parse_args()) as (work,output,report), chdir(work):
        runner = subprocess.check_output(['bash','test/fetch_specular_lite.sh'],text=True).strip()
        cli = work.parent/'nrc'
        subprocess.run(['go','-C','cli','build','-o',cli,'./cmd/nrc'],check=True)
        def collect(name, cases):
            with tempfile.TemporaryDirectory() as tmp, local_server(tmp,output/(name+'.log')) as (_,env):
                rows = [probe(cli,env,*case) for case in cases]
                (output/(name+'.json')).write_text(json.dumps(rows)+'\n')
            return rows
        collect('baseline',product(['task','asset'],['UU','UD','DD'],['0','1','race'],[False,True]))
        check(runner,work/'test/model_check/multi_client/spec',output,report)
        for file,old in [('sqlite_transactions.odin','guard != 0 && before.updated_at != guard'),
                         ('sqlite_transaction_records.odin','r.if_updated_at != 0 && a.updated_at != r.if_updated_at')]:
            path = work/file
            source = path.read_text()
            require(source.count(old)==(1 if file=='sqlite_transactions.odin' else 2),file)
            path.write_text(source.replace(old,'false'))
        mutants = collect('unguarded',product(['task','asset'],['UU','UD'],['0'],[False,True]))
        for row in mutants:
            require(all(committed(w) for w in row['writes']) and len(row['first']['history'])==3 and
                    set(row['first']['receipts'])=={key(1),key(2),key(3)}, 'mutant did not double commit')
            try:
                project(row)
            except ValueError as error:
                if str(error)!='both writers committed or neither did':
                    raise
            else:
                raise ValueError('undetected double commit')
        report.update(server_mutant_cases=len(mutants),status='passed')


if __name__=='__main__':
    main()
