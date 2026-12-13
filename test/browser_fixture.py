"""Local-only browser fixture. Never inherit a workspace URL or production credentials."""
from contextlib import contextmanager, suppress
import os
from pathlib import Path
import signal
import socket
import subprocess
import time


def ports():
    with socket.socket() as backend, socket.socket() as proxy:
        for sock in (backend, proxy):
            sock.bind(('127.0.0.1', 0))
        return backend.getsockname()[1], proxy.getsockname()[1]


def stop(proc):
    try:
        os.killpg(proc.pid, signal.SIGTERM)
        proc.wait(timeout=8)
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.wait()
    except ProcessLookupError:
        proc.wait()


@contextmanager
def local_server(tmp, log_path, binary=None, *, tear=False):
    if not binary:
        binary = Path(tmp) / 'server'
        subprocess.run([os.getenv('ODIN_BIN', 'odin'), 'build', '.', f'-out:{binary}'], check=True)
    backend, proxy = ports()
    env = {k: v for k, v in os.environ.items() if not k.startswith('NRC_')}
    env.update(NRC_TEST_SERVER=str(binary.resolve()), NRC_TEST_BACKEND_PORT=str(backend),
               NRC_TEST_HTTP_PORT=str(proxy), TMPDIR=tmp)
    if tear:
        env.update(NRC_WORKSPACE_ACCESS='{"tear":{"owner":"alice@example.com"}}', NRC_TEAR_PORT=str(proxy))
    with log_path.open('w') as log:
        fixture = subprocess.Popen(['node', 'test/customer-workspace-dev.mjs'], env=env,
                                   stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
    completed = False
    try:
        deadline = time.monotonic() + 120
        for port in (backend, proxy):
            while True:
                if fixture.poll() is not None or time.monotonic() > deadline:
                    raise RuntimeError(f'Fixture unavailable: {log_path}')
                try:
                    with socket.create_connection(('127.0.0.1', port), timeout=1):
                        break
                except OSError:
                    time.sleep(.1)
        yield fixture, env
        if fixture.poll() is not None:
            raise RuntimeError(f'Fixture exited during tests: {log_path}')
        completed = True
    finally:
        # The proxy forwards SIGINT to Odin and waits for it to flush the store.
        fixture.terminate()
        try:
            code = fixture.wait(timeout=10)
        except subprocess.TimeoutExpired:
            code = None
        if code != 0 or not completed:
            # A dead proxy can leave its backend running in the same group.
            with suppress(ProcessLookupError):
                os.killpg(fixture.pid, signal.SIGKILL)
            fixture.wait()
            if completed:
                reason = 'timeout' if code is None else f'exit {code}'
                raise RuntimeError(f'Fixture shutdown failed ({reason}): {log_path}')
