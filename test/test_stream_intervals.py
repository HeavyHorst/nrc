import json
from pathlib import Path
import tempfile
import unittest

from stream_intervals import observations, overlap, recheck


def calls():
    events = [dict(owner=1, start=1, stop=5, job=1, key=71), dict(owner=2, start=4, stop=9, job=2, key=93)]
    for job, key, base in [(2, 93, 1000), (1, 71, 0)]:
        for i in range(7):
            t = 2 * len(events) + 10
            events.append(dict(owner=3, start=t, stop=t+1, job=job, key=key, sequence=1,
                               more=i < 6, charged=True, credits=job + int(i < 6),
                               values=list(range(base+i*32+1, base+min(200, (i+1)*32)+1))))
    events.append(dict(owner=3, start=42, stop=43, job=3, key=71, sequence=2,
                       more=False, charged=False, credits=0, values=[7]))
    return events


class StreamIntervalTests(unittest.TestCase):
    def test_delivery_control_and_reopening_raw_frames(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d)/'stream_calls.json'
            events = calls()
            path.write_text(json.dumps(events))
            rows, duration, bad = observations(path)
            early = bad['early_delivery']
            self.assertEqual([r[3] for r in early[-2:]], [3, 1])
            self.assertEqual([r[:3]+r[7:9] for r in early], [r[:3]+r[7:9] for r in rows])
            evidence = dict(rows=rows, order=list(range(1, 18)), overlap_ns=duration, pairs=31, overlaps=1,
                            negative={key: dict(exhausted=True, distinct=1, depth=1) for key in bad})
            events[2]['values'][0] = 999
            path.write_text(json.dumps(events))
            with self.assertRaisesRegex(ValueError, 'history'):
                recheck(path.parent, evidence)
            path.unlink()
            with self.assertRaises(FileNotFoundError):
                recheck(path.parent, evidence)

    def test_only_strict_overlap_on_independent_lanes_counts(self):
        worker = [[3, t, t + 1, 2, 93] for t in range(10, 25)]
        a = [1, 1, 5, 1, 71]
        b = [2, 4, 9, 2, 93]
        self.assertEqual(overlap([a, b, *worker]), 1)
        for owner, start in [(1, 4), (2, 5), (2, 6)]:
            with self.subTest(owner=owner, start=start), self.assertRaises(ValueError):
                overlap([a, [owner, start, *b[2:]], *worker])

    def test_worker_overlap_cannot_substitute_for_lane_overlap(self):
        rows = [[1, 1, 5, 1, 71], [2, 5, 11, 2, 93]]
        rows.extend([3, t, t + 1, 2, 93] for t in range(10, 25))
        with self.assertRaises(ValueError):
            overlap(rows)
