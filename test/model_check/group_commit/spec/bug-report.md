# No violation within the group bounds

TLC exhausted 5,881 states summed across seven configurations. Constraint,
size rejection, projection failure and success each reached 947 states. Deferred
FK failure reached 975, automatic rollback 551 and spool failure 567. No
configuration deadlocked or violated a checked contract.

Five disposable model changes each triggered the intended invariant: retaining
a rejected row (`Durable`), publishing a rolled-back frame (`AtomicResults`),
starting the reader early (`ReaderBarrier`), exposing a tentative row
(`Isolation`) and advancing the shared sequence during preparation
(`NoEarlyResult`). These controls did not change NRC. There was no executor
counterexample to reproduce. See the [bounds](../modeling-brief.md).
