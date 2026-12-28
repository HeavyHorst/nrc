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

## Reconnect after a partial cascade

`sqlite_delete_record` removes links and then descendants before the task.
The deleting browser removes the direct link in its task handler. Other
subscribers receive a separate link deletion. `cascade.mjs` checks membership
at both endpoints of each link, comment counts and records after each handler. It closes the
socket at a dispatch boundary and ignores the rest of that socket's frames.

The first cut exposed a stale document. Startup refreshed comments, but an ID
lookup merged only returned rows. A deleted document therefore survived even
a forced lookup. The client now drops child records and link indexes during
session initialization, reloads cached child IDs and refreshes links for the open task
or note. A separate browser control leaves the Notes register and a note
inspector open without a hash route. After another client deletes one of two
tasks, the surviving child note and link must appear without probe reads.
The browser then opens that child note. A second disconnect and deletion of
its parent must remove the note from both the register and the inspector.
The probe skips document eviction in a disposable client and requires the
first cut to reproduce just the stale document. After rollback, explicit reads
must recover the intact graph.

`run_cascade_model.py` checks the ordered history, persisted records and RPC
outcomes before matching each socket separately against `Cascade.tla`. The
model uses the successful prefix of the two writes. It does not infer their
physical overlap from concurrent dispatch. It stages a fixed deletion order
and explores delivery cuts, delayed acknowledgments and transaction outcomes.
The injected constraint error follows the real batch delete in
`sqlite_transactions.odin`. It exercises rollback and discarded broadcasts,
not disk failure. The model excludes intermediate database visibility,
cross-socket timing, arbitrary graph shapes, repeated reconnects and cuts
combined with successful competing writes.

## Two reconnects during competing writes

`repeat.mjs` uses two Chromium contexts and the normal server. Both writers
edit one task's document. A also creates a distinct comment in each round.
The probe pairs each acknowledgment with the other browser's broadcast by
stream position, opcode, ID and preview. It checks request IDs separately
per socket. The same numeric correlation can belong to different writers.
Each of A's callbacks records its own round and operation independently of
the reply. Swapping those labels while keeping reply IDs intact must fail.

After a chosen prefix, A records incoming frames without dispatching them.
The socket closes after the server has answered. `clearPendingAssetRpc`
reports the unresolved requests as disconnected. That result says nothing
about whether the writes committed. The runner checks the ordered history
and final SQLite rows, including comment identity and parentage.

Both reconnect probes compare the cache at `ServerReady` arrival with the
offline snapshot. The recovery identity lookup may still be pending. The
models' `Ready` step samples the synchronous part of `initializeSession`
after both prerequisites, before any startup read response can arrive.

On the first reconnect, `refreshChildAssets` can lose the response while
the next pair of writes commits. The probe records the withheld document
page. The second reconnect must recover the document preview using
`childRefreshIds`. The model does not check the full document body.
An unrelated note read fences startup requests without loading the document
or its comments. In a disposable client, clearing the IDs before the read
finishes leaves both comments present but the document missing.

`Repeat.tla` explores both rounds, all three writer orders, delivery prefixes,
interrupted startup and optional parent deletion before or after the second
close. The replay joins both socket observations in a single transition per
write. It checks application dispatch, not relative network timing or physical
overlap of SQLite calls. The bounds exclude uncommitted sends, write retries,
browser restarts and more than two reconnects.

### Large comments require multiple pages

The separate browser control creates five 48,000-byte comments on one task
and a sixth on another. While A is offline, B deletes the second task. The
former unpaged full-content request exceeded the 128 KiB response limit.
The activity preview read restored all five IDs but none of the five bodies.
`sendListComments` now uses the existing paged snapshot reader. The control
compares each surviving body with its original text and checks the deleted ID.

## Disconnect around SQLite commit

