# What the four traces exercise

Each trace starts seven requests while R5 holds a SQLite snapshot. The worker
receives W2 and W3 before releasing R5. The table shows the first group and the
state read from a separate connection after both lanes stop.

| Fixture | First group by request ID | Stored task IDs | R6 finds task 2 | R7 finds task 3 |
|---|---|---|---|---|
| Mixed | 2, 3, 4 | 1, 2, 3, 4 | Yes | Yes |
| Rejected savepoint | 2, 3, 4 | 1, 2, 4 | Yes | No |
| Held stream | 2, 3 | 1, 2, 3, 4 | Yes | Yes |
| Failed commit with spool | 2, 3 | 1, 4 | No | No |

In the held stream trace, R6 passes R7 and completes between W3's two chunks.
The worker checks their distinct frame scopes. In the failed commit trace W3
returns one error with no frame. Only this case exercises explicit rollback.
Every base action appears across the four logs. `summary.json` records measured
overlaps and counts. Scheduling can change the grouping of later requests.
