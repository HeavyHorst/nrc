"""Crash evidence provenance checks without an Odin build or TLC."""
import hashlib
import json
from pathlib import Path
from subprocess import CompletedProcess
import tempfile
import unittest
from unittest.mock import patch

import crash_probes as crash


class CrashAuditTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        cwd = Path(tmp.name)
        self.folder = cwd/'traces'
        self.folder.mkdir()
        (cwd/'workspace.db').touch()
        (cwd/'workspace.db-shm').touch()
        wal = bytearray(32+24+512)
        wal[8:12] = (512).to_bytes(4, 'big')
        wal[36:40] = (12).to_bytes(4, 'big')
        (cwd/'workspace.db-wal').write_bytes(wal)

        def child(code, *points):
            return CompletedProcess([], code, 'runner\n', ''.join('NRC_CRASH '+p+'\n' for p in points))

        # Legacy retry writes a second task, so the two frozen snapshots differ.
        runs = [child(-9, '0 1', '1 56', '2 1', '3 0 1 1'),
                child(0, '6 1 1 0 1', '0 2', '1 56', '2 1', '3 0 2 1', '4 2', '5 2 1')]
        inspections = [dict(value=n, receipts=0, history=n, floor=n, history_floor=n) for n in (1, 1, 2, 2)]
        with patch.object(crash.subprocess, 'run', side_effect=runs), patch.object(crash, 'inspect_db', side_effect=inspections):
            crash.capture_one('child', {}, self.folder, 6, cwd)

    def test_capture_and_rebuild(self):
        crash.audit(self.folder, 6)
        lanes = [[json.loads(line) for line in (self.folder/f'6-{n}.ndjson').read_text().splitlines()] for n in range(3)]
        self.assertEqual([(e['job'], e['value']) for e in lanes[0] if e['op'] == 'sync'], [(1, 1), (2, 2)])
        self.assertEqual([(e['op'], e['value']) for e in lanes[1]], [('kill', 9), ('wal', 2), ('recover', 1), ('check', 2)])
        self.assertTrue(lanes[1][0]['unlocked'])
        self.assertTrue(lanes[2][0]['retry'])
        self.assertEqual(lanes[2][1]['value'], 2)
        self.assertEqual(sorted(e['start'] for lane in lanes for e in lane), list(range(15)))

    def test_missing_or_changed_artifacts(self):
        for path in list(self.folder.iterdir()):
            with self.subTest(path=path.name):
                original = path.read_bytes()
                path.unlink()
                with self.assertRaises(ValueError):
                    crash.audit(self.folder, 6)
                # A different positive commit marker still maps to the same WAL class.
                path.write_bytes(original.replace(b'"commit": 12', b'"commit": 13') if path.name == '6-wal.json' else b'{}\n')
                with self.assertRaises(ValueError):
                    crash.audit(self.folder, 6)
                path.write_bytes(original)

    def test_refreshed_hash_does_not_replace_observation_comparison(self):
        receipt = self.folder/'6-originals.json'
        originals = json.loads(receipt.read_text())
        for suffix, before, after in [('1.log', '3 0 1 1', '3 0 2 1'), ('2.log', '6 1 1 0 1', '6 1 1 0 0'),
                                      ('1-sync.json', '"history": 1', '"history": 0'),
                                      ('2-sync.json', '"floor": 2', '"floor": 1'),
                                      ('parent.json', 'true', 'false'), ('parent.json', '"value": 1', '"value": 0'),
                                      ('parent.json', '"value": 2', '"value": 1')]:
            with self.subTest(suffix=suffix, before=before):
                path = self.folder/f'6-{suffix}'
                text = path.read_text()
                path.write_text(text.replace(before, after))
                receipt.write_text(json.dumps({**originals, path.name: hashlib.sha256(path.read_bytes()).hexdigest()}))
                with self.assertRaisesRegex(ValueError, 'crash lane'):
                    crash.audit(self.folder, 6)
                path.write_text(text)

    def test_invalid_exits_bits_and_wal(self):
        for generation, text in [(1, 'NRC_CRASH 0 1\nreturncode=0\n'), (2, 'NRC_CRASH 6 1 1 0 1\nreturncode=-9\n'),
                                 (2, 'NRC_CRASH 6 1 1 0 2\nreturncode=0\n')]:
            with self.assertRaises(ValueError):
                crash.child_samples(text, generation)
        self.assertEqual([crash.wal_class({'bytes': n}) for n in (0, 56)], [0, 1])
        for size, marker in [(568, 0), (567, 1)]:
            with self.assertRaises(ValueError):
                crash.wal_class(dict(bytes=size, page=512, commit=marker))
