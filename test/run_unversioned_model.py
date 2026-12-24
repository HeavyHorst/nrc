"""Compare ordinary CLI and browser writes with SQLite, then replay them in Specular Lite."""
import argparse
from contextlib import chdir
import json
from pathlib import Path
import subprocess
import tempfile

from browser_fixture import local_server
from campaign_report import campaign_report
from model_hunts import bfs
from run_browser_recovery import CFG, ROOT, vector
from run_mutation_audit import mutate
from run_optimistic_model import require


def project(row, drop_mutant=False):
    m, entity, seed = row['mode'], row['id'], row['seed']
    doc = m in (7,8,10,11)
    kind = 'asset' if doc else 'task'
    fields = ['preview','payload'] if doc else ['title','description','color','priority','status']
    require(seed['fields']==(['Original','Seed'] if doc else ['Original','Seed',3,128,0]), 'seed values')
    require(len(seed['history'])==1 and seed['history'][0][:4]==[kind,str(entity),'writer1','created'], 'seed history')
    web = {5:23,6:22,7:31,8:32,10:31,11:31}.get(m,21)
    cli = {5:23,7:27,8:27,9:22,10:32,11:31}.get(m,21)
    packet = bytes(row['packet'])
    cid = int.from_bytes(packet[-6:-2] if web==21 else packet[-4:],'big')
    prefix = b'\xff\xff'+int(seed['stamp']).to_bytes(8,'big') if m==3 and not drop_mutant else b''
    require(packet[:2]==b'\x00Q' and any(packet[2:18]) and cid and
            packet[18:36+len(prefix)]==prefix+bytes([0,web])+bytes(8)+entity.to_bytes(8,'big'), 'browser operation')
    reply = row['reply']
    if m in (2,7,8,10):
        result, = reply['results']
        require(not reply['atomic'] and result['ok'] and result['id']==entity and
                result['op']==kind+('.delete' if m==10 else '.update'), 'batch reply')
    else:
        require(reply['resource_type']==kind and reply['id']==entity and
                reply['operation']=={5:'moved',9:'deleted'}.get(m,'updated'), 'CLI reply')
    before = seed
    log = []
    actors = [1,2] if row['webFirst'] else [2,1]
    for actor,frame,state in zip(actors,row['frames'],[row['middle'],row['end']],strict=True):
        op = web if actor==1 else cli
        ok = frame[0] not in (104,134)
        if ok:
            require(frame==[141 if op==27 else op+110,cid if actor==1 else 0,entity,''], 'correlated frame')
            prior = before['history']
            changes = state['history'][-1]
            require(state['history'][:-1]==prior and changes[:3]==[kind,str(entity),'writer1' if actor==1 else 'customer-preview'], 'history identity')
            if op in (22,32):
                require(changes[3:]==['deleted',[]] and state['fields'] is None, 'delete')
            else:
                changed = [f for f,x,y in zip(fields,before['fields'],state['fields'],strict=True) if x!=y]
                # SQLite emits task history in schema order, not projection order.
                require(changes[3]=='updated' and sorted(changes[4])==sorted(changed) and
                        int(state['stamp'])>int(before['stamp']), 'history delta')
            old = {(r['op'],r['opcode']) for r in before['receipts']}
            new = {(r['op'],r['opcode']) for r in state['receipts']}
            (token,code), = new-old
            require(old<new and code==op and (actor==2 or token==packet[2:18].hex().upper()), 'receipt')
        else:
            reason = 'Version conflict' if m==3 else kind.title()+' not found'
            require(actor==1 and before==state and frame==[104 if doc else 134,cid,0,reason], 'rejection')
        value = [0]*5
        if state['fields']:
            name,body,*rest = state['fields']
            value = [['','Original','Browser','CLI'].index(name),['','Seed','Browser'].index(body),*(rest or [0,0,0])]
        log.append([m,actor,int(ok),*value,len(state['history'])-1])
        before = state
    return log


