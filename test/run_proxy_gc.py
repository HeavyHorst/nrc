"""Build the proxy with publication barriers only in a frozen campaign tree."""
import argparse
import os
import shutil
import subprocess
from pathlib import Path

from campaign_report import campaign_report
from run_browser_recovery import ROOT
from run_cli_recovery import check
from run_mutation_audit import mutate


def instrument(work):
    gc = work / 'attachment_gc.odin'
    gc.write_text(mutate(gc.read_text(), dict(name='after staging rename', old='moved = true', new='''
        if os.get_env_alloc("NRC_STOP_STAGING", context.allocator) == "1" {
            for { _ = linux.kill(linux.getpid(), .SIGSTOP) }
        }
        moved = true''')))
    proxy = work / 'services/auth/tailscale-proxy'
    source = proxy / 'main.go'
    text = source.read_text()
    for stage, anchor in [('temp', 'return os.Rename(f.Name(), path)'),
                          ('blob', 'if err := recordFileWorkspace(fileID, workspace); err != nil {'),
                          ('grant', '// Log upload')]:
        hook = f'publicationBarrier("{stage}")'
        if stage == 'temp':
            hook = 'if filepath.Dir(path) == fileStoragePath { ' + hook + ' } else { publicationBarrier("grant-temp") }'
        text = mutate(text, dict(name=stage, old=anchor, new=hook+'\n\t'+anchor))
    source.write_text(text)
    shutil.copyfile(work/'test/model_check/cli_recovery/proxy_test.go.in', proxy/'publication_test.go')
    binary = work.parent/'publication-proxy'
    subprocess.run(['go', 'test', '-c', '-o', binary, '.'], cwd=proxy, check=True)
    return binary


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    with campaign_report(ROOT, 'proxy-gc', parser.parse_args()) as (work, output, report):
        binary = instrument(work)
        runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'], cwd=work, text=True).strip()
        subprocess.run(['go', 'test', '-race', '-count=1', '-run', '^TestProxyGC$', '-v', '.'],
                       cwd=work/'test/e2e', check=True, env=dict(os.environ,
                       NRC_OPERATION_TRACE_DIR=str(output), NRC_PUBLICATION_PROXY=str(binary)))
        report['staging'] = {}
        check(runner, work/'test/model_check/cli_recovery/spec', output, report['staging'], 'Staging')
        check(runner, work/'test/model_check/cli_recovery/spec', output, report, 'ProxyGC')
        report['status'] = 'passed'
