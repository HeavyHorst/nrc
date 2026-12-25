"""Exercise browser journals through the publication proxy and offline collector on Linux."""
import argparse
from contextlib import suppress
import os
from pathlib import Path
import signal
import subprocess

from browser_fixture import ports
from campaign_report import campaign_report
from run_browser_recovery import ROOT
from run_cli_recovery import check
from run_mutation_audit import mutate
from run_proxy_gc import instrument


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
        (output/'BrowserStorage.json').write_bytes((tools/'rows.json').read_bytes())
        check(runner, spec, output, report, 'BrowserStorage')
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
