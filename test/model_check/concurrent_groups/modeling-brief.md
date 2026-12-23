# Concurrent connections in one SQLite group

Can a reader block its own write without blocking the other connections? Can a
mixed group publish a stream without letting the next group overtake it? Use
the contracts in `docs/DEVELOPMENT.md:1239-1249,1330-1337,1467-1482`, independently
of the queue implementation. Category B: record intervals per owner and replay
the partial order, as in the single-key group model.

## One workload distinguishes the barriers

Submit reads R5, R7, R6 and writes W1 through W4 in this order:
R5(A), W1(A), W2(B), W3(C), W4(B), R7(C), R6(D). D is a new generation of C's
slot. R5 holds the reader while the writer collects the first group. R7 reads
task 3. R6 reads task 2. Each write prepares a subscriber frame.

| W3 outcome | Expected first group | Independent checks |
|---|---|---|
| Success | B,C,B | W4 follows W2 despite C between them |
| Local rejection | B,C,B | Only task 3 and its frame disappear |
| Two chunks | B,C | D can pass C while the worker holds chunk one. Neither W1 nor W4 can start until terminal return |
| Deferred FK with prepared spool | B,C | Both rows and all output disappear. No stream remains to block W4 |

The worker must see writers in execution order and each key in submission order.
Compare committed IDs with responses, both reader results and a separate database
connection. Check credits on each release and drain all jobs.

## Bounds

One worker port and shard, seven admissions, one possible two-chunk spool, one
failure at most. Hold R5 through the first group decision. Explore when the reader
resumes after that decision. No reconnect, capacity pressure, I/O failure during
streaming, or unbounded progress claim. See [analysis](analysis-report.md).
