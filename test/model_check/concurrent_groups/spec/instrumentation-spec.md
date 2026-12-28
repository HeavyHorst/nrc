# Trace boundaries

Use the [group probes](../../group_commit/spec/instrumentation-spec.md), with
four task bits and a separate `stage` at the first prepared subscriber frame in
`harness/concurrent.odin`. Check actual ordering keys, per-key sequences, worker
credits, SQLite status, frame counts, read results and both chunk boundaries.
Keep full keys as decimal strings in TLC to avoid integer overflow. R5 reads
the task count before and after the first group without ending its transaction.
The reader logs each SQLite count in `counter`. Replay requires `snapshot`
before W1 submission and `reread` after W3 receipt but before R5 finishes.
Both counts must match the model's committed row count at the first SELECT.
R5 returns no frames. For `Get_Task` hits, replay checks the returned `task_id`
at finish, publish, receive and release: R6 must return task 2 and R7 task 3.

The same frame checks apply as in the group probes, with 700 bytes per frame.
The second W3 chunk uses scope 33 and payload byte 193 instead of 3 and 163.
Replay checks the actual frame at each publication, receipt and release.
The worker's selection count includes the nonterminal receipt even though
`delivered` records only final chunks. At W3's terminal `finish`, `write`
still reports an open spool: `free_completion` runs after the atomic store.
After rollback the spool must already be gone at `finish`.
As in the group probes, compare COMMIT mask and autocommit, ordered batch
membership at resolve, producer head advance at publication and remaining
order slots on release. `release.own_slots` also reads the writer's return
cursor: only the successful W3 spool yields two returns.

Wait for W2 and W3 delivery before letting R5 return. Hold the first live chunk
until R6 completes. Check committed IDs from another connection after join.
All other thread interleavings use the shared partial-order search and replay.
