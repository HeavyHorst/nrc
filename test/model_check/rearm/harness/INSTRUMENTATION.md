# One descriptor across all turns

Run the [Linux campaign](../../../../docs/TEST_MATRIX.md#sqlite-executor-on-linux)
with `--model rearm`. The runner installs the [eventfd probes](../../wakeup/harness/INSTRUMENTATION.md)
in a disposable copy and adds a probe around each `spsc.try_pop` in `receive`.
The fixture calls the real executor API directly with a one-result budget.
The worker polls before receiving. A timeout fails the run.

`job` identifies the lane (1 writer, 2 reader) or the worker (3) on signal
operations. `counter` holds the request ID on publish, pop, deliver and refill.
An empty pop has `found = FALSE` and ID zero. A poll can race a producer, so
the Category B search uses the whole interval, not the order of start times.
Each accepted trace must replay through `join` on the worker stream after
both publishers finish, then the last rearm and a quiet poll at zero credits.
The ordinary no-join exploration is not a third Linux trace.

On `publish` and `pop`, `own_slots` measures the producer head or consumer
tail advance modulo ring length. On `pop`, `deliver` and `join`, `own_bytes`
encodes the worker list in order, one four-bit request ID per entry. Empty
is zero. `writers` records live writer credits after delivery. On `join`,
`own_slots` counts threads marked both Done and Joined, and `bytes` is the
port's remaining charge. The nonzero `sample` jobs are independent kernel
counter reads after writes, not extra worker polls.

`refill` has no publisher gates. In `carry_write`, the first writer pauses
after claiming the flag. The reader coalesces its signal and the worker
rearms twice before the writer resumes. No gate holds later publications.
Both traces use six requests per lane. The 32-turn guard catches repeated
empty wakes; it does not limit TLC's cyclic exploration.

Two extra `contended_refill` runs rendezvous after each refill submission
and before its completion push and the next rearm. Each of the 20 pairs
compares the push through the pending exchange against the drain through the
last lane scan. These are composite intervals, not individual atomic races.
Neither includes a gate or the following poll. At least 20% must strictly
overlap, with hits on both lanes. Each replay must deliver all twelve IDs,
finish quiet and reject a stale generation on the last delivery.
