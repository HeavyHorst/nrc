# The same SQLite status can have different scope

All seven traces exercised three savepoints and a following read. While the
second handler waited, the independent connection saw no task and the worker
received no response. The table lists committed task IDs and the commands that
returned a subscriber frame. Both sets matched in each run.

| Second command | Group sizes | Task and frame IDs | Distinguishing observation |
|---|---|---|---|
| Constraint | 3 | 1, 3 | Autocommit off after command 2 |
| Deferred foreign key | 3 | None | COMMIT failed, explicit rollback |
| Output too large | 3 | 1, 3 | Savepoint removed task 2 |
| RAISE(ROLLBACK) | 2, 1 | 3 | Autocommit on, no explicit rollback |
| Projection failure | 3 | None | Finalization failed before COMMIT |
| Spool seal failure | 2, 1 | 3 | Explicit rollback before new group |
| Success | 3 | 1, 2, 3 | One successful COMMIT |

Every base action appears in the combined logs. The gated fixtures exercise
multi-job groups. Other admission timings, including three singleton groups,
are model-only. `summary.json` records action counts and interval overlaps.
