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
