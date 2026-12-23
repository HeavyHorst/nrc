# No contract violation within these bounds

The four workloads reached 2,877 distinct states for the merge, 3,436 for the
reader spool and 1,561 each for the writer spool and the failed read. TLC exhausted
each queue without a deadlock or invariant violation. These counts are per
configuration. See the [bounds](../modeling-brief.md) before generalizing.

In separate disposable model copies, removing the execution sequence check,
receive sequence check, skipped-writer barrier or writer spool hold violated
`ExecutionFIFO`, `ResponseFIFO`, `WriterOrder` and `WriterHold`, respectively.
Refunding a slot on an intermediate chunk violated `CreditBalance`. These were
model controls. None was an observed NRC defect requiring reproduction.
