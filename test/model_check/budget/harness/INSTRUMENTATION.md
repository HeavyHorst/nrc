# The worker runs its normal 64-iteration loop

Run the [budget campaign](../../../../docs/TEST_MATRIX.md#sqlite-executor-on-linux)
on Linux with io_uring. The runner uses a disposable copy of the root worker
fixture. It takes capacity, result and port bytes and both read reservations
from `sqlite_startup.odin`. It leaves the loop in `worker_db_drain` intact.

The fixture uses separate fake connection handles and a real SQLite shard.
Both executors wait until the worker has filled the request rings. `fill`
records their initial write cursors, total credits and charged bytes. Both
extra submissions must fail with `db_worker_overloaded` on a fresh handle.

`publish` records the first request ID, batch width and the publishing lane's
depth before and after the pushes (`rows_before`, `rows_after`). The depth
uses the live head and tail modulo the ring's storage length. The interval ends
at `wake_signal` return, before sampling the depth and atomic `wake.pending`
bit. The producer does not poll: another lane may own the eventfd write.
Only the worker checks descriptor readiness.

The writer publishes 32 then 16 results. The reader publishes one at a time. Neither initial batch
can overlap a worker receive. Each replacement publishes before its submitting
callback returns. These gates allow the model to treat each publication and
the final rearm as atomic. The [rearm suite](../../rearm/modeling-brief.md)
separately splits the pending exchange and eventfd write.

`take` records both ring depths and walks the merge list at callback entry.
`release` records the remaining routing entries, credits and the one-based
production loop index in `own_slots`. Immediately after rearm, `wave` records
the last consumed slot (zero for an empty drain) in `counter`, both ring
depths, merge depth in `frames`, writer and reader readiness in `write` and
`more`, the pending bit in `accepted` and `POLLIN` in `found`.
The worker polls with timeout zero and only runs another wave if readable.
The test checks the descriptor directly, not the network scheduler's latency.

Six extra `contended_` traces repeat all four targets and run 129 twice
more. The two lanes rendezvous before publishing batches 1 and 33 against
reads 49 and 50. Each interval starts after the gate and ends after signalling.
At least 20% of 12 pairs must strictly overlap, with hits in both single-wave
and rearmed runs. Replay checks all waves and must reject a missing result in
the first batch. This measures competing producers on a full port, not races
between the worker and later callback replacements, which remain gated.
