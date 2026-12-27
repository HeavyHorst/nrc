# Capturing worker and executor handoffs

Run `python3 -B test/run_executor_model.py --model stream_return --output /tmp/nrc-stream-return`
with a new output directory. The runner instruments a disposable root build.
It reuses `worker_db_test_fixture` for the worker heap, io_uring, connection
table, SQLite executor and teardown. The test command writes one task per job.
The first job spills three pairs of frames. Each pair fits the 4096-byte RAM
limit but two pairs do not. The second job carries no frames.

The [probes](../spec/instrumentation-spec.md) use the common executor event
format. For `callback`, `found` records a non-nil recipient, `counter` the
subscriber marker (33–35 for job one, zero for job two), `own_slots` the
requester queue delta and `writers` the subscriber queue delta.

Fake connections retain frames in the real send queues. At `disconnect`,
`counter` counts queued frames, `bytes` includes WebSocket headers and `sequence`
packs each first payload byte in queue order, most significant first. `failed`
flags a bad binary header, length or payload byte. Each requester payload is
16 copies of 17, 18 or 19; each subscriber payload is 2500 copies of 33, 34 or
35. The matcher checks the prefix for each recipient independently.

For a routing control, invert `if frame.audience == .Requester {` in the
disposable `sqlite_task_commands.odin`. In `live`, both queues still have three
frames. The requester now has 7512 bytes and marker sequence `0x212223`, the
subscriber 54 bytes and `0x111213`. Both disconnects must flag `failed`, and
search must exhaust the trace without a complete witness.

A `release`
records pending entries in `counter` and remaining port slots in `credits`.
`consume` marks the executor pop, `dispose` the final free and stream decrement.
The idle reader contributes its own exit event. `join` checks the stored task
IDs and port balances after both threads have stopped.

The search requires a complete ordering of these intervals. Temporal replay
checks that witness before TLC explores alternative schedules. The worker
cannot interleave a fixture disconnect between receipt and callback return.

After the six ordinary runs, `contended_live`, `contended_gone` and
`contended_stop_live` pair each nonfinal return with the next chunk. Once
the writer has consumed the return and read the next chunk, both sides
leave a barrier before timing their calls on the same monotonic clock.
`publish` spans the completion push through `wake_signal`. The preceding
`release` stores the worker's separate `rearm_completions` interval in
`point_start` and `point_stop`. This does not extend the release, and the
full-trace ratio does not count the extra rearm samples. Each replay also
has a control that marks the second chunk final. The focused gate requires
strict overlap in at least 20% of ten pairs, including two additional live
runs, covering both delivered and suppressed requester replies. Once both
calls return, a zero-time poll records readability in `release.found`
before the worker can drain another chunk. A timeout cannot replace a wake.
