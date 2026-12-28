# Timebox map

Use the executor harness clock, per-owner buffers and witness replay. Capture
the last result fields before transfer. Source lines refer to `workspace_db/`.

| Probe | Source | Observation |
|---|---|---|
| submit, receive, release | executor_linux.odin:410-480 | sequence, result, worker credits |
| take, seal | executor_linux.odin:695,908 | selected request or empty continuation scan |
| stage | executor_linux_test.odin:273 | tentative task IDs and prepared subscriber frame |
| execute | executor_linux.odin:899 | task IDs after savepoint cleanup, status, frames and autocommit |
| finalize, commit | store.odin:148,153 | separate SQLite results for the first member |
| rollback | executor_linux.odin:915-917 | writer autocommit and task mask (`counter`) immediately after a successful explicit rollback |
| resolve | executor_linux.odin:919 | group status, size and autocommit |
| finish, publish | executor_linux.odin:573,714,929-930 | full result before atomic store and push |
| observe, snapshot, check | harness/group.odin | mask of tasks 1, 2 and 3 on a second connection |

At `take`, `counter` reads the atomic finished frontier. For writes, `own_slots`
packs the IDs in `jobs[:count]` after append and again at `execute`. For reads,
it counts selected requests: request tail minus the lane's remaining list length.
At `receive`, it counts selections across both completion tails minus the
remaining merge list. The rings start at zero and cannot wrap in these fixtures.
`receive.accepted` flags a selected job still linked after removal.

`finish` uses the [executor store readings](../../sqlite_executor/spec/instrumentation-spec.md):
the previous frontier, store operand and immediate readback lower bound.
`write` copies `spool.open` from the live result, including at the first frame.
At `stage` and `execute`, `writers` reads `sqlite3_txn_state` before the task
mask query: 2 for a write transaction or 0 after automatic rollback.

Immediately after timing COMMIT, read the task mask and autocommit on the
writer before any rollback. Failed deferred constraints leave the staged
rows visible there. At resolve `own_slots` packs the live `jobs[:count]`
request IDs in decimal order. At publish it measures the SPSC producer head
advance modulo ring length. On release `own_writes` is the surviving order's
outstanding count (zero for an absent order). Never read a transferred job.

`observe` runs while the second handler waits. Contended trials also run
`snapshot` against COMMIT and after join. Each SELECT returns the task mask and
`rows_after` count together. Before finalizing the statement, `writers` checks
that SQLite still holds a read transaction (1). The stage interval begins at entry to the
savepoint call and ends after the handler prepares its first frame. The execute
probe samples the result on return, before another writer can start.

At finish, publish, receive and release, successful `Get_Task` hits copy
`job.result.task.id` into `task_id`. The group reader must return task 1.

Replay requires `observe` between `take` and `stage` for W2. Exploration calls
`Stage` directly and does not require a fixture observer. From `stage` through
`release`, the probe copies the frame scope, audience and payload size before
ownership changes. A frame for Wj has scope j, subscriber audience (1) and two
bytes equal to 160+j. `payload` reports the repeated byte, or zero for an empty
or nonuniform body. Replay derives both sentinels from j, not from each other.
