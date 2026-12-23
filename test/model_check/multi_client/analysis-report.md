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

## Moves have no timestamp

`sqlite_update_or_move_task` increments `updated_at` for both operations.
`S_TaskUpdated` carries the whole task. `S_TaskMoved` carries status, position
and completion metadata, but omits `updated_at`. If the browser sent a change
while another change was pending, the order in which the handlers run cannot
tell which move won. `reconcileTaskAck` reads the task again when the two
changes cannot be ordered by timestamp. A delete marker takes precedence:
the caller receives `Task not found` and no row reappears.

`mutations.mjs` captures socket arrival and handler order separately. Browser A
updates the title to Rev2 or moves to TODO. The CLI sets Rev3 and IN PROGRESS,
moves to IN PROGRESS or deletes the task. Browser B checks the broadcast order.
SQLite history distinguishes a committed write followed by deletion from a
write rejected after deletion. Both leave the same empty register.

`Mutations.tla` allows either writer to commit first. Mode 0 delivers A's reply
before the CLI writes. Mode 1 delays A's reply. Mode 2 holds A's outgoing packet
until the CLI broadcast. The trace records the cache immediately before and
after releasing the gate, both final registers, A's callback and the SQLite row.
The tens digit identifies the title and the units digit is status plus one.
Zero means absent. A move callback contains only the status code plus one.

The model folds B's ordered deliveries into commits and records their payloads.
The probe checks the visible title button and status on each row. When a move
overtakes an update ACK, one run lets a full read supply the committed title
first. The extra run loads the active window and defers reads so the old title
remains until reconciliation. The ACK must preserve IN PROGRESS in both runs.
The model assumes a successful exact read for a surviving task. It checks title
and status, not column position, notifications or arbitrary interleavings of
more than two writers. The client unit test separately delivers a delete while
the exact read is outstanding and tests two overlapping reads in both orders.
Removing the update guard in the disposable
client must reproduce the deleted row immediately after ACK dispatch.

## Deleting a note also removes its links

`sqlite_asset_delete.odin` sends the direct link deletion to other subscribers.
The browser that deletes the note gets the note deletion and must remove the
link from both indexes itself. Before the fix, that browser kept the link.
On the other browser, dispatching three held replies after the delete brought
back Rev2, its comment and the link, in that order. The probe holds JavaScript
handler calls after receipt. It does not reorder WebSocket bytes.

`graph.mjs` samples both sides of each held handler and the second writer's
cache immediately after its reply. It checks the raw adjacency sets because
the public lookup filters out IDs whose edge row has already disappeared.
The seven values are the note revision, comment presence, comment count, link
presence, membership at each endpoint and presence of the second note. The
runner checks exact IDs, parent, relation and previews in SQLite. It projects
the one link row onto the three link positions for comparison.

`Graph.tla` starts after the first three writes commit. It groups the second
writer's action and its broadcasts into one step. Reads may fill the cache
between batches, never inside a synchronous batch during replay.
The browser preserves reply order; the independent search
allows all three replies in any order. The runner first matches all eight
histories, then changes individual observations and requires replay to fail.
It checks that late edits and deletes are reachable and tests each invariant
against a changed model. Separate browser runs remove the deletion guard or
skip target index cleanup in a temporary source copy. The bounds exclude reconnects, nested comments,
other asset types and partial delivery within a cascade.
