"""Check the E2E inventory and run local browser suites from the repository root."""
import argparse
from collections import Counter
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import threading

from browser_fixture import local_server, stop

ROOT = Path(__file__).resolve().parents[1]
INVENTORY = ROOT / 'test/browser-tests.txt'


class StaticClient(SimpleHTTPRequestHandler):
    def log_request(self, code='-', size='-'):
        if int(code) >= 400:
            super().log_request(code, size)


def inventory(lines, files):
    groups = {key: [] for key in ('regular', 'static', 'fixture', 'extended', 'external')}
    for line in lines:
        entry, _, reason = line.partition('#')
        if not entry.strip():
            continue
        group, path = entry.split()
        if group not in groups:
            raise ValueError(f'Unknown browser tier: {group}')
        if group in ('extended', 'external') and not reason.strip():
            raise ValueError(f'Missing opt-in reason: {path}')
        groups[group].append(path)
    counts = Counter(path for paths in groups.values() for path in paths)
    problems = []
    for path in sorted(files | counts.keys()):
        if path not in files:
            problems.append(f'missing file: {path}')
        elif counts[path] != 1:
            problems.append(f'{counts[path]} entries for {path} (expected 1)')
    if problems:
        raise ValueError(f'Update {INVENTORY.name}:\n' + '\n'.join(problems))
    return groups


def run(paths, env):
    for path in paths:
        print(f'==> node {path}', flush=True)
        proc = subprocess.Popen(['node', path], env=env, start_new_session=True)
        try:
            code = proc.wait(timeout=300)
            if code:
                raise SystemExit(f'{path} failed (exit {code})')
        finally:
            stop(proc)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true', help='only verify inventory completeness')
    parser.add_argument('--server', type=Path, help='reuse a local Odin build')
    args = parser.parse_args()
    binary = args.server.resolve(strict=True) if args.server else None
    os.chdir(ROOT)
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    files = subprocess.check_output(['git', 'ls-files', '-co', '--exclude-standard', '-z', '*.e2e.mjs'])
    groups = inventory(INVENTORY.read_text().splitlines(), {p for p in os.fsdecode(files).split('\0') if p and Path(p).is_file()})
    for tier, paths in groups.items():
        print(f'{tier}: {len(paths)}', flush=True)
    if args.check:
        return
    env = {k: v for k, v in os.environ.items() if not k.startswith('NRC_')}
    run(groups['regular'], env)
    with ThreadingHTTPServer(('127.0.0.1', 0), partial(StaticClient, directory='client')) as http:
        threading.Thread(target=http.serve_forever, daemon=True).start()
        try:
            run(groups['static'], dict(env, NRC_CLIENT_URL=f'http://127.0.0.1:{http.server_port}'))
        finally:
            http.shutdown()
    with tempfile.TemporaryDirectory(prefix='nrc-browser-') as tmp:
        log = Path(tmp) / 'fixture.log'
        try:
            with local_server(tmp, log, binary) as (_, fixture_env):
                url = 'http://127.0.0.1:' + fixture_env['NRC_TEST_HTTP_PORT']
                run(groups['fixture'], dict(env, NRC_CLIENT_URL=url, NRC_CUSTOMERS_TEST_URL=url,
                    NRC_TICKETS_TEST_URL=url, NRC_NOTIFICATION_TEST_URL=url,
                    NRC_WORKSPACE_TEST_URL=url, NRC_WORK_ORDER_TEST_URL=url))
        except BaseException:
            if log.exists():
                print(log.read_text()[-4000:])
            raise


if __name__ == '__main__':
    main()
