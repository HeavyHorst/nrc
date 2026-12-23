# Trace coverage

Each run records counts and cross-thread interval overlaps in `summary.json`.
Overlap depends on scheduling. Zero means that run exercised only a linear order.

| Mode | Submit, take, store, finish (each) | Publish, pop, receive, release (each) | Distinguishing observation |
|---|---:|---:|---|
| 0 merge | 4 | 4 | Pop 2,3,1,4 but deliver 1,2,3,4 |
| 1 reader | 4 | 5 | Reader returns a nonterminal chunk |
| 2 writer | 4 | 5 | Writer finishes after the last release of job 1 |
| 3 read failure | 4 | 5 | Second publication of job 1 reports delivery failure |
| 4 long reader | 4 | 4 | Four `execute` events, reader runs eight aggregates and writer runs two per job |
| 5 long writer | 4 | 4 | Four `execute` events with the opposite cost split |
| 6 visible first | 4 | 4 | Writer 3 publishes before reader 1 starts its transaction |

Each receive attempt records two `empty` events, writer then reader, followed
by either `receive` or `miss`. The number of misses depends on scheduling.
Modes 4 and 5 each require a strictly positive intersection between a reader's
and a writer's SQL intervals. In mode 4 a write must finish while a reader is
still computing. In mode 5 a read must finish while a writer is still computing.
A missing order is insufficient schedule coverage, not an executor failure.
`sql_overlap_pairs` lists the job IDs in writer,
reader order. This measures overlapping transactions, not simultaneous CPU use.
The full trace still counts every cross-thread pair, including empty pops.
For example, with 10, 10 and 36 disjoint intervals per owner, each pair of
owners can have at most the sum of their event counts minus one intersections.
That gives at most 109/820 (13.29%). Making the SQL take longer cannot bring
that detailed trace to the guide's 20% target.
