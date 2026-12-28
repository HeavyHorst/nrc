# Compare live views and a clean reopen of one WAL database

The disposable build copies the shared executor harness and injects hooks at
the ungrouped `execute_job` call and `store.execute` in `run_executor_model.py`.
All owners use Linux CLOCK_MONOTONIC_RAW. Gates run outside recorded calls.

| Owner | Event | Observation |
|---|---|---|
| Writer | stage | Task insert, reply construction, private task mask, autocommit and a connection-local TEMP marker created before transaction 1 |
| Writer | reject | Immediate constraint or RAISE(ROLLBACK) from `execute` |
| Writer | flush | Cache flush status, WAL write fault, autocommit, `sqlite3_txn_state` on main and the still-staged frame. No query touches the failed pager before rollback. |
| Writer | commit, rollback | Only `sql.exec` is timed. Read status, autocommit and task mask before the next writer operation. |
| Writer | discard | Return code and handle presence immediately after closing the failed writer |
| Reader | snapshot, reread | Time only the first prepared `sql.step`, then the full second query in the same executor transaction |
| Both lanes | result | Sample the return from `execute_job` before publication, including frame count, handle presence and autocommit when open |
| Worker | receive | Sample the delivered completion and received sequence after `await_completion` returns |
| Worker | observe | Independent task mask, committed foreign-key child count and autocommit |
| Worker | retry, release, check | Admission on the held key, remaining slots and keys, final byte reservations |
| Worker | restart | Task mask and child count sent over a pipe by an independent read-only process after clean shutdown, plus its exit status |

At stage, flush and result, the matcher checks the scope, audience, size and
both payload bytes of each present frame. The fixture encodes the two bytes
as a big-endian integer. Zero-frame results have no frame contents to check.

`fault_code` identifies the injected SQLite error at the call that consumed it:
778 for WAL write, 1034 for WAL sync, 23 for denied rollback, zero otherwise.
The matcher compares it separately from the caller's status. For example,
the sync hook returns 1034 while COMMIT reports primary code 10.

The task mask uses 1 and 2 for the two fixture IDs and 4 for unexpected rows.
The harness checks frame contents, admission size, release deltas and remaining
writer credits directly. It checks `finished` after execution and again after
`finish_lane_job`, before publication. The matcher checks reply counts on both sides.
`Persisted` checks consistency of the reference state across `Restart`. Only
the fresh process reads the reopened file. Neither check covers a crash,
power loss or client delivery.
