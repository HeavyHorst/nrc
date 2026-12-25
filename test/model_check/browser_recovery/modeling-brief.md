# Can a browser restart duplicate a file, link or comment?

Start one submission on a fresh target. Close Chromium and reopen the same
profile. Wait for explicit user input. Check that the client sends no upload,
create or link on startup, reuses saved keys, and clears the journal only after the last
confirmation. Read the records again and compare downloaded bytes.

Cut 0 loses the HTTP response after storage, so the user selects the file
again. Cut 1 stops before the first File send, after the journal write.
Cuts 2 and 3 withhold the File or edge reply from the application. Cut 4
withholds a task comment reply. Cut 5 delays the first link until the resumed
client has already checked for links. Each trace has one restart. TLC explores
up to two, including requests lost before the server writes them. The probe
also checks an unavailable identity service, a missing binary, a stalled
HEAD request, an edited comment and changes to surrounding whitespace.

Restart recovery requires a valid `X-NRC-Recovery-Scope` from the proxy
before the first submission. A legacy proxy with no scope and no existing
journal only supports retries while the page stays open. The model assumes
one active tab, stable account and server data, unchanged submission, and
persistent browser storage. It excludes storage eviction,
external deletion, direct task attachments, multi-tab races, browser process
kills and power loss. It checks safety, not eventual user action.

## Can two tabs recover one File while a CLI upload uses the same bytes?

`BrowserStorage` starts after the original upload and journal save. Cross the
three File cuts (before send, withheld File reply, withheld link reply) with
a CLI write before or after the tabs, and between create and link when the
link is missing. Kill Chromium, the Go proxy and
NRC. Run offline GC, then reopen the persistent profile. A missing blob or
failed sync must leave the journal intact. A successful recovery must leave
two File records for two distinct operations, two attachment references to
one readable blob, and exactly one link to the browser File.

The model assumes one workspace and login, a flushed journal, cooperating
tabs, one CLI operation and a proxy that supports confirmation. The experiment
uses real process death, not power loss. It does not cover concurrent online
GC, storage eviction, arbitrary client versions or progress without a retry.
