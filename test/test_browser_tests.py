from pathlib import Path
import signal
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from browser_fixture import local_server
from run_browser_tests import inventory


class BrowserFixtureTests(unittest.TestCase):
    def test_shutdown_failure_cleans_group_and_preserves_original_error(self):
        for exit_code, error in [(7, 'exit 7'), (subprocess.TimeoutExpired('node', 10), 'timeout'),
                                 (0, 'exited during tests'), (9, 'original failure')]:
            with self.subTest(error=error), tempfile.TemporaryDirectory() as tmp, \
                    patch('browser_fixture.subprocess.Popen') as popen, patch('browser_fixture.os.killpg') as kill, \
                    patch('browser_fixture.socket.create_connection'):
                proc = popen.return_value
                proc.poll.side_effect = [None, None, 0 if exit_code == 0 else None]
                proc.wait.side_effect = [exit_code, -9]
                with self.assertRaisesRegex(RuntimeError, error):
                    with local_server(tmp, Path(tmp) / 'fixture.log', Path('server')):
                        if error == 'original failure':
                            raise RuntimeError(error)
                kill.assert_called_once_with(proc.pid, signal.SIGKILL)

    def test_proxy_reports_backend_signal_during_shutdown(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / 'backend'
            binary.write_text('''#!/usr/bin/env python3
import os, signal, socket
signal.signal(signal.SIGINT, lambda *_: os.kill(os.getpid(), signal.SIGTERM))
sock = socket.socket()
sock.bind(('127.0.0.1', int(os.environ['NRC_PORT'])))
sock.listen()
signal.pause()
''')
            binary.chmod(0o755)
            log = Path(tmp) / 'fixture.log'
            with self.assertRaisesRegex(RuntimeError, 'shutdown failed'):
                with local_server(tmp, log, binary):
                    pass
            self.assertIn('SIGTERM', log.read_text())


class BrowserInventoryTests(unittest.TestCase):
    def test_local_order_and_documented_exceptions(self):
        groups = inventory(['# client', 'fixture b.e2e.mjs', 'fixture a.e2e.mjs',
                            'external c.e2e.mjs # needs Nginx'],
                           {'a.e2e.mjs', 'b.e2e.mjs', 'c.e2e.mjs'})
        self.assertEqual(groups['fixture'], ['b.e2e.mjs', 'a.e2e.mjs'])
        self.assertEqual(groups['external'], ['c.e2e.mjs'])

    def test_incomplete_or_ambiguous_inventory_fails(self):
        for entries, error in [([], '0 entries'), (['regular x', 'static x'], '2 entries'),
                               (['fixture x', 'regular gone'], 'missing file: gone'),
                               (['extended x # '], 'Missing opt-in reason'),
                               (['external x'], 'Missing opt-in reason'),
                               (['skip x'], 'Unknown browser tier')]:
            with self.subTest(entries=entries), self.assertRaisesRegex(ValueError, error):
                inventory(entries, {'x'})
