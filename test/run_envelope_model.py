"""Replay guarded WebSocket writes and SQLite observations before exploring other orders."""
import argparse
import json
import os
from pathlib import Path
import subprocess

from campaign_report import campaign_report
from model_hunts import bfs
from run_browser_recovery import CFG, ROOT, vector
from run_mutation_audit import mutate


def check(runner, spec, output, report):
    rows = json.loads((output/'envelope.json').read_text())
    if len(rows) != 30 or {(r[0],r[1]) for r in rows} != {
            (op,a) for op in (21,22,23,31,32) for a in range(100,106)}:
        raise ValueError('incomplete envelope coverage')

    def replay(name, log, reject=False):
        trace = spec/'EnvelopeTrace.tla'
        data = ',\n'.join(map(vector, log))
        trace.write_text(rf'''---- MODULE EnvelopeTrace ----
EXTENDS Envelope
VARIABLE i
Log == <<{data}>>
Start == Init /\ i=0
Step == \/ i<Len(Log) /\ Action /\ Obs'=Log[i+1] /\ i'=i+1
        \/ UNCHANGED <<s,i>>
Missing == i#Len(Log)
====
''')
        (output/(name+'.tla')).write_text(trace.read_text())
        return bfs(runner,trace,'INIT Start\nNEXT Step\nINVARIANT Missing\n',output,name,None if reject else 'Missing')

    report['replay'] = replay('baseline',rows)
    report['negative'] = {}
    for name,index,col in [('future',0,7),('stale',1,7),('files',7,5),('identity',14,2),('delete',17,3),('duplicate',25,6)]:
        bad = [r.copy() for r in rows]
        bad[index][col] ^= 1
        report['negative'][name] = replay(name,bad,True)
    model = spec/'Envelope.tla'
    report['search'] = bfs(runner,model,CFG+'INVARIANTS Stale Identity Replay Atomic\n',output,'search')
    report['late'] = bfs(runner,model,CFG+'INVARIANT NoLateReplay\n',output,'late','NoLateReplay')
    source = model.read_text()
    report['mutants'] = {}
    for inv,old,new in [('Stale','IF guard=r','IF guard>=r'),('Identity','prior=guard','TRUE'),
                        ('Replay','prior=guard','prior=guard /\\ r>0'),('Atomic','!.history=@+1','!.history=@+2')]:
        model.write_text(mutate(source,dict(name=inv,old=old,new=new)))
        report['mutants'][inv] = bfs(runner,model,CFG+f'INVARIANT {inv}\n',output,inv,inv)
    model.write_text(source)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output',type=Path,required=True)
    with campaign_report(ROOT,'envelope',parser.parse_args()) as (work,output,report):
        runner = subprocess.check_output(['bash','test/fetch_specular_lite.sh'],cwd=work,text=True).strip()
        subprocess.run(['go','test','-count=1','-run','^TestGuarded(Envelope|Commit)$','.'],cwd=work/'test/e2e',
                       env=dict(os.environ,NRC_OPERATION_TRACE_DIR=str(output)),check=True)
        report['crash'] = {phase:json.loads((output/f'guarded-{phase}.json').read_text()) for phase in ('before','after')}
        check(runner,work/'test/model_check/multi_client/spec',output,report)
        report['status']='passed'
