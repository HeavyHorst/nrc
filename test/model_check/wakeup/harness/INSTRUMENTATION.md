# Reading the eventfd traces

Run the [Linux campaign](../../../../docs/TEST_MATRIX.md#sqlite-executor-on-linux)
with `--model wakeup`. The runner inserts probes into a temporary copy of
`executor_linux.odin`. The harness uses a fresh database and executor for
each case. Channels hold the threads outside the measured operations.

Files `N-0`, `N-1` and `N-2` in `traces/` belong to the writer, reader and
worker. In the first five cases, `job` identifies the signalling lane (1 or
2) or the worker itself (3). Scan 0 checks the merge list. In ordinary cases 5–7
the worker signals the writer for request 1 and closure 2. Only the
first writer idle pass, selection and both exits enter the trace.

`found` records the previous flag on exchange, readiness on scan or poll,
and the observed boolean on closed and decision. `counter` holds the drained
eventfd value or the sum of remaining request IDs at join. The harness checks
SQLite status before releasing each result. A timeout fails the worker poll.

The shared Category B search preserves owner order and all nonoverlapping
intervals. It must find a complete witness, then replay it through the final
credit check. The runner rejects changes to the coalesced claim, delayed
poll sample, shutdown decision and final credit balance before exploration.

Sixteen extra `contended_` traces alternate two single-pass races. After the
writer claims pending, it waits for the worker before the eventfd write
and either the drain or the blocking poll. In the first case the reader
coalesces between drain and clear and both scans trigger a signal attempt.
In the second, both scans are empty and the reader waits until poll returns.
The timed syscalls exclude the gates. At least 20% of pairs must strictly
overlap, including both paths. Each replay must reject a false poll result.
Repeated refill on one descriptor belongs to the rearm fixture.
