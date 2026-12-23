# SQLite group commit

Can a speculative predecessor make an uncommitted write visible? Which rows and
responses survive when the second command fails? Check these contracts from
`docs/DEVELOPMENT.md:1467-1482` and `workspace_db/executor_linux_test.odin:456-540`
against the implementation described in the [analysis](analysis-report.md).

Category B. The writer, reader and worker communicate through atomic sequence
stores and SPSC queues. Use per-owner timeboxes and partial-order replay, with
real SQLite savepoints and a separate observer connection.

## Workload and independent expectations

Three eligible writes insert distinct tasks and prepare one subscriber frame
each. A fourth request reads task 1. All share one ordering key. The worker can
submit while the writer runs, so an empty queue can split the transaction.

| Command 2 fixture | Contract for its group |
|---|---|
| Normal | All members persist and return one frame each |
| Constraint or size rejection | Only task 2 and its frame disappear |
| Deferred FK or projection failure | No member persists or returns a frame |
| SQLite ROLLBACK trigger or spool seal failure | Abort through command 2; command 3 runs separately |

Compare row identities, replies and frames to group membership, not just counts.
The read must observe the durable outcome. The observer must see no tentative row.
Require terminal delivery and credit return. In the harness, gate commands 1 and
2 so that the failure exercises a multi-job transaction. Explore other admission
timings in TLC, including singletons.

## Bounds

One open shard, successful BEGIN and savepoint setup, three writes below the
group limits, one failure at most. No successful streaming, cancellation, busy
retry, rollback failure, shutdown race or crash recovery. The existing executor
model covers streaming. This model checks transaction outcomes, not SQLite's
durability implementation or the full projection algorithm.
