# No premature buffer return or starvation in the tested workload

All [three Linux traces](../harness/trace-coverage.md) matched. TLC found
no ownership violation or cycle that withheld a selected buffer or starved
either class. This covers successful, single-shot operations with callbacks
that return and refills between ticks. It does not cover cancellation,
`ENOBUFS`, aggregate reads or a kernel that stops delivering completions.

Two changes to disposable Odin copies tested what replay can distinguish:

* Resetting `last_callback_was_buffered_recv` before each wave gave receives
  all 16 slots at limit 1. At limit 3 it changed the split to 32 receives
  and 16 sends. Replay rejected both. At 1,024 the previous wave already
  ended on a send, so the reset made no observable difference.
* Recycling before the callback preserved throughput and final counts.
  Replay rejected all three traces at the first premature publication.

The production code retains the last class and recycles after return.
