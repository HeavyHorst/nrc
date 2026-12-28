# The poll descriptor and the work queue have separate lifetimes

The [runner](../../../run_executor_model.py) extracts the loop body from
`begin_input_turn` through activity accounting in a disposable worker copy.
It runs those statements with the [budget fixture](../../budget/harness/INSTRUMENTATION.md),
without a listener, startup timers or the outer shutdown check. The fixture
uses a real SQLite shard, fake connection handles and a Unix stream socket
pair. The ring has 16 submission slots. The callback limits remain 1,024
for I/O and 64 per SQLite drain.

`pre` and `post` use the budget fixture's post-rearm snapshot, including the
loop slot, list and lane depths. The simultaneous case signals the connection
descriptor before sampling `pending_ready` at the pre boundary. `poll` records
`POLLIN` from `linux.ppoll` for the ring, pending-connection eventfd and
database eventfd in `write`, `more` and `found`. It samples both external
descriptors again after nbio reads them. `tick` measures the sum of actual
dispatch loop bounds in `batch`, remaining callback queue lengths in `tx` and
`rx`, and both external descriptors after nbio returns. `counter` and `frames`
count cumulative sends and receives; `own_slots` counts remaining I/O.

For the simultaneous case, the harness writes a socket byte after the first
flush and waits for ring readiness before entering the measured syscall.
For the backlog, it submits sends in batches of 16, checks the peer's bytes
and retires CQEs without running callbacks. A buffered receive then competes
with the 1,024 send callbacks. Each send has a separate completion flag.

The model imports the budget transitions and matcher. Its extra `fd` bit
tracks physical readability separately from the budget model's ready work.
The runner checks owner intervals and replays the entire witness, including
the final balance. A timeout cannot substitute for a missing poll event.

Seven additional `contended_` runs pair writer batches starting at 1 and
33 with reads 49 and 50 respectively. Each lane waits before starting its
publication interval, which ends after signaling the same worker wake.
These are producer races, not overlaps with `ppoll`. The runner checks the
worker boundaries around publication, rejects interleaved rounds and tests
each replay with the first batch count reduced by one. At least 20% of the
fourteen pairs must strictly overlap, including both a polling turn and a turn
that bypasses polling for queued callbacks. The last two runs repeat the
callback backlog case and count toward the same total. Budget reuses these
producer gates. Starvation instead races publication with callback dispatch.