def check(runner,spec,output,report):
    def replay(name,logs,reject=False):
        data = ',\n'.join('<<'+','.join(map(vector,case))+'>>' for case in logs)
        trace = spec/'UnversionedTrace.tla'
        trace.write_text(rf'''---- MODULE UnversionedTrace ----
EXTENDS Unversioned
VARIABLE i
Log == <<{data}>>
Start == Init /\ i=1
Step == \/ Action /\ UNCHANGED i /\ Obs'=Log[i][s'.phase]
        \/ Done /\ i<Len(Log) /\ s'=Initial /\ i'=i+1
        \/ UNCHANGED <<s,i>>
Missing == ~(i=Len(Log) /\ Done)
====
''')
        (output/(name+'.tla')).write_text(trace.read_text())
        return bfs(runner,trace,'INIT Start\nNEXT Step\nINVARIANT Missing\n',output,name,None if reject else 'Missing')

    rows = json.loads((output/'baseline.json').read_text())
    schedules = [(m,w) for m in range(1,12) for w in (False,True) if not (w and m in (6,8))]
    require([(r['mode'],r['webFirst']) for r in rows]==schedules, 'schedule coverage')
    logs = [project(r) for r in rows]
    report['histories'] = len(logs)
    report['replay'] = replay('baseline',logs)
    report['negative'] = {}
    for name,case,col in [('title',6,3),('move',8,7),('preview',11,3),('delete',13,3),('reject',14,2),('commitCount',16,8),('body',19,4)]:
        bad = [v.copy() for v in logs[case]]
        bad[-1][col] ^= 1
        report['negative'][name] = replay(name,[bad],True)
    report['implementation'] = {}
    mutants = json.loads((output/'color.json').read_text()) + json.loads((output/'priority.json').read_text())
    for row,(m,web_first) in zip(mutants,[(1,True),(2,True),(3,False)],strict=True):
        require((row['mode'],row['webFirst'])==(m,web_first), 'implementation control order')
        wrong = project(row,drop_mutant=m==3)
        expected = [v.copy() for v in logs[schedules.index((m,web_first))]]
        if m<3:
            expected[-1][5] = 0
        else:
            expected[-1][2],expected[-1][6],expected[-1][8] = 1,210,2
        require(wrong==expected, ('unexpected mutant',wrong,expected))
        name = ['direct','batch','drop'][m-1]
        report['implementation'][name] = replay(name,[wrong],True)
    model = spec/'Unversioned.tla'
    report['search'] = bfs(runner,model,CFG+'INVARIANTS Color Priority Absent\n',output,'search')
    for inv in ('NoLostTitle','NoLostPreview','NoStaleDelete','NoClearedBody'):
        report[inv] = bfs(runner,model,CFG+f'INVARIANT {inv}\n',output,inv,inv)
    source = model.read_text()
    report['mutants'] = {}
    for inv,old,new in [('Color','!.name=3]','!.name=3, !.color=0]'),('Priority','stale == m=3','stale == FALSE'),
                        ('Absent','IF ok=0 THEN Empty','IF ok=0 THEN (IF m=9 THEN Seed(m) ELSE Empty)')]:
        model.write_text(mutate(source,dict(name=inv,old=old,new=new)))
        report['mutants'][inv] = bfs(runner,model,CFG+f'INVARIANT {inv}\n',output,inv,inv)
    model.write_text(source)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output',type=Path,required=True)
    with campaign_report(ROOT,'unversioned',parser.parse_args()) as (work,output,report), chdir(work):
        runner = subprocess.check_output(['bash','test/fetch_specular_lite.sh'],text=True).strip()
        suite = work/'test/model_check/multi_client'
        (work/'node_modules').symlink_to(ROOT/'node_modules',target_is_directory=True)
        cli = work.parent/'nrc'
        with tempfile.TemporaryDirectory() as tmp, local_server(tmp,output/'fixture.log') as (_,env):
            for name in ('baseline','priority','color'):
                if name=='color':
                    for file in ('batch.go','task.go'):
                        path = work/'cli/cmd/nrc'/file
                        path.write_text(mutate(path.read_text(),dict(name=file,old='protocol.TaskColorUnchanged',new='protocol.TaskColorNone')))
                if name=='priority':
                    path = work/'client/tasks.js'
                    path.write_text(mutate(path.read_text(),dict(name='drop',old='ifUpdatedAt: draggedRow.updatedAt,',new='')))
                if name!='baseline':
                    env['NRC_MUTANT'] = name
                if name!='priority':
                    subprocess.run(['go','-C','cli','build','-o',cli,'./cmd/nrc'],check=True)
                env.update(NRC_TEST_CLI=str(cli),NRC_BROWSER_TRACE=str(output/(name+'.json')))
                subprocess.run(['node',suite/'cascade.mjs','unversioned'],env=env,check=True,timeout=180)
        check(runner,suite/'spec',output,report)
        report['status']='passed'


if __name__=='__main__':
    main()
