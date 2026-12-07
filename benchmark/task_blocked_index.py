"""Compare blocked-task partial indexes on disposable SQLite shards.

Run with python3 benchmark/task_blocked_index.py from the repository checkout.
Timings include SQL execution and fetching keys, not task hydration or encoding.
"""

import re
import sqlite3
import statistics
import tempfile
import time
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCHEMA = (ROOT / "workspace_db/schema.sql").read_text()
ZERO_ID = "x'0000000000000000'"
STATUS_RANGE = "t.status BETWEEN 0 AND 3"
BLOCKED = f"t.blocked_by!={ZERO_ID}"
PREDICATE = f"status BETWEEN 0 AND 3 AND blocked_by!={ZERO_ID}"
FILTER = "t.workspace=?1 AND (?2 & (1 << t.status))!=0"
WORKSPACE = b"bench"


def fixture(n):
    for i in range(n):
        task_id = i + 1
        blocker = 1 if 3 <= task_id <= 130 else 2 if 131 <= task_id < 131 + n // 10 else 3 if task_id > n - 8 else 0
        yield (WORKSPACE, task_id.to_bytes(8, "big"), f"Task {task_id:06}".encode(), b"", i % 4,
               i // 4, f"member-{i % (n // 100):04}".encode(), (i // 3) % 4, i % 6,
               b"", task_id * 10, task_id * 10 + 1, b"", 0 if i % 5 == 0 else (n + 1 - task_id) * 10,
               blocker.to_bytes(8, "big"), task_id * 10 + 2 if i % 4 == 3 else 0, b"",
               f"project-{(i // 4) % 8:02}".encode())


def measure(run, expected):
    assert run() == expected
    samples = []
    for _ in range(11):
        start = time.perf_counter_ns()
        end = start
        rounds = 0
        while end - start < 50_000_000:
            result = run()
            rounds += 1
            end = time.perf_counter_ns()
        assert result == expected
        samples.append((end - start) / rounds / 1e6)
    return statistics.median(samples), min(samples), max(samples)


def queries(column, direction, variant, mask, limit):
    count_index, page_index = {
        "baseline": (None, None),
        "existing": ("tasks_blocker", "tasks_priority_desc"),
        "partial": ("tasks_blocked_page", "tasks_blocked_page"),
        "covering": ("tasks_blocked_page", "tasks_blocked_page"),
    }[variant]
    count_source = "tasks t" + (f" INDEXED BY {count_index}" if count_index else "")
    page_source = "tasks t" + (f" INDEXED BY {page_index}" if page_index else "")
    # The zero ID is the minimum 8-byte ID BLOB, so > gives the blocker index a range seek.
    count_blocked = f"t.blocked_by>{ZERO_ID}" if variant == "existing" else BLOCKED
    count = f"SELECT count(*) FROM {count_source} WHERE t.workspace=?1 AND {STATUS_RANGE} AND (?2 & (1 << t.status))!=0 AND {count_blocked}"
    page = f"SELECT t.id,t.{column} AS n,x'' AS v,(0) AS m FROM {page_source} WHERE {FILTER} AND {BLOCKED}"
    if page_index:
        page += f" AND {STATUS_RANGE} ORDER BY n {direction},id LIMIT ?3"
        page_args = (WORKSPACE, mask, limit + 1)
    else:
        # Keep the generic handler's cursor guard and sort terms, even on page one.
        cmp = "<" if direction == "DESC" else ">"
        page = f"""SELECT id,n,v,m FROM ({page})
 WHERE NOT ?15 OR m>?16 OR (m=?16 AND (n{cmp}?17 OR (n=?17 AND (v{cmp}?18 OR (v=?18 AND id>?19)))))
 ORDER BY m,n {direction},v {direction},id LIMIT ?20"""
        page_args = (WORKSPACE, mask) + (None,) * 12 + (0, 0, 0, b"", bytes(8), limit + 1)
    return (("count", count, (WORKSPACE, mask), count_index), ("page_keys", page, page_args, page_index))


def main():
    print(f"# SQLite {sqlite3.sqlite_version}; warm; WAL/FULL; 11 samples; statement cache enabled")
    print("tasks,sort,limit,mask,matches,variant,phase,median_ms,min_ms,max_ms")
    with tempfile.TemporaryDirectory(prefix="nrc-blocked-") as tmp:
        for n in (1000, 10000, 100000):
            db = sqlite3.connect(Path(tmp) / f"{n}.db")
            db.executescript("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA cache_size=-4096;")
            db.executescript(re.search(r"CREATE TABLE tasks .*?WITHOUT ROWID;", SCHEMA, re.S)[0])
            db.executescript("\n".join(re.findall(r"^CREATE INDEX tasks_.*?;", SCHEMA, re.M)))
            migration = (ROOT / "workspace_db/task_priority_page.sql").read_text()
            db.executescript("\n".join(re.findall(r"^CREATE INDEX tasks_.*?;", migration, re.M)))
            db.executemany("INSERT INTO tasks VALUES(" + ",".join("?" * 18) + ")", fixture(n))
            db.commit()
            assert db.execute("SELECT count(*) FROM tasks WHERE blocked_by!=zeroblob(8)").fetchone() == (128 + n // 10 + 8,)
            for column, direction, limit, mask in (("created_at", "ASC", 2, 15), ("priority", "DESC", 100, 15),
                                                   ("priority", "DESC", 100, 7)):
                name = "tasks_blocked_page"
                keys = [(row[1], row[10] if column == "created_at" else row[7], b"", 0)
                        for row in fixture(n) if any(row[14]) and mask & (1 << row[4])]
                expected_page = sorted(keys, key=lambda row: (row[1] if direction == "ASC" else -row[1], row[0]))[:limit + 1]
                variants = ("baseline", "existing", "partial", "covering") if column == "priority" else ("baseline", "partial", "covering")
                for variant in variants:
                    new_index = variant in ("partial", "covering")
                    if new_index:
                        suffix = ",blocked_by" if variant == "covering" else ""
                        db.execute(f"CREATE INDEX {name} ON tasks(workspace,{column} {direction},id,status{suffix}) WHERE {PREDICATE}")
                    for phase, stmt, args, index in queries(column, direction, variant, mask, limit):
                        expected = [(len(keys),)] if phase == "count" else expected_page
                        plan = [row[3] for row in db.execute("EXPLAIN QUERY PLAN " + stmt, args)]
                        if index:
                            access = "USING COVERING INDEX" if variant == "covering" else "USING INDEX"
                            assert any(line.startswith("SEARCH ") and f"{access} {index} " in line for line in plan), plan
                            assert all("TEMP B-TREE" not in line for line in plan), plan
                        if index == "tasks_blocker":
                            assert any("blocked_by>?" in line for line in plan), plan
                        times = measure(lambda: db.execute(stmt, args).fetchall(), expected)
                        print(n, column, limit, mask, len(keys), variant, phase, *(f"{v:.5f}" for v in times), sep=",")
                    if new_index:
                        db.execute(f"DROP INDEX {name}")
            db.close()


if __name__ == "__main__":
    main()
