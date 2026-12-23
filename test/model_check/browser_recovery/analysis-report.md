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
