"""Build the proxy with publication barriers only in a frozen campaign tree."""
import argparse
import os
import shutil
import subprocess
from pathlib import Path

import durable_upload
import gc_crashes
from campaign_report import campaign_report
from run_browser_recovery import ROOT
from run_cli_recovery import check
from run_mutation_audit import mutate
from run_proxy_gc_model import proxy_trace
from storage_evidence import match


def instrument(work):
    gc = work / 'attachment_gc.odin'
    gc.write_text(mutate(gc.read_text(), dict(name='after staging rename', old='moved = true', new='''
        if os.get_env_alloc("NRC_STOP_STAGING", context.allocator) == "1" {
            for { _ = linux.kill(linux.getpid(), .SIGSTOP) }
        }
        moved = true''')))
    proxy = work / 'services/auth/tailscale-proxy'
    source = proxy / 'main.go'
    text = mutate(source.read_text(), dict(name='confirm-directory', old='return dir.Sync()',
                  new='if os.Getenv("CUT") == "confirm-directory" && dir.Name() == fileStoragePath { return syscall.EIO }; return dir.Sync()'))
    text = mutate(text, dict(name='confirm-file', old='if file.Sync() != nil ||', new='''if func() error {
        if os.Getenv("CUT") == "confirm-file" && file.Name() == filepath.Join(fileStoragePath, fileID) {
            return syscall.EIO
        }
        return file.Sync()
    }() != nil ||'''))
    for stage, anchor in [('temp', 'if err := os.Rename(f.Name(), path); err != nil {'),
                          ('renamed', 'return syncUploadDirectory(dir)\n}'),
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
        runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'], cwd=work, text=True).strip()
        spec = work/'test/model_check/cli_recovery/spec'
        durable_upload.collect(work, output)
        gc_crashes.collect(work, output)
        binary = instrument(work)
        cli = work/'cli/cmd/nrc/recovery.go'
        anchor = 'var resp *protocol.Message\n\tif p.Revision != 0'
        cli.write_text(mutate(cli.read_text(), dict(name='pending before submit', old=anchor, new='''
        if path := os.Getenv("MEASURE_PENDING"); path != "" {
            if err := os.WriteFile(path, nil, 0600); err != nil { panic(err) }
            var release [1]byte
            if _, err := os.Stdin.Read(release[:]); err != nil { panic(err) }
        }
        ''' + anchor)))
        subprocess.run(['go', 'test', '-race', '-timeout=20m', '-count=1', '-run', '^TestProxyGC$', '-v', '.'],
                       cwd=work/'test/e2e', check=True, env=dict(os.environ,
                       NRC_OPERATION_TRACE_DIR=str(output), NRC_PUBLICATION_PROXY=str(binary)))
        for family in ('DurableUpload', 'GCCrashes', 'StorageRetry', 'Staging'):
            results = report['staging' if family == 'Staging' else family] = {}
            check(runner, spec, output, results, family)
        check(runner, spec, output, report, 'ProxyGC')
        match('proxy_gc', runner, spec, output, report, proxy_trace)
        report['status'] = 'passed'
