# Can a ready completion miss its wake?

Check the interval between draining the worker eventfd and entering poll.
Use two SQLite publishers sharing a pending flag. Split queue publication,
the producer's atomic exchange and the eventfd write. Let either lane pause
after claiming the signal. A pending flag alone cannot wake a sleeping worker.

Check the worker's recheck of both SPSC queues and work left in its merge
list after a partial drain. Distinguish a blocked entry from a ready one.
On the executor side, distinguish a rescan from a blocking poll and check
the final publication before shutdown. Record per-owner intervals and replay
them before exploring alternative schedules.

Assume successful Linux eventfd operations and eventual scheduling of each
runnable owner. Model the atomic operations in program order. Exclude kernel
failure, counter saturation, weak-memory proofs and unbounded traffic.
