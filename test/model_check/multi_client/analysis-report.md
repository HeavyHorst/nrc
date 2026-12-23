# An acknowledgement can arrive at the handler after a newer edit

`sqlite_task_commands.odin` sets `next.updated_at` to at least the previous
value plus one. The title `Rev1` can therefore be newer than `Rev3`. The probe
compares full timestamps as BigInts and checks the ordered titles and actors
against `history` through a separate read-only SQLite connection.

`client/tasks.js` merges exact reads through `mergeTaskRead`. `handleTaskUpdated`
used to replace the cache unconditionally. Holding the Rev5 acknowledgement
until after Rev6 made the cache revert to Rev5. A later list refresh could hide
the error, so the probe samples the cache and callback in the same JavaScript
turn as dispatch. A defers query and list pages until it processes either the
ACK or the Rev6 broadcast. Otherwise a background refresh could expose Rev5
before the ACK. `dispatch` records A's actual handler order through Rev6.
Disabling the timestamp check in the temporary client must
reproduce that specific failure. The socket delivers bytes in order. The probe
delays dispatch in `ws.onmessage`; this does not establish a natural transport race.

## Trace boundaries

`Write` folds the first three commits and their ordered deliveries into commit
ranks. The CLI barrier sits immediately before `SendWithOperationID` in the
temporary `root.go`. Each browser holds its encoded update before `ws.send`.
The clients can race, but a particular run need not overlap inside SQLite.

| Event | Observation |
| --- | --- |
| 10 | Both registers after the three edits |
| 11, 12 | Exact read dispatch and Rev4 broadcast, in either order |
| 13 | A holds its ACK while B sees Rev5 |
| 14, 15 | ACK dispatch and Rev6 broadcast, in either order |
| 16, 17 | B clears its cache and stays offline through Rev7 and Rev8 |
| 18 | B reloads the task. Both caches and rendered titles agree with SQLite. |

TLC first matches the observed writer order and all nine checkpoints. Six
altered histories must have no complete witness. The independent search allows
six writer orders and four dispatch schedules. It checks freshness, offline
isolation and convergence at the final checkpoint. A separate witness reaches
both delayed replies in one run. Four model mutations must violate their
respective invariants. The model groups the two offline writes and assumes a
successful reload. It does not prove eventual reconnect, cover partial cache
eviction, moves or deletes, or enumerate arbitrary transport schedules.
