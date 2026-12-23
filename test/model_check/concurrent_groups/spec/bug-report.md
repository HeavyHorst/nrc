# No violation in the four bounded workloads

TLC exhausted 8,112 states each for mixed success and local rejection, 5,667
for the held stream and 14,334 for rollback with a prepared spool. No deadlock
or invariant violation occurred. The [bounds](../modeling-brief.md) exclude
multiple ports, capacity limits and reconnects.

Six disposable model controls triggered the intended invariants. Ignoring
speculative predecessors broke `FirstGroup`. Matching a predecessor from another
key broke `ReadBeforeWrite`. Removing the writer hold broke `StreamGate`.
Removing queue order broke `FIFO`. Keeping an aborted frame broke `Results`.
Refunding a slot on the first chunk broke `Credits`. These were model changes,
not executor defects. No implementation counterexample required reproduction.
