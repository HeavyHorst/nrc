"""Check timing units, fixture parity and warning direction without timing CI."""
import unittest

from run_perf_comparison import compare, measurements


SAMPLE = '''FANOUT,enqueue,1000,2000,500000000
SQLITE_TASKS,query_CreatedAt_desc_first,1000,500,600000000
SQLITE_TASKS,tasks_by_ids_8_full,1000,3000,600000000
SQLITE_TASKS,put_replace,1000,100,500000000
SQLITE_ASSETS_HISTORY,tag_first,1000,1000,100,600000000
SQLITE_GRAPH,bfs,1000,1548,300,600000000
SQLITE_MONITORING,history_first,1000,100,600000000
SQLITE_SLICE_REGISTER,first,1000,warm,WAL_FULL,100,600000000
SQLITE_WORKSPACE,overview,1000,100,600000000'''


class ComparisonTests(unittest.TestCase):
    def test_warning_includes_exact_threshold_in_both_directions(self):
        latency = ('SQLITE_WORKSPACE', 'overview', 1000)
        throughput = ('SQLITE_TASKS', 'put_replace', 1000)
        for ms, rate, warning in [(1.15, 0.85, True), (1.149999, 0.850001, False)]:
            rows = list(compare({'base': [{latency: 1, throughput: 1}],
                                 'candidate': [{latency: ms, throughput: rate}]}))
            self.assertEqual([row['warning'] for row in rows], [warning, warning])

    def test_fixture_mismatch_and_missing_or_duplicate_rows_fail(self):
        for log in (SAMPLE + '\n' + SAMPLE, SAMPLE.split('\n', 1)[1], SAMPLE.replace('1548', '1547'),
                    SAMPLE.replace('WAL_FULL', 'WAL_NORMAL'), SAMPLE.replace('3000,', '0,')):
            with self.assertRaises(ValueError):
                measurements(log, 1000)
        with self.assertRaises(ValueError):
            measurements(SAMPLE, 10000)

    def test_medians_spread_and_opposite_warning_directions(self):
        baseline = measurements(SAMPLE, 1000)
        slower = measurements(SAMPLE.replace('500000000', '625000000'), 1000)
        faster = measurements(SAMPLE.replace('500000000', '250000000'), 1000)
        rows = {row['case']: row for row in compare({'base': [baseline], 'candidate': [slower, faster, slower]})}
        fanout = rows['enqueue']
        self.assertEqual((fanout['base'], fanout['candidate'], fanout['candidate_min']), (0.25, 0.3125, 0.125))
        self.assertEqual(fanout['change_percent'], 25)
        write = rows['put_replace']
        self.assertEqual((write['base'], write['candidate'], write['candidate_max']), (200, 160, 400))
        self.assertEqual(write['change_percent'], -20)
        self.assertEqual({name for name, row in rows.items() if row['warning']}, {'enqueue', 'put_replace'})
        self.assertFalse(any(row['warning'] for row in compare({'base': [baseline], 'candidate': [faster]})))
