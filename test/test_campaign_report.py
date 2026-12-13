"""Verify campaign isolation and reconstruction with real Git objects."""
from argparse import Namespace
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from campaign_report import campaign_report, pinned_hegel


class CampaignReportTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name) / 'source'
        self.root.mkdir()
        self.args = Namespace(output=self.root.parent / 'results', seed=17)
        self.git('init', '-q')
        (self.root / '.gitignore').write_text('ignored\n')
        (self.root / 'old').write_text('original')
        self.git('add', '.')
        self.git('-c', 'user.name=Test', '-c', 'user.email=test@example.invalid',
                 'commit', '-qm', 'baseline')

    def git(self, *args, cwd=None):
        return subprocess.check_output(['git', *args], cwd=cwd or self.root, text=True).strip()

    def test_hegel_pin_comes_from_snapshot_even_after_helper_changes(self):
        helper = self.root / 'test/fetch_libhegel.sh'
        helper.parent.mkdir()
        helper.write_text('#!/bin/sh\ntest -z "$HEGEL_LIBHEGEL_PATH" || exit 1\necho "$HEGEL_CACHE_DIR/frozen"\n')
        helper.chmod(0o755)
        with campaign_report(self.root, 'test', self.args) as (work, _, _):
            helper.write_text('#!/bin/sh\necho changed\n')
            with patch.dict(os.environ, HEGEL_LIBHEGEL_PATH='override'):
                self.assertEqual(pinned_hegel(self.root, work), str(self.root / '.hegel/frozen'))

    def test_rebuild_dirty_tree_without_touching_index(self):
        (self.root / 'old').unlink()
        script = self.root / 'new script'
        script.write_text('staged')
        script.chmod(0o755)
        self.git('add', '.')
        index = self.git('write-tree')
        script.write_text('working copy')
        (self.root / 'link').symlink_to(script.name)
        (self.root / 'binary').write_bytes(b'\x00\xff')
        (self.root / 'ignored').write_text('private')
        with campaign_report(self.root, 'test', self.args) as (work, output, report):
            script.write_text('later edit')
            self.assertEqual((work / 'link').read_text(), 'working copy')
            self.assertFalse((work / 'ignored').exists())
            self.assertFalse((work / 'old').exists())
            report['status'] = 'passed'
        self.assertFalse(work.exists())
        self.assertEqual(self.git('write-tree'), index)
        self.assertEqual(script.read_text(), 'later edit')
        saved = json.loads((output / 'summary.json').read_text())
        self.assertEqual(saved['options'], {'seed': 17})
        self.assertEqual(saved['status'], 'passed')
        replay = self.root.parent / 'replay'
        self.git('clone', '-q', '.', str(replay))
        self.assertEqual(self.git('rev-parse', 'HEAD', cwd=replay), saved['commit'])
        self.git('apply', '--index', str(output / 'source.patch'), cwd=replay)
        self.assertEqual(self.git('write-tree', cwd=replay), saved['tree'])
        self.assertEqual((replay / 'binary').read_bytes(), b'\x00\xff')
        self.assertTrue((replay / 'link').is_symlink())
        self.assertTrue((replay / script.name).stat().st_mode & 0o111)

    def test_clean_tree_report_survives_setup_failure(self):
        with self.assertRaisesRegex(RuntimeError, 'fixture'):
            with campaign_report(self.root, 'test', self.args) as (work, output, report):
                raise RuntimeError('fixture failed')
        saved = json.loads((output / 'summary.json').read_text())
        self.assertEqual(saved['status'], 'error')
        self.assertEqual(saved['tree'], self.git('rev-parse', 'HEAD^{tree}'))
        self.assertEqual((output / 'source.patch').read_bytes(), b'')
        self.assertFalse(work.exists())
