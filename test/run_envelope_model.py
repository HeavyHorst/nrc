"""Replay guarded WebSocket writes and SQLite observations before exploring other orders."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess

from campaign_report import campaign_report
from model_hunts import bfs
from run_browser_recovery import CFG, ROOT, vector
from run_mutation_audit import mutate


OPS = (21, 23, 31, 22, 32)


def measurements(output):
    rows = json.loads((output/'envelope.json').read_text())
    samples = json.loads((output/'envelope-disk.json').read_text())
    if [r[:2] for r in rows] != [[op,a] for op in OPS for a in range(100,105)] + [[op,105] for op in OPS]:
        raise ValueError('incomplete envelope coverage')
    # Timestamps are ordered within each domain, not between task and asset.
    stamps = [[samples[0][3]], [samples[0][4]]]
    saved, bodies = {}, {}
    for row, (op, attempt, guard, task, asset, identities, canonical) in zip(rows, samples, strict=True):
        if not canonical or bodies.setdefault(op, canonical) != canonical:
            raise ValueError('changed canonical body')
        d = int(op >= 30)
        base = saved.get(op, stamps[d][-1])
        if row[:2] != [op, attempt] or base <= 1 or guard != {100:base+1, 101:base-1, 103:base+1, 104:0}.get(attempt, base):
            raise ValueError('wrong guarded attempt')
        versions = []
        for domain, stamp in enumerate((task, asset)):
            seq = stamps[domain]
            if stamp != seq[-1]:
                if not seq[-1] or (stamp and stamp <= seq[-1]):
                    raise ValueError('nonmonotone revision')
                seq.append(stamp)
            versions.append(len(seq)+1 if stamp else 0)
        *files, receipts = identities
        if len(files) != 2 or any(group and group != [[f'file-{code}'.encode().hex().upper()]]
                                  for code,group in zip((21,31),files)):
            raise ValueError('wrong attachment identity')
        if len(receipts) != row[7] or len({r[0] for r in receipts}) != len(receipts):
            raise ValueError('wrong receipt count')
        for code, key, fingerprint in receipts:
            if code not in OPS or key != (bytes([1])+bytes(14)+bytes([code])).hex().upper():
                raise ValueError('changed receipt identity')
            if code not in saved:
                if code != op or guard not in stamps[d]:
                    raise ValueError('unmatched receipt')
                saved[code] = guard
            prefix = b'\xff\xff' + saved[code].to_bytes(8, 'big')
            # sqlite_operation_key reserializes updates with their opcode;
            # moves and deletes use the original opcode-free request body.
            if code in (21, 31):
                prefix += code.to_bytes(2, 'big')
            if hashlib.sha256(prefix + bytes.fromhex(bodies[code])).hexdigest().upper() != fingerprint:
                raise ValueError('receipt does not bind the saved guard and body')
        present = {r[0] for r in receipts}
        yield row + versions + list(map(len, files)) + [
            stamps[int(code>=30)].index(saved[code])+2 if code in present else 0 for code in OPS]


def controls(rows):
    for name,index,col in [('future',0,7),('stale',1,7),('files',7,5),('identity',14,2),('delete',17,3),('duplicate',25,6),
                           ('revision',2,8),('attachment',7,10),('saved_guard',25,12)]:
        bad = [r.copy() for r in rows]
        bad[index][col] ^= 1
        yield name, bad


def check(runner, spec, output, report):
    rows = list(measurements(output))

    def replay(name, log, reject=False):
        trace = spec/'EnvelopeTrace.tla'
        data = ',\n'.join(map(vector, log))
        trace.write_text(rf'''---- MODULE EnvelopeTrace ----
EXTENDS Envelope
VARIABLE i
Log == <<{data}>>
Start == Init /\ i=0
Disk == Obs \o s.rev \o <<IF 1 \in s.files THEN 1 ELSE 0, IF 2 \in s.files THEN 1 ELSE 0>>
            \o <<s.receipts[21],s.receipts[23],s.receipts[31],s.receipts[22],s.receipts[32]>>
Step == \/ i<Len(Log) /\ Action /\ Disk'=Log[i+1] /\ i'=i+1
        \/ UNCHANGED <<s,i>>
Missing == i#Len(Log)
====
''')
        (output/(name+'.tla')).write_text(trace.read_text())
        return bfs(runner,trace,'INIT Start\nNEXT Step\nINVARIANT Missing\n',output,name,None if reject else 'Missing')

    report['replay'] = replay('baseline',rows)
    report['negative'] = {}
    for name, bad in controls(rows):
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
