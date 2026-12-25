# The binary, File and link have different commit points

`storeUpload` in `services/auth/tailscale-proxy/main.go` names bytes by content
and publishes them by rename before granting the workspace access. A lost
HTTP reply leaves no File request. The Go race test covers the production
handler separately. The browser fixture serves the same content IDs from
memory and runs the real Odin server for SQLite writes.

`client/files.js` saves the attachment header, encoded metadata and two keys
before sending the File request. `client/detail-ui.js` saves a comment and
one key before calling the composer callback. `sqlite_execute_operation`
replies to a repeated key without another domain write. On resume, the File
dialog checks existing links. If the first edge committed, the second pass
needs no edge send. Cut 5 instead captures the original packet at `ws.send`
and transmits it on a separate connection after the resumed client's empty
read. Both sends reach the real server. The second must return opcode 186.
A comment finishes when its create is confirmed.

`probe.mjs` records POST (1), browser close (2), explicit retry (3), and
outgoing and correlated incoming WebSocket opcodes. Internal model steps
use 0. The final vector contains the cut, POST count, create sends and unique
keys, link sends and unique keys, asset and edge counts, then journal counts
before retry and after confirmation. The probe checks IDs, targets and content
outside TLC. The model represents one pair of keys by one generation number
with disjoint receipt ranges. The runner requires a full event match and
terminal vector for each trace and rejects a trace with the wrong final reply.
After exhaustive search the runner requires witnesses for two post-commit
restarts and an edge receipt hit. Model mutations replace the saved create
or link key, clear the journal early or skip the required link. A separate
client mutation in the disposable checkout generates fresh link keys. The
probe must find two persisted edges in that run.

## Browser and CLI share one blob

`storage.mjs` serves the client from the publication fixture. Only identity
and static hosting replace deployment services. Uploads, confirmation HEADs,
downloads and WebSockets use the Go proxy. NRC writes SQLite. The probe waits
for the blob ID in Chromium's profile log before killing the browser and checks
the whole saved entry on restart. It withholds replies at `ws.onmessage`, so
the client cannot update its journal after the corresponding commit.

Only cut 1 leaves an orphan. After GC quarantines it, a retry must stop on
404. The CLI then uploads the same bytes. The harness kills the proxy and CLI
after rename but before directory sync. Separate proxy runs inject file and
directory sync errors. The original browser got HTTP 200 because it sent an
ordinary HEAD. Removing the confirmation header in the frozen client must
reproduce this result. The test does not infer a lost file from that 200.

Both tabs queue their encoded creates before either reaches NRC. In order 1
the CLI commits first. In order 2 the proxy holds the CLI upload response
until both tabs finish. Order 3 releases it between the File and link writes,
which is possible only if the link was absent. The model represents the CLI
database write, not the elapsed upload time. At each send barrier the probe
checks both journals and reads the CLI receipt from SQLite. A client mutant
clears the journal on File creation and must fail before either link is sent.
The probe matches receipt opcodes and result IDs to the two distinct Files
and the typed RelatedTo edge from the company to the browser File. Both Files
must reference the same bytes. For cut 1 it removes the active copy while offline, runs GC again
and compares the restored download byte for byte.

`BrowserStorage.json` records cut and CLI order, initial File, edge and journal
counts, active and quarantined copies after GC, three refusal counts, the CLI
receipt at the create and link barriers (zero for a skipped barrier), browser
create and link sends, final File, edge, attachment and journal counts, download
equality and restoration. TLC matches these checkpoints, not a syscall trace.
The shared runner changes each observation column, explores the bounded model,
requires a late restore witness and checks one mutation per invariant.
