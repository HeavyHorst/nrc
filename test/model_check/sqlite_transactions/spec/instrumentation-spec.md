# The two database lanes supply all events

Reuse the executor's `execute_job` probes. Each interval starts just before the
call and ends on return. The recorder samples the key, sequence and job before
the call and the result status after it. The handler queries task counts and
IDs before and after the SQL aggregates, inside the same transaction. The
ID query reads big-endian BLOBs in workspace `w`: task 2 contributes 1, task 3
contributes 2 and an unexpected ID contributes 4. No IDs come from the count.

The SQL work starts after the first observation and stops before the second.
`point_start` and `point_stop` bracket only the prepared count's first
`sqlite3_step` (reader) or `sqlite3_exec` of COMMIT (writer). Outside these
intervals the probe checks main's `sqlite3_txn_state` for NONE to READ or
WRITE to NONE. Both batches use Linux CLOCK_MONOTONIC_RAW on both lanes.
Mode 8 waits at the barrier and finishes any reader preparation before the
state checks and timers. The wait is part of the outer `execute_job` only.
The three individual runs assume synchronized cycle counters.
The two queries bracket the SQL work but cannot detect a transient change that
disappears before the second observation.
