# Can an old reply undo a newer edit?

Two isolated Chromium contexts and the Go CLI prepare edits to the same open
task. Release all three sends together. Let SQLite choose the order. Check the
winner in both registers, then deliver a read and an update acknowledgement
on either side of later CLI broadcasts. Disconnect the second browser for two
more writes and compare both registers with the CLI and SQLite after reconnect.

The second model asks whether an old reply can bring back a deleted task or
undo a move. Pair a browser update or move with a CLI update, move or delete.
For each pair, let the CLI act before the browser sends, after the browser
receives its reply, or while the browser holds the reply. A second browser
observes both writers without delaying messages.

Run `python3 -B test/run_multi_client.py --output /tmp/nrc-multi-client` from
the repository root. Use a fresh directory. The runner builds the server and
CLI from a temporary snapshot and uses the local Chromium fixture. It needs
Odin, Go, Python 3.11+, Playwright with Chromium and the Specular Lite prerequisites.

Inspect `traces.json` for the received frames and cache/DOM pairs, and
`mixed.json` for the 18 operation schedules and an extra run with the active
status window loaded. `summary.json`
records the source tree, SQLite history, replay witnesses and search results.
The [source analysis](analysis-report.md) explains what the test delays.

## Can a late reply restore a deleted note, comment or link?

Run `python3 -B test/run_graph_model.py --output /tmp/nrc-graph` separately.
One browser updates a note, adds a comment and links the note to another note.
The second browser edits or deletes the first note after zero, one, two or
three replies have reached the first browser's handlers. Check each callback,
the comment count and both link indexes. The second note must survive.
Compare both caches with SQLite and check the first note's history.

## What if a client sees only part of a task deletion?

Follow a task through two levels of comments to a document. Link a surviving
note to the task and to the nested comment in opposite directions. Stop one
socket at each interior boundary of the six deletion frames. Check its offline
cache, the new session before reads and the result after explicit reload.

Race a comment edit and a new reply against deletion. Force each serialization
as a control and delay both successful replies past deletion. In an atomic CLI
batch, rename another task before deleting the root. Check both commit and
failure after the delete, including every history row and both client caches.

## Can a second reconnect finish an interrupted read?

Two browsers edit the same child document twice. In each round A also posts
a comment. Let B edit before, between or after A's writes, then run without
ordering the two senders. Stop A's dispatch at different points in both rounds.
Each outstanding request must report the disconnect once. Check the actual
commit order independently in SQLite, even when A saw no acknowledgment.

Interrupt the first document refresh, write again and reconnect. A must reload
the latest document and both comments without a manual read of those records.
If B deletes the parent instead, neither browser should retain descendants.

## What did a disconnected writer commit?

A sends an update to a child document. Drop the packet before forwarding it,
or detach A while the executor holds the transaction open or has just committed.
Compare each case with a normal acknowledgment. Can A retry the identical
operation without rewriting B's later edit or notifying B twice?

Check the document, history and receipt at the cut and after publication.
Let B edit before, after or concurrently with A's explicit retry. A changed
payload under the same key must fail. If the first packet never arrived,
the retry is a new write and can replace B's edit.

## Which version does the note editor protect?

Two browsers read one note. If both patch that version, only the first
commit should change the note. Retry the stale patch, then read the winner
and submit an explicit merge under a fresh ID. Replay the original winning
operation and check that the merge survives.

At the editor, distinguish a peer changing the title from a peer changing
the text or its format. The former should survive a local save. The latter
should stop the save and leave the draft available for comparison. Also
let the peer commit after the editor has already encoded its patch.

## Can a stale transaction delete a newer record?

Give two CLI processes the same nonzero `updated_at` for a task or a Document.
Compare the direct update and delete commands with atomic batches. Can a
guarded preview change preserve the existing body and can the winner replay
through the same command after deletion?
Try two updates, an update against a delete, and two deletes. Force each order
and also launch the processes together. Exactly one write should commit.
Repeat the loser alone and after a task creation in an atomic batch. Neither
attempt should change the database. If the target survived, delete its new
revision. Replay the winner and check that the record stays absent.

## Which unversioned writes overwrite unrelated edits?

Hold a browser packet before transmission. Commit a CLI operation on the
same record, then release the packet. Reverse the order as a control.
A title update should leave color alone. A priority drop should leave the
title alone. Distinguish those accidental writes from two commands that
both specify the same field. What happens when a full Document replacement
follows a preview patch, or when an edit crosses a delete?
