#!/usr/bin/env python3
"""Compare a Git revision with the working tree using the same benchmark code."""
import argparse
import csv
import math
import os
from pathlib import Path
import platform
import shutil
from statistics import median
import subprocess
import tempfile

from campaign_report import campaign_report

ROOT = Path(__file__).resolve().parents[1]
SIZES = (1000, 10000, 100000)
SUITES = {'tasks': 'TASKS', 'task_writes': 'TASK_WRITES', 'assets_history': 'ASSETS_HISTORY',
          'graph_queries': 'GRAPH', 'slice_register': 'SLICE_REGISTER',
          'monitoring': 'MONITORING', 'workspace': 'WORKSPACE'}
CASES = [('SQLITE_TASKS', 'query_CreatedAt_desc_first'), ('SQLITE_TASKS', 'tasks_by_ids_8_full'),
         ('SQLITE_ASSETS_HISTORY', 'tag_first'), ('SQLITE_SLICE_REGISTER', 'first'),
         ('SQLITE_GRAPH', 'bfs'), ('SQLITE_MONITORING', 'history_first'),
         ('SQLITE_WORKSPACE', 'overview'), ('SQLITE_TASKS', 'put_replace')]
WARNING_PERCENT = 15


def measurements(log, limit):
    expected = {(suite, case, n) for suite, case in CASES for n in SIZES if n <= limit}
    expected.add(('FANOUT', 'enqueue', 1000))
    values = {}
    for line in log.splitlines():
        if not line.startswith(('SQLITE_', 'FANOUT,')):
            continue
        suite, case, size, *dimensions, rounds, elapsed = line.split(',')
        n, rounds, elapsed = int(size), int(rounds), int(elapsed)
        key = suite, case, n
        extra = {'SQLITE_GRAPH': [str(n + 548)], 'SQLITE_ASSETS_HISTORY': [size],
                 'SQLITE_SLICE_REGISTER': ['warm', 'WAL_FULL']}
        if (key not in expected or key in values or dimensions != extra.get(suite, [])
                or rounds <= 0 or elapsed <= 0):
            raise ValueError(f'invalid or duplicate measurement: {line}')
        values[key] = rounds * 1e9 / elapsed if case == 'put_replace' else elapsed / rounds / 1e6
    if expected != values.keys():
        raise ValueError(f'missing measurements: {sorted(expected - values.keys())}')
    return values


def compare(samples):
    for key in sorted(samples['base'][0]):
        suite, case, n = key
        throughput = case == 'put_replace'
        row = dict(suite=suite, case=case, size=n, unit='commits/s' if throughput else 'ms/op')
        for side, runs in samples.items():
            values = [run[key] for run in runs]
            row.update({side: median(values), side + '_min': min(values), side + '_max': max(values)})
        delta = 100 * (row['candidate'] - row['base']) / row['base']
        regression = -delta if throughput else delta
        row.update(change_percent=delta, warning=regression >= WARNING_PERCENT or
                   math.isclose(regression, WARNING_PERCENT, rel_tol=1e-12))
        yield row


def run(command, cwd, env, log):
    print(log.name, flush=True)
    with log.open('w') as stream:
        subprocess.run(command, cwd=cwd, env=env, stdout=stream, stderr=subprocess.STDOUT, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--base', help='baseline revision (default: HEAD)')
    parser.add_argument('--max-rows', type=int, choices=SIZES, default=SIZES[-1])
    parser.add_argument('--output', type=Path)
    args = parser.parse_args()
    with campaign_report(ROOT, 'perf-comparison', args) as (work, output, report):
        scratch = work.parent
        base = scratch / 'base'
        revision = (args.base or report['commit']) + '^{commit}'
        commit = subprocess.check_output(['git', 'rev-parse', '--verify', '--end-of-options', revision],
                                         cwd=ROOT, text=True).strip()
        report['base_commit'] = commit
        index = dict(os.environ, GIT_INDEX_FILE=str(scratch / 'base-index'))
        subprocess.run(['git', 'read-tree', commit], env=index, cwd=ROOT, check=True)
        subprocess.run(['git', 'checkout-index', '--all', f'--prefix={base}/'], env=index, cwd=ROOT, check=True)
        # A revision predating the comparison must still run exactly today's fixtures.
        harness = Path('benchmark/sqlite')
        if (base / harness).exists():
            shutil.rmtree(base / harness)
        shutil.copytree(work / harness, base / harness)
        odin = shutil.which(os.getenv('ODIN_BIN', 'odin'))
        if not odin:
            parser.error('Odin not found; set ODIN_BIN')
        names = ['sqlite_bench.benchmark_sqlite_' + test for test in SUITES]
        names.append('sqlite_bench.benchmark_comparison_fanout')
        flags = ['-build-mode:test', '-o:speed', '-define:ODIN_TEST_THREADS=1',
                 '-define:ODIN_TEST_TRACK_MEMORY=false', '-define:ODIN_TEST_LOG_LEVEL=error',
                 '-define:ODIN_TEST_RANDOM_SEED=12345', '-define:ODIN_TEST_NAMES=' + ','.join(names),
                 f'-define:NRC_COMPARE_MAX_ROWS={args.max_rows}']
        governor = Path('/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor')
        report.update(seed=12345, flags=flags, warning_percent=WARNING_PERCENT, pairs=10,
                      odin=subprocess.check_output([odin, 'version'], text=True).strip(),
                      platform=platform.platform(), cache='warm', durability='WAL/FULL',
                      cpu=next((line.split(':', 1)[1].strip() for line in Path('/proc/cpuinfo').read_text().splitlines()
                                if line.startswith('model name')), platform.machine()),
                      governor=governor.read_text().strip() if governor.exists() else 'unavailable',
                      filesystem=subprocess.check_output(['stat', '-f', '-c', '%T', scratch], text=True).strip())
        env = {k: v for k, v in os.environ.items() if not k.startswith('BENCH_')}
        env.update({'BENCH_SQLITE_' + flag: '1' for flag in SUITES.values()})
        samples = {'base': [], 'candidate': []}
        for side, source in [('base', base), ('candidate', work)]:
            run([odin, 'build', str(harness), *flags, f'-out:{scratch}/{side}-tests'],
                source, env, output / f'{side}-build.log')
        for i in range(report['pairs']):
            for side in (reversed(samples) if i % 2 else samples):
                log = output / f'{side}-{i + 1:02}.log'
                with tempfile.TemporaryDirectory(dir=scratch) as tmp:
                    run([scratch / f'{side}-tests'], tmp, dict(env, BENCH_SQLITE_DIR=tmp, SQLITE_TMPDIR=tmp), log)
                samples[side].append(measurements(log.read_text(), args.max_rows))
        rows = list(compare(samples))
        with (output / 'comparison.csv').open('w', newline='') as f:
            writer = csv.DictWriter(f, fieldnames=list(rows[0]))
            writer.writeheader()
            writer.writerows(rows)
        for row in rows:
            print('{case} {size}: {base:.4f} -> {candidate:.4f} {unit} ({change_percent:+.1f}%)'.format(**row),
                  'WARNING' if row['warning'] else '')
        report.update(status='passed', results=rows, warnings=sum(row['warning'] for row in rows))


if __name__ == '__main__':
    main()
