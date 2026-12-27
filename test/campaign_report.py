"""Freeze Git-visible sources before a campaign and record the tested tree."""
from contextlib import contextmanager
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from time import monotonic


def pinned_hegel(root, source):
    # Share downloaded bytes only. The frozen helper owns the version and digest.
    env = dict(os.environ, HEGEL_CACHE_DIR=str(root / '.hegel'))
    env.pop('HEGEL_LIBHEGEL_PATH', None)
    return subprocess.check_output([str(source / 'test/fetch_libhegel.sh')],
                                   cwd=source, env=env, text=True).strip()


def snapshot_index(root, scratch, output=None):
    env = os.environ.copy()

    def git(*args):
        return subprocess.check_output(['git', *args], cwd=root, env=env).decode().strip()

    commit = git('rev-parse', 'HEAD')
    # Keep even the temporary blobs out of the developer's object store. Start
    # from the real index so previously added, now ignored files stay tracked.
    index = git('rev-parse', '--path-format=absolute', '--git-path', 'index')
    objects = git('rev-parse', '--path-format=absolute', '--git-path', 'objects')
    shutil.copy2(index, scratch / 'index')
    (scratch / 'objects').mkdir()
    env.update(GIT_INDEX_FILE=str(scratch / 'index'), GIT_OBJECT_DIRECTORY=str(scratch / 'objects'),
               GIT_ALTERNATE_OBJECT_DIRECTORIES=objects)
    git('add', '-A', '--', '.')
    tree = git('write-tree')
    if output is not None:
        with (output / 'source.patch').open('wb') as patch:
            subprocess.run(['git', 'diff', '--binary', '--full-index', '--no-ext-diff', '--no-textconv',
                            '--no-color', '--src-prefix=a/', '--dst-prefix=b/',
                            '--no-renames', commit, tree], cwd=root, env=env, stdout=patch, check=True)
    return commit, tree, env


def snapshot(root, work, output):
    commit, tree, env = snapshot_index(root, work.parent, output)
    subprocess.run(['git', 'checkout-index', '--all', f'--prefix={work}/'], cwd=root, env=env, check=True)
    return commit, tree


@contextmanager
def campaign_report(root, name, args):
    now = datetime.now(timezone.utc)
    started = monotonic()
    output = (args.output or root / '.amp/in/artifacts' / f'{name}-{now:%Y%m%dT%H%M%SZ}').resolve()
    output.mkdir(parents=True, exist_ok=False)
    print(f'Reports: {output}', flush=True)
    report = dict(campaign=name, started_at=now.isoformat(), status='incomplete',
                  options={k: v for k, v in vars(args).items() if k != 'output'})
    try:
        with tempfile.TemporaryDirectory(prefix=f'nrc-{name}-') as tmp:
            work = Path(tmp) / 'repo'
            report['commit'], report['tree'] = snapshot(root, work, output)
            print(f"Source tree: {report['tree']}", flush=True)
            yield work, output, report
    except KeyboardInterrupt:
        report['status'] = 'interrupted'
        raise
    except Exception as error:
        report.update(status='error', error=str(error))
        raise
    finally:
        report['duration_seconds'] = round(monotonic() - started, 3)
        (output / 'summary.json').write_text(json.dumps(report, indent=2, default=str) + '\n')
