# The worker runs its normal 64-iteration loop

Run the [budget campaign](../../../../docs/TEST_MATRIX.md#sqlite-executor-on-linux)
on Linux with io_uring. The runner uses a disposable copy of the root worker
fixture. It takes capacity, result and port bytes and both read reservations
from `sqlite_startup.odin`. It leaves the loop in `worker_db_drain` intact.

The fixture uses separate fake connection handles and a real SQLite shard.
Both executors wait until the worker has filled the request rings. `fill`
records their initial write cursors, total credits and charged bytes. Both
extra submissions must fail with `db_worker_overloaded` on a fresh handle.

`publish` records the first request ID and batch width. The writer publishes
32 then 16 results. The reader publishes one at a time. Neither initial batch
can overlap a worker receive. Each replacement publishes before its submitting
callback returns. These gates allow the model to treat each publication and
the final rearm as atomic. The [rearm suite](../../rearm/modeling-brief.md)
separately splits the pending exchange and eventfd write.

`take` records callback entry. `release` records the remaining routing entries
and credits. `wave` records callbacks in `counter`, merge depth in `frames`,
writer and reader readiness in `write` and `more`, and `POLLIN` in `found`.
The worker polls with timeout zero and only runs another wave if readable.
The test checks the descriptor directly, not the network scheduler's latency.
