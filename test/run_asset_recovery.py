"""Capture and replay real server crash cuts before checking repeated retries."""
import argparse
import json
import os
from pathlib import Path
import subprocess

import recovery_evidence
from campaign_report import campaign_report
from model_hunts import bfs
from run_mutation_audit import mutate

ROOT = Path(__file__).resolve().parents[1]
FIELDS = ['recovered', 'recovered_receipts', 'final', 'final_receipts', 'history', 'id', 'replay']
CFG = 'INIT Init\nNEXT Next\n'


def replay(runner, spec, output):
    results = {}
    for name in ('before', 'after', 'legacy'):
        trace = json.loads((output / 'traces' / (name + '.json')).read_text())
        if set(trace) != set(FIELDS) or any(type(v) is not int or v < 0 for v in trace.values()):
            raise ValueError(trace)
        values = ','.join(str(trace[k]) for k in FIELDS)
        module = spec / 'Trace.tla'
        module.write_text(f'''---- MODULE Trace ----
EXTENDS MC
TraceInit == Init /\\ s.keyed = {str(name != 'legacy').upper()}
TraceNext == IF s.crashes = 0 THEN
                 Lookup \\/ (IF s.phase = "{('pending' if name == 'before' else 'committed')}" THEN Kill ELSE Commit)
             ELSE Lookup \\/ Commit \\/ Receive \\/ (s.phase = "done" /\\ UNCHANGED s)
Observed == <<s.recovered,s.prior,s.rows,s.receipts,s.history,s.id,s.hit>>
Missing == ~(s.phase = "done" /\\ Observed = <<{values}>>)
====
''')
        (output / (name + '.tla')).write_text(module.read_text())
        cfg = 'INIT TraceInit\nNEXT TraceNext\nINVARIANT Missing\n'
        results[name] = bfs(runner, module, cfg, output, name, 'Missing')
    return results


def replay_writes(runner, spec, output):
    rows = json.loads((output / 'traces/writes.json').read_text())
    if len(rows) != 20 or any(type(n) is not int or n < 0 for row in rows for n in row):
        raise ValueError(rows)
    observations = ',\n'.join('<<'+','.join(map(str, row))+'>>' for row in rows)
    module = spec / 'WriteTrace.tla'
    module.write_text(f'''---- MODULE WriteTrace ----
EXTENDS Writes
VARIABLE cursor
Log == <<{observations}>>
Start == Init /\\ cursor = 0
Advance == (cursor < Len(Log) /\\ Next /\\ Observation' = Log[cursor+1] /\\ cursor' = cursor+1)
           \\/ (cursor = Len(Log) /\\ UNCHANGED <<s,cursor>>)
Missing == cursor # Len(Log)
====
''')
    (output / module.name).write_text(module.read_text())
    result = bfs(runner, module, 'INIT Start\nNEXT Advance\nINVARIANT Missing\n', output, 'writes', 'Missing')
    if result['witness_steps'] != len(rows):
        raise RuntimeError('Incomplete mixed-write trace')
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', required=True, type=Path)
    with campaign_report(ROOT, 'asset-recovery', parser.parse_args()) as (work, output, report):
        spec = work / 'test/model_check/asset_recovery/spec'
        runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'], cwd=work, text=True).strip()
        subprocess.run(['go', 'test', '-count=1', '-v', '-run', '^TestOperation', '.'], cwd=work/'test/e2e',
                       env=dict(os.environ, NRC_OPERATION_TRACE_DIR=str(output/'traces')), check=True)
        report['recovery_evidence'] = recovery_evidence.match('asset_recovery', runner, spec, output)
        report['replays'] = replay(runner, spec, output)
        report['replays']['writes'] = replay_writes(runner, spec, output)
        writes = spec / 'Writes.tla'
        report['mixed'] = bfs(runner, writes, CFG+'INVARIANTS Balance Identity\n', output, 'mixed')
        report['late'] = bfs(runner, writes, CFG+'INVARIANT NoLateComment\n', output, 'late', 'NoLateComment')
        original = writes.read_text()
        writes.write_text(mutate(original, dict(name='wrong_id', old='s.receipts[i]', new='s.receipts[N]')))
        report['wrong_id'] = bfs(runner, writes, CFG+'INVARIANT Identity\n', output, 'wrong_id', 'Identity')
        module = spec / 'MC.tla'
        report['search'] = bfs(runner, module, CFG+'INVARIANTS Atomic Once Ack\n', output, 'search')
        witness = 'NoHitAfterTwoCrashes'
        report['premise'] = bfs(runner, module, CFG+'INVARIANT '+witness+'\n', output, 'reach', witness)
        original = module.read_text()
        report['mutants'] = {}
        for inv, old, new in [('Atomic', '1-s.hit', '1'), ('Once', '!.hit = s.receipts', '!.hit = 0')]:
            source = mutate(original, dict(name=inv, old=old, new=new))
            if inv == 'Once':
                source = mutate(source, dict(name=inv, old='IF s.receipts = 0 THEN s.rows+1 ELSE s.receipts', new='s.rows+1'))
            module.write_text(source)
            report['mutants'][inv] = bfs(runner, module, CFG+'INVARIANT '+inv+'\n', output, inv, inv)
        report['status'] = 'passed'


if __name__ == '__main__':
    main()
