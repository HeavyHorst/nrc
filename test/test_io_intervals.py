"""Linux socket evidence must be independent of the serial callback lanes."""
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import io_intervals as io
from interval_replay import CONFIG, inputs


def close_report(folder):
    traces = folder/'traces'
    traces.mkdir()
    rows = [[10, 20, 30, 3, 2, 0], [11, 10, 40, 2, 0, 0]]
    (traces/'0-io.json').write_text(json.dumps(rows))
    (traces/'0-0.ndjson').write_text(json.dumps(dict(op='detach', start=20, stop=31, job=2)))
    evidence = dict(rows=rows, pairs=1, overlaps=1, order=[1, 2], negative={})
    cwd = '/tmp/repo/test/model_check/close_reuse/spec'
    args = io.observations(traces, 'close_reuse', 0, 'late_data')
    for pid, (control, label, module, _, _) in enumerate(inputs('late_data', *args), 101):
        (folder/(label+'.tla')).write_text(module)
        (folder/(label+'.cfg')).write_text(CONFIG)
        code = 0 if control else 12
        paths = dict(log='/original/'+label+'.log', receipt='/original/'+label+'.log.run.json')
        (folder/(label+'.runner')).write_text(json.dumps(paths)+'\n'+json.dumps(dict(paths, exit_code=code)))
        command = ['java', '-Xmx256m', '-cp', 'tlc.jar', 'tlc2.TLC', '-workers', '1', '-dumptrace', 'json',
                   paths['log']+'.trace.json', '-config', '/original/'+label+'.cfg', 'IntervalTrace.tla']
        (folder/(label+'.log.run.json')).write_text(json.dumps(dict(command=command, exit_code=code, pid=pid, cwd=cwd)))
        log = f'[pid: {pid}]\nParsing file {cwd}/IntervalTrace.tla\n'
        if control:
            log += ('Model checking completed. No error has been found.\n1 distinct states found, 0 states left on queue.\n'
                    'The depth of the complete state graph search is 1.\n')
            evidence['negative'][control] = dict(distinct=1, depth=1, exhausted=True)
        else:
            states = [[i+1, dict(chosen=i, pendingCalls=list(range(i+1, 3)), currentState=s)]
                      for i, s in enumerate([[], [0, 0], [0]])]
            action = dict(name='AdvanceTrace', location=dict(module='IntervalTrace'))
            edges = [[a, action, b] for a, b in zip(states, states[1:])]
            witness = dict(vars=['pendingCalls', 'currentState', 'chosen'], counterexample=dict(state=states, action=edges))
            (folder/(label+'.log.trace.json')).write_text(json.dumps(witness))
            log += 'Error: Invariant Missing is violated.\n'+''.join(f'/\\ chosen = {i}\n' for i in range(3))
            log += 'CounterExample written: '+paths['log']+'.trace.json\n'
        (folder/(label+'.log')).write_text(log+'Finished in 00s\n')
    return {'late_data': evidence}


class SocketIntervals(unittest.TestCase):
    def test_archive_requires_each_artifact_and_rejects_substitutions(self):
        with tempfile.TemporaryDirectory() as d:
            folder = Path(d)
            args = (folder, 'close_reuse', ['late_data'], close_report(folder))
            io.recheck(*args)
            summary = args[-1]['late_data']['negative']['owner']
            summary['depth'] += 1
            with self.assertRaisesRegex(ValueError, 'negative interval search'):
                io.recheck(*args)
            summary['depth'] -= 1
            for file in list(folder.rglob('*')):
                if file.is_file():
                    saved = file.read_bytes()
                    file.unlink()
                    with self.subTest(file=file.name), self.assertRaises(FileNotFoundError):
                        io.recheck(*args)
                    file.write_bytes(saved)
            for suffix in ['.tla', '.log', '.log.run.json', '.runner']:
                target = folder/('interval_late_data_peer'+suffix)
                saved = target.read_bytes()
                target.write_bytes((folder/('interval_late_data_owner'+suffix)).read_bytes())
                with self.subTest(suffix=suffix), self.assertRaises(ValueError):
                    io.recheck(*args)
                target.write_bytes(saved)
            witness = folder/'interval_late_data.log.trace.json'
            witness.write_text(witness.read_text().replace('[0, 0]', '[1, 42]'))
            with self.assertRaisesRegex(ValueError, 'witness state'):
                io.recheck(*args)

    def test_distinct_threads_and_strict_overlap(self):
        owner = [101, 20, 30, 1, 1, 42]
        for tid, start, stop in [(101, 10, 40), (102, 10, 20), (102, 30, 40), (102, 24, 24)]:
            with self.subTest(tid=tid, start=start), self.assertRaises(ValueError):
                io.validate_rows('duplex', 'single', [owner, [tid, start, stop, 2, 1, 42]])
        io.validate_rows('duplex', 'single', [owner, [102, 10, 21, 2, 1, 42]], [1, 2])

    def test_eof_requires_detach_and_old_generation_pins(self):
        rows = [[10, 20, 30, 3, 3, 0], [11, 10, 40, 2, 0, 0]]
        io.validate_rows('close_reuse', 'extra_pin', rows, [1, 2])
        with self.assertRaises(ValueError):
            io.validate_rows('close_reuse', 'pending', rows)
        with self.assertRaises(ValueError):
            io.validate_rows('close_reuse', 'extra_pin', rows, [2, 1])
        rows[1][4] = 1
        with self.assertRaises(ValueError):
            io.validate_rows('close_reuse', 'extra_pin', rows)

    def test_recovery_binds_receive_to_selected_cqe(self):
        rows = [[10, 20, 50, 2, 1, 41], [11, 30, 40, 1, 1, 41]]
        io.validate_rows('recovery', 'cancel_error', rows, [2, 1])
        with self.assertRaises(ValueError):
            io.validate_rows('recovery', 'retry', rows)
        with tempfile.TemporaryDirectory() as d, patch.object(io, 'check_intervals') as replay:
            path = Path(d)
            (path/'1-io.json').write_text(json.dumps(rows))
            (path/'1-1.ndjson').write_text(json.dumps(dict(op='submit', job=1, start=15, stop=25)))
            for end in (50, 51):
                (path/'1-0.ndjson').write_text(json.dumps(dict(op='first', job=1, start=end)))
                if end == 51:
                    with self.assertRaisesRegex(ValueError, 'owner history'):
                        io.check(None, path, path, {}, path, 'recovery', 1, 'cancel_error')
                    continue
                io.check(None, path, path, {}, path, 'recovery', 1, 'cancel_error')
            replay.assert_called_once()
            history, _, bad = replay.call_args.args[-3:]
            self.assertEqual(history, rows)
            self.assertEqual(set(bad), {'time', 'owner', 'peer'})
            self.assertEqual(bad['time'][1][1:3], [50, 60])
            self.assertEqual(bad['owner'][0][4], 0)
            self.assertNotEqual(bad['peer'][1][5], 41)
