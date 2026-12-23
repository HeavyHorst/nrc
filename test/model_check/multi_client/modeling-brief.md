# Can an old reply undo a newer edit?

Two isolated Chromium contexts and the Go CLI prepare edits to the same open
task. Release all three sends together. Let SQLite choose the order. Check the
winner in both registers, then deliver a read and an update acknowledgement
on either side of later CLI broadcasts. Disconnect the second browser for two
more writes and compare both registers with the CLI and SQLite after reconnect.

Run `python3 -B test/run_multi_client.py --output /tmp/nrc-multi-client` from
the repository root. Use a fresh directory. The runner builds the server and
CLI from a temporary snapshot and uses the local Chromium fixture. It needs
Odin, Go, Python 3.11+, Playwright with Chromium and the Specular Lite prerequisites.

Inspect `traces.json` for the received frames and cache/DOM pairs. `summary.json`
records the source tree, SQLite history, replay witnesses and search results.
The [source analysis](analysis-report.md) explains what the test delays.
