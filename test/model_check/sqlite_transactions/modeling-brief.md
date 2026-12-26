# Which tasks can a transaction see?

Use the two ungated SQLite executor workloads and one retention control.
The control starts read 1 after writer 3 publishes. Keep all four successful
`execute_job` calls, including calls without an overlap. Each writer inserts
its own task. Each read must see one stable set of committed IDs. Can two
snapshots have the same count but show the wrong tasks? Can a read observe an
insert before commit? Can the second read lose a previously visible insert?

The reader executes 1 then 4. Write 2 depends on read 1. Write 3 can pass it.
Explore both writer orders. Check the three individual runs against the detailed
executor model separately. In a further 256 rounds, can either snapshot or
commit come first within the same observed timeboxes? Keep serial rounds too.

Repeat those 256 rounds with writer 3 and reader 4 starting together at the
SQLite boundary. Can reader 4 both see and miss task 3 during overlapping
calls while still respecting the commit order of both writers?

Isolate reader 1 and writer 3 in 128 further rounds on distinct ordering keys.
Start them together at the SQLite boundary. Does the reader consistently see
either the empty table or just task 3? Require real evidence of both outcomes
among overlaps. Explore both orders separately from the four-job workload.

This scope excludes group commit, failures, in-round deletes,
other database users, worker queues and general SQLite isolation claims.
