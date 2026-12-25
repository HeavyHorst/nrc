# Backup and restore

The original backup script continued after `compose ps` printed a service and
exited 13. It also reused a previous `.partial` directory, deleting its manifest
on a copy failure, and nested a new backup inside an existing final directory.
The script now checks discovery results, reserves its own staging directory and
refuses to replace an occupied destination. The archive format stays the same.

## What the runner observes

`BackupPublish.json` records success, partial discovery, occupied staging and
final paths, a failed copy after a successful one, invalid data in the last
archive with matching checksums, and both empty and populated directories
created immediately before `mv`. Each row records the case, a fixed
fixture ID, stop and restart markers, preservation of existing contents, the
published archive count and exit success. The modified script in
`ignored-discovery.json` suppresses the discovery error and stop-list check. It publishes four
archives after stopping only the server. `clobber.json` records a second
script mutation that replaces an empty destination. Both must fail replay.

`BackupRestore.json` crosses two generations with three manual extraction schedules:
uninterrupted, database first then SIGKILL, or files first then SIGKILL. Each
row records the generation and schedule, partial directories, restored row
and blob counts, refusals, POSTs, replay flag, final rows, pending journal
and matching downloads. The probe also checks operation IDs, asset IDs,
attachment references, workspace grants, quarantine bytes and SQLite integrity
on the populated shard. It removes or substitutes each volume in a scratch
directory and checks that the original checksum list rejects it.

The CLI exits after confirming the second write but before removing its local
journal. With the newer backup, retry returns the saved ID without uploading.
With the older one, the proxy rejects both attempts with HTTP 403, even when
the local file returns. The probe explicitly uploads the original bytes to
the workspace before retrying the pending write. That retry creates a File.
There is no guarantee of exactly-once effects across a rollback of receipts.

## Managed restores isolate old retries

`RestoreGate.json` tests `docker/restore.py` with each of the two snapshots.
The probe substitutes each archive and the pair descriptor separately. It also
recomputes archive checksums around a wrong grant or a same-size damaged blob
to exercise validation after extraction. Rejected restores must publish no
directory. Cases 1 and 7 restore the same snapshot to separate destinations.
Each gets a different scope. On both initial start and restart the probe
derives the expected CLI journal path from the browser header and checks the
lock created there by an old retry. It removes the test lock between starts.
Rows record the generation, case, published directory, stable scope, CLI match, refusal,
retained journal, visible File count and upload activity. When staging fails,
no services run and their observations are zero. The header check does not
exercise a live browser. Manual extraction remains a control without rotation.

## Limits

The runner matches each case's observation vector at the terminal state
before exploring each finite model. TLC enumerates the specified cases.
It does not explore arbitrary interleavings of implementation steps.
`summary.json` records the source tree, replay witnesses, changed observations,
exhaustive searches and invariant violations for deliberate model changes.
The models abstract intermediate I/O. The fixture substitutes Docker commands
and identity lookup. It runs real archive tools, NRC, SQLite, the Go proxy
handlers and CLI. The restore is an operator procedure in disposable directories.
This does not test a Docker daemon, power loss, simultaneous writers, other
services' data formats or a production restore.
