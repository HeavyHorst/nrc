# SQLite executor: one worker port

Can a read start before the preceding write finishes, or can a worker see the
second writer before the first? Execution and delivery have separate clocks.
Check both against the order of requests and results, independently of those clocks.

Category B: the boundaries are atomic stores and SPSC transfers. Record intervals
per thread without a shared log lock. Keep SQLite real in the harness, abstract
its work between dispatch and completion in the model.

## Scenarios and contracts

1. Submit a read followed by a write on key A, then a write on B and a read on C.
   A writer may skip a blocked request. Once writers execute, their results must
   keep that order even when the worker drains writers before readers. Compare
   dispatch and delivery histories (`test_writer_publication_waits_for_reader_predecessor`).
2. Stream the first read. The independent writer can pass the queued write.
   Swap the lanes of the first two requests and stream the write instead. Now
   only the independent reader can pass the held stream. C reuses A's slot with
   a distinct generation (`exercise_reader_writer_snapshot`).
3. Truncate the writer spool after the first chunk. The next chunk must terminate
   delivery with a failure. Every request keeps its credit until terminal release
   (`test_executor_spool_order_credits_rollback_and_read_failure`).
4. Repeat the merge workload without publication gates. Writers insert tasks 2
   and 3. Vary the SQL work per lane so either side can finish first. Model a
   read at snapshot acquisition and a write at commit. Both counts inside a
   transaction must agree, including the writer's own insert. After join, open
   a separate connection and verify both task IDs.

Source of FIFO and writer exclusion: docs/DEVELOPMENT.md:1239-1249,1330-1337.
`CanRetry` checks that a lane can still make progress if a scan finds no
eligible job and both queues are empty. The model allows repeated empty polls.
It makes no guarantee about unbounded progress, wakeups, SQLite isolation or recovery.

## Bounds

One shard, four successful admissions before the first receive, non-groupable
commands, one held result, at most one spool of two chunks, zero or one read
failure. No admission rejection, byte budget, group commit, order recreation,
network delivery or multiple ports. Treat successful queue transfers as atomic.
See [analysis](analysis-report.md) for where this abstraction loses detail.
