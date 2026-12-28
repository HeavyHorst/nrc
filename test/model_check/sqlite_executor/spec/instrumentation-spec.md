# Observation boundaries

Use fenced raw cycle counts on Linux (CLOCK_MONOTONIC_RAW in modes 7 and 8), compress distinct timestamps to ranks
without breaking ties. Each owner records into its own fixed buffer. Flush after
join. Thread 1 owns writes, 2 owns reads and 3 owns the port.

| Action | workspace_db/executor_linux.odin | Observation |
|---|---|---|
| submit | 410-432 | worker call, assigned sequence and slot count |
| take | 695-697 | successful lane scan, actual request and sequence |
| execute | 709 | modes 4–8: `execute_job` call, status, two task counts and ID masks for the focused replay; modes 7 and 8 log only these calls |
| store | 573 | atomic finished store, including terminal spool cleanup |
| finish | 573 | atomic readback of finished in `counter` after the store |
| publish | 688,714 | snapshot identity, more and delivery failure before SPSC push |
| pop | 439 | successful SPSC pop, worker credits |
| empty | 439 | failed pop, `job` identifies writer (1) or reader (2) |
| receive | 443-449 | scan through selection, received counter, more, failure and credits |
| miss | 443-454 | scan found no eligible result, `job` is zero |
| release | 459-484 | capture identity before release and credits afterwards |

`own_slots` measures the producer head advance on publish and consumer tail
advance on pop, modulo ring length. The worker samples `own_bytes` after
appending a popped job, after unlinking a selected job and on a failed scan.
It packs the worker's entire merge list in decimal order (IDs 1 through 4).
`empty.found` compares cached head to tail from the failed pop rather than
resampling a racing producer. `miss.found` reads the scan's writer barrier.

Every job event checks the full ordering key as a decimal string. Job 4 uses
`4294967297`, the same slot as job 1 with a different generation. At `store`,
`own_writes` is the atomic frontier before the store, `counter` is the operand
passed to the store and `accepted` says whether an immediate load reached at
least that value. The exact `finish` readback has its own interval because the
other lane can advance the same counter between the store and either load.

The handler counts rows after any insert and again before returning. Between
counts it records `sql_start` and `sql_stop` around recursive SQLite aggregates.
The runner checks interval nesting. TLC orders the outer calls and checks both
counts against the same state. `PossibleCommits` excludes writers still running
aggregates after the reader's first count. The `uncommitted` control sets both
counts to include an overlapping writer, leaving the snapshot internally stable.

Do not dereference a job after transfer. A publish can overlap a pop. The trace
checker must find a complete ordering through all three logs and final cleanup.
