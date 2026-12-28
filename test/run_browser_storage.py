"""Exercise browser journals through the publication proxy and offline collector on Linux."""
import argparse
from contextlib import suppress
import json
import os
from pathlib import Path
import signal
import subprocess

import recovery_evidence
from browser_fixture import ports
from campaign_report import campaign_report
from interval_replay import check_intervals
from run_browser_recovery import ROOT
from run_cli_recovery import check
from run_mutation_audit import mutate
from run_proxy_gc import instrument


# Slots are the journal's File key, the independent CLI key and the journal's
# edge key. The fresh shard has just the company before the original upload.
MODEL = r'''
Initial == <<@INITIAL@>>
Apply(v,e) ==
    IF e[1] = 4 THEN IF v = <<e[5],e[6],e[7]>> THEN {v} ELSE {}
    ELSE LET k == IF e[1] = 3 THEN 2 ELSE IF e[4] = 30 THEN 1 ELSE 3
             fresh == IF k = 3 THEN 1 ELSE 2 + Cardinality({i \in 1..2 : v[i] # 0})
             id == IF v[k] = 0 THEN fresh ELSE v[k]
         IN IF /\ (IF k = 3 THEN v[1] # 0 /\ e[5] = v[1] ELSE e[5] = 0)
               /\ e[6] = id
               /\ e[7] = (IF v[k] = 0 THEN 0 ELSE 1)
            THEN {[v EXCEPT ![k] = id]} ELSE {}
Accept(v) == v = <<@FINAL@>>
'''


def check_history(runner, spec, output, report, cut, peer, company, initial, final, events):
    name = f'BrowserStorageC{cut}P{peer}'
    if company != 1 or initial != [2 if cut >= 2 else 0, 0, int(cut == 3)]:
        raise ValueError(f'{name}: unexpected starting shard')
    writes = [30] if cut == 3 else [30, 40]
    reads = 1 + int(cut != 3) + int(peer != 1)
    expected = {1: writes, 2: writes, 3: [30], 4: [0] * reads}
    if len(events) != sum(map(len, expected.values())) or any(
            [e[3] for e in events if e[0] == owner] != ops for owner, ops in expected.items()):
        raise ValueError(f'{name}: incomplete RPC or checkpoint history')
    model = MODEL.replace('@INITIAL@', ','.join(map(str, initial))).replace('@FINAL@', ','.join(map(str, final)))
    replay = [e.copy() for e in events]
    next(e for e in replay if e[0] == 1)[6] ^= 1
    wrong_id = [e.copy() for e in events]
    next(e for e in wrong_id if e[0] == 2)[5] += 1
    # Only move the CLI interval: the first SQLite read must now see the
    # opposite CLI visibility. Both browser calls still overlap each other.
    reversed_time = [e.copy() for e in events]
    cli = next(e for e in reversed_time if e[0] == 3)
    read = next(e for e in reversed_time if e[0] == 4)
    cli[1:3] = [read[2]+1, read[2]+2] if read[5] else [read[1]-2, read[1]-1]
    reversed_time.sort(key=lambda e: e[1])
    check_intervals(runner, spec, output, report, name, events, model,
                    {'Replay': replay, 'Result': wrong_id, 'Time': reversed_time})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    with campaign_report(ROOT, 'browser-storage', parser.parse_args()) as (work, output, report):
        spec = work / 'test/model_check/browser_recovery/spec'
        runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'], cwd=work, text=True).strip()
        (work / 'node_modules').symlink_to(ROOT / 'node_modules', target_is_directory=True)
        tools = work.parent
        subprocess.run([os.getenv('ODIN_BIN', 'odin'), 'build', '.', f'-out:{tools}/server'], cwd=work, check=True)
        subprocess.run(['go', 'build', '-o', tools/'nrc', './cmd/nrc'], cwd=work/'cli', check=True)
        instrument(work)
        env = {k: v for k, v in os.environ.items() if not k.startswith('NRC_')}
        def probe(name, *args):
            command = ['node', str(spec.parent/'storage.mjs'), *map(str, ports()), *args]
            with (output/name).open('w') as log, subprocess.Popen(command, cwd=tools, env=env,
                    stdout=log, stderr=subprocess.STDOUT, start_new_session=True) as process:
                try:
                    return process.wait(timeout=120 if args else 600)
                finally:
                    with suppress(ProcessLookupError):
                        os.killpg(process.pid, signal.SIGKILL)

        if probe('browser.log') != 0:
            raise RuntimeError('Browser storage probe failed: see browser.log')
        for file in ('original.json', 'steps.json'):
            (output/file).write_bytes((tools/file).read_bytes())
        report['recovery_evidence'] = recovery_evidence.match('browser_storage', runner, spec, output)
        (output/'BrowserStorage.json').write_bytes((tools/'rows.json').read_bytes())
        check(runner, spec, output, report, 'BrowserStorage')
        histories = json.loads((tools/'intervals.json').read_text())
        if [(h['cut'], h['peer']) for h in histories] != [(c, p) for c in (1, 2, 3) for p in (1, 2, 3) if (c, p) != (3, 3)]:
            raise ValueError('Missing browser storage histories')
        for history in histories:
            check_history(runner, spec, output, report, **history)
        client = work/'client/files.js'
        original = client.read_text()
        client.write_text(mutate(original, dict(name='ordinary-head',
                          old='headers: { "X-NRC-Confirm-Upload": "1" },', new='')))
        code = probe('ordinary-head.log', '--ordinary-head')
        if code != 1 or 'confirm-file: expected 500, got 200' not in (output/'ordinary-head.log').read_text():
            raise RuntimeError('Missing ordinary HEAD counterexample')
        client.write_text(mutate(original, dict(name='early-clear', old='createdId = BigInt(detail.assetId ?? detail.asset?.assetId);',
                          new='localStorage.removeItem(key); createdId = BigInt(detail.assetId ?? detail.asset?.assetId);')))
        code = probe('early-clear.log', '--early-clear')
        if code != 1 or 'premature journal cleanup' not in (output/'early-clear.log').read_text():
            raise RuntimeError('Missing premature journal cleanup counterexample')
        report.update(status='passed', client_mutants=['ordinary HEAD returned 200 instead of 500',
                                                       'journal removed before link'])


if __name__ == '__main__':
    main()