`boundary.mjs` routes A's WebSocket through Playwright. The lost case records
the encoded update but never forwards it. In the other disconnect cases the
disposable build pauses `workspace_db.execute_group` just before or just after
`commit`. SQLite's autocommit flag distinguishes the two stops. The worker
continues until `connection_close` detaches A. An independent reader takes a
snapshot before the probe releases the executor. The worker then calls the
completion with no requester and B receives the update. The probe checks
the order of release, callback and `send_shared_to_subscriber_entries`.

`sqlite_execute_operation` looks up the receipt before dispatch. A retries
with the same operation ID, identical inner bytes apart from correlation,
and the same login. On a hit, `handleAssetReplay` requests the current asset.
The probe checks the preview and body in frames, callbacks, both caches and
SQLite. A third submission changes the content under the same ID and must
produce a conflict. In the client mutant the retry uses a new ID. B sees
values 2, 3, 2 and history records three updates instead of two.

The middle case holds the outgoing GetAsset until A sees B's edit. The
stale case holds the response instead. The raw responses carry 3 and 2
respectively, but both callbacks must return 3. The latter deliberately
changes delivery order in Playwright. It does not imply TCP reordering.
The matcher folds a repeated packet into one attempt only after observing
a matching overload refusal and identical bytes on the next send.

`Boundary.tla` groups the first attempt into a cut and a completion. It
orders the peer write and retry by worker callback order. In the middle and
stale cases `Sample` consumes the SQLite read result before serialization,
matched by workspace, correlation and asset ID. Other schedules let TLC
place the snapshot without claiming direct evidence. `Read` checks the raw result
and the merged callback at delivery. The race starts both sends without
a barrier inside SQLite. The model covers one document, two browsers, one
successful group commit for the accepted first attempt and one explicit
retry. It excludes crashes, failed commits and retries before publication.

## Optimistic note updates

`writeNote` reads the current note before sending a patch. Before the fix,
this read could silently give an old draft a new version. In two Chromium
contexts, saving `Local draft` replaced `Peer text` and reported `SAVED`.
Changing just the format on the peer also let the draft reset it to Markdown.
The editor now compares the original text and format with the preflight
read, while taking the latest title, tags and project from that read.

`optimistic.mjs` drives the editor and separately submits two transaction
patches with the same `updatedAt`. It forces both orders and also starts
both calls without ordering them. In the late editor case it holds A's
encoded write until B's update reaches A. `sqlite_transaction_prepare_records`
rejects the old guard in that window. The batch rolls back before recording
a receipt. `sqlite_execute_operation` checks for a receipt before validating
the version, so repeating the winning operation after an explicit merge
returns the original ID without publishing another change.

`Optimistic.tla` ranks SQLite revisions by history length after checking
timestamp order, exact 64-bit guards, transaction IDs, result bytes,
subscriber updates and final reads. Each ordered patch compares the resulting
body, format, revision rank and receipt identities. In the race the first
reply has no intermediate database sample, so it cannot earn direct credit.
One model step represents one serialized patch. The race does not require overlapping
SQLite calls. The client mutant removes the body comparison in a temporary
checkout and must reproduce the original overwrite. These checks cover
the note content editor and guarded AssetPatch requests, not unguarded
UpdateAsset calls or automatic text merging.

The browser probe also runs seven delete and checkbox controls outside the TLA+ replay. Hold a
checkbox patch while a peer edits the note, then check the rejected ACK,
the saved text and the receipt set. Without the peer edit the patch commits.
For both tasks and notes, change the record while the delete dialog is open.
The rejection must leave the draft visible. The successful cases evict an
intermediate parent or the selected note before confirmation. The requester
must remove the detached child and its parent's link, or count the deleted
note once, even though the transaction result only names the root. Deleting
a task from the palette must also close an open child note that a filter
has removed from the cache.

## Guarded updates and deletes

