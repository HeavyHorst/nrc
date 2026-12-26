# Can a busy port starve its peer?

Check service after admission, measured in visits rather than milliseconds.
With two worker ports, can a continuously ready queue see two dispatches on
the other port of its lane before it gets a turn? Does each ready batch make
progress even if new batches keep arriving? A writer group counts as one
dispatch, with up to 32 commands. A reader dispatch handles one command.

Use Category B intervals from both Linux executor threads and one driver that
owns the two worker ports. Start with all queues populated. Put 33 groupable
writes on one port and three single writes on the other, then swap positions.
In two more runs, hold a two-chunk writer stream instead of the large group.
Require the peer and both independent reader queues to drain before returning
the first chunk. Refill the peer with three more writes while holding the last
chunk. Observe the turn that consumes the terminal return.

For cyclic exploration, let each ordinary queue refill after draining. Assume
that a runnable lane keeps taking steps and each database call finishes. Do
not assume service for any particular port or that the worker returns a chunk.
Check progress of returned chunks separately. The blocked writer has no
unconditional progress guarantee. Exclude admission retries, OS scheduling,
wakeup correctness, dependencies across lanes, maintenance and multiple shards.

For continuous load, run two independent port owners against the same writer
and reader. Replay all 96 single requests from submission through release.
Check FIFO order per queue, one held completion per worker, port credits and
the 48 stored IDs. Reject altered receive IDs, release balances, replacement
IDs and final credits.

The cyclic model drops request IDs and worker ownership. It allows arrivals
whenever a queue has fewer than three pending requests. A busy queue need
never empty, so require each queue to empty infinitely often or dispatch
infinitely often. As a control, keep both lanes scanning but suppress writer
dispatch. TLC must report a cycle violating `Progress`.

The [four shared-backlog traces](harness/INSTRUMENTATION.md#four-queues-with-a-shared-backlog)
check competition on all queues at once. Replay matches refusal reasons and
IDs, credits, closure and the final write count. Cyclic exploration omits the
sweep barriers. Balanced load uses the same state graph as `rolling`.
Asymmetric load reduces B's window to two. Timing differences belong to the
real trace only.

For saturation, start with three requests per queue. Model a refused refill
after dispatch, then combine release and retry into one step. Assume the
worker eventually attempts each enabled refill and retry. Check that a retry
adds exactly one request when the marker clears, even if the queue still
has work. For shutdown, let either port close independently and require its
queues to drain. Reject a read substituted for the refused post-close write.
The controls duplicate a retry (`Capacity`), lose one on a nonempty queue
(`Restored`) and stop dispatch after both ports close (`Drain`).