`run_guarded_model.py` reads a version from SQLite. It runs each schedule
twice: once with a JSON integer in `nrc batch apply --atomic`, then with
`--if-updated-at` on the direct CLI commands. `compileAtomicBatch` encodes that
version for TaskPatch, AssetPatch, TaskDelete and AssetDelete. The task planner
in `sqlite_transactions.odin` and the asset planner in `sqlite_transaction_records.odin`
reject missing records and mismatched nonzero versions. The outer operation
receipt lookup runs first, so a committed retry can succeed after deletion.

`Guarded.tla` explores both serialization orders. In forced orders the first
observation compares the winning CLI result and the SQLite state before the
losing request. In races it checks only the winning reply until both finish.
Later snapshots follow each retry, batch and fresh delete. The matcher checks
history, receipt bytes, target IDs and the untouched description or payload.
The task planner can advance the task ID counter before rejecting a stale
second operation. Both ID counters must return to their initial values.
The campaign does not require the prefix task to have reached insertion.

The two CLI processes use one fixture identity and separate connections.
Concurrent launch does not establish overlapping SQLite calls. This campaign
covers task titles and Document previews. It excludes unguarded writes,
browser caches, special asset types and child records. A disposable server
build omits the version comparisons to test whether the matcher detects two
commits against one version. The ordinary build keeps those checks intact.

## Guarded operation envelopes

Can a stale write consume its operation ID, or a retry apply twice after
deletion? `TestGuardedEnvelope` sends the five supported inner opcodes to
one real server. For each ID it sends a future revision, a stale one, the current one,
a changed revision and no revision. After both deletes it retries the
original requests with new correlations and upload timestamps.

`TestGuardedCommit` separately kills the process immediately before and
after SQLite commits a guarded task update. After restart, a second client
must see one update on a fresh commit and none on receipt replay. A later
task creation marks the end of the observation window. The runner records
these two checks separately from the model replay.

`sqlite_execute_operation` checks the receipt first. On a miss the task,
asset or cascade handler compares the revision in the writer savepoint.
The probe checks the reply and correlation, reads the affected rows and
compares full SQLite snapshots around refusals and replays. `Envelope.tla`
projects the replies, live records, attachment counts, history and receipts.
It explores other orderings with one task, one Document and one key per
opcode. The model abstracts revisions to increasing integers. It does not
model binary uploads, other principals or simultaneous SQLite calls.

## Unversioned writes

`sqlite_update_or_move_task` reads the current task. It keeps a color or
priority when the request carries 255. Zero is an explicit color reset.
Two CLI title commands sent zero and cleared a peer's color. The browser's
priority drop sent the cached task and restored `Original` after the CLI
renamed it to `CLI`. The corrected commands omit unrelated fields using the
existing sentinels. The short Go encoder used by `task attach` follows the
same rule. The campaign does not upload files.

`unversioned.mjs` uses the real drop handlers, browser senders and CLI.
The priority drop now guards the revision captured on drag start. When
the CLI commits first, the browser must leave both title and priority alone.
The disposable drop mutant removes that guard. Other modes exercise the
legacy senders without a guard.
It holds the encoded browser packet before `ws.send`, then takes a SQLite
snapshot after each writer. The matcher checks the target, correlation,
actor, changed fields, timestamps and new operation receipts. Values come
from SQLite, not from response payloads or the rendered browser cache. The TLA+
model chooses either serialization. Browser deletes in modes 6 and 8 run
only after a CLI edit. Modes 9 and 10 test both orders with CLI deletes.
The campaign does not measure concurrent execution inside SQLite.

The policy probes deliberately seek counterexamples. Both title writers
and both movers can succeed. A delayed full `C_UpdateAsset` replaces the
preview and payload. Sequential `asset.update` only patches supplied fields,
while standalone `asset update` writes an empty payload when omitted, as
documented in the CLI guide. An unversioned delete can remove a newer edit.
Operation IDs deduplicate retries but do not compare revisions. Use the
guarded transaction path when a stale write must fail.

The Document scenarios exercise the shared sender, not each consumer.
Appointments, reminders, slice editors and note attachment replacement
also use full writes. Their form state, attachment sets and domain rules
are outside this model.
