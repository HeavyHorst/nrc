# Where a retry can change the result

`appendTaskFiles` reads the task once. Re-running it after a lost acknowledgement would merge a second attachment or use a different `updated_at`. `commandFiles` prepares an NRC content ID and `startPending` freezes the encoded task body and guard before `runPending` publishes any file. The lock serializes writers in the same local scope. `savePending` replaces the entry after each confirmed POST. An interrupted replacement leaves the preceding checkpoint usable.

`Session.SendGuardedOperation` rebuilds the envelope from those bytes. `sqlite_execute_operation` looks up the receipt before checking the target. A peer can change or delete the target between the two sends. Without a receipt the old revision must fail. With a receipt the retry must return the original ID without touching any durable rows. A refused write stays pending until discarded.

`TestCLIRecovery` runs a separate CLI with a temporary home, one real NRC server and a recording proxy. Cuts 1–6 stop before file publication, after publication before HTTP reply, before forwarding the guarded frame, immediately before and after SQLite COMMIT, and before delivering the observed acknowledgement. The two COMMIT cuts kill and restart the server too. For each cut the peer does nothing, edits or deletes. The trace records cut, peer, initial and final receipt counts, live tasks, live attachments, successful POSTs, outstanding journal entries and response class. The probe also compares the original guard and wire bytes, the file metadata and complete SQLite rows. Changed-account retries must make no writes. No inference from a sleep or a timeout counts as a commit.

The last two columns count changed-account handshakes and record whether the fixture removed an unreferenced upload. The fixture simulates the effect of garbage collection without running the collector. The CLI checks availability with HEAD and restores missing bytes from the original source if the guard can still match. Response 3 means a version conflict and 4 means a missing task. An unrelated CLI error fails the probe.

Only completed histories are projected into TLC. Internal actions are unobserved. The model allows a peer before or after retry admission and another account to attempt a retry. Replay constrains only the observed projection. Independent exploration then checks the full bounded relation, including discard. Negative observations and transition mutations are separate checks. The model does not generalize one-file task histories to other command types or prove that an arbitrary HTTP proxy is content-addressed.

## A receipt survives deletion

`Assets` and `Tickets` share the receipt transitions in `Records`. The proxy closes the connection before forwarding `C_Operation` (cut 1) or after reading the server acknowledgement (cut 2). A separate CLI process then edits or deletes the target before retry. The probe compares the two frames byte for byte and checks the returned ID against the lost acknowledgement. SQLite must match the post-peer snapshot on replay or refusal. These cases interrupt delivery, not SQLite itself.

Each row records cut, peer (none, edit, delete), command kind, receipt count before the peer and after retry, target presence, response class, pending entries and dependent rows. The four response classes are fresh commit, replay, conflict and missing target. The probe checks the exact server error before encoding a refusal.

The probe checks the first commit before a peer can erase it. This includes the note text, File content ID, ticket body, entry recipient and the timeline projection in `ticket_entry_metadata`. The model also explores edits and deletes after retry admission and after a new record commits. Real peers act before retry and only on pre-existing targets.

`Assets` distinguishes note creation, guarded note update and File creation. Only the File needs an attachment row. `Tickets` distinguishes ticket creation, a public reply and an internal note. `ticketCreate` embeds the parent revision in a public reply. `sqlite_mutate_asset` checks that revision before parent existence, so a missing parent means conflict for a public reply but missing target for an internal note. Changing the requester allows an internal note but must prevent an uncommitted public reply. Deleting the parent removes its entries without erasing the original receipt.

## One checkpoint covers one file

`MultiFile` follows `runPending` through two different task-create attachments. Cuts 1 and 2 kill the CLI before and after the first HTTP save, cuts 3 and 4 around the second. The proxy withholds the response at each cut. A changed unconfirmed source must stop the retry before another POST. A missing confirmed blob requires a restore before the second upload. The probe compares both byte strings, the journal paths and the stored attachment ordinals.

Rows record cut, fault (none, changed source, removed blob), confirmed count at death, successful saves per file, new receipts, new attachment rows, pending entries and refused retries. The model covers one interruption and at most one fault. It does not explore another interruption during restoration or a concurrent collector between HEAD and commit.

## The journal lock and the SQLite receipt cover different races

`runPending` holds the scope lock from before `readPending` until after cleanup. On Linux a killed process loses its `flock`. `Retries` starts with a File upload killed after publication but before the HTTP reply. It then kills two successive retry processes at HTTP save (1), before frame forwarding (2) or after the server response (3). After cut 2, the fixture can remove the unreferenced blob and kill the next process during restoration. Cut 3 already references the blob, so the probe excludes (3,1).

After the third kill the probe starts one final retry or two with separate copies of the journal. The proxy waits for all outbound frames before forwarding any, then holds all replies before delivering any. At both barriers each journal must still contain the pending operation and its confirmed upload. A separate CLI using each home must report lock contention without changing the journal or sending a write. The probe also checks contention at the two earlier retry cuts.

Both clients must get the same File ID. The probe observes overlapping requests, but SQLite may serialize them in either order. If neither earlier cut observed a commit, the final database check establishes only the net effect of the competing requests: one receipt, history event, asset and attachment. There is no intermediate snapshot between the two replies. The retry mutations test the model. Only the separate workspace-omission control rebuilds a changed CLI.

`Retries.json` records first cut, extra journal count, second cut, then (confirmed uploads, receipts, cumulative saves) at each retry death. The remaining fields record removal, lock refusals, total saves, fresh and replay replies, leftover entries and final receipts. TLC matches those observations and independently explores both execution and cleanup orders. This bounds CLI process death, not machine failure, server restart or arbitrary numbers of retries.

## A retry can lose both processes at COMMIT

`Combined` starts after the original CLI dies with the HTTP reply withheld. The first retry dies at HTTP publication (1) or just before forwarding its request (2). The next retry reaches the real SQLite receipt transaction. The test interposer stops the server before COMMIT (4) or after COMMIT returns successfully (5), before any reply. The harness kills and reaps the CLI first (0) or the server first (1). For server-first runs it sends SIGSTOP to the CLI to prevent normal EOF handling. The server restarts on the same directory without the interposer. The proxy and blob store stay up.

The probe reads SQLite before starting either final CLI. Before COMMIT it expects the seed rows. After COMMIT it expects one matching File with its history, attachment and receipt. The final CLI results must agree on the entity ID and match the receipt. The probe compares all selected rows across replays. The two final submissions use the same barriers as `Retries`, with the same limit on observing intermediate SQL states.

`Combined.json` records commit cut, kill order, first retry cut, confirmed count and total saves at the first retry death, then confirmed count, reopened receipt count and total saves at the paired crash. The last six values are lock refusals, total saves, fresh replies, replay replies, remaining journals and final receipts. TLC matches these checkpoints, not a complete syscall trace. The model explores both final execution and cleanup orders. It does not cover power loss, proxy restarts or an unpaused CLI handling EOF.

## Proxy publication and offline GC

`test/run_proxy_gc.py` instruments a frozen copy of the proxy. A loopback listener runs `proxyHandler` with a fixed WhoIs test identity, a workspace policy and the production storage lock. The CLI uses HTTP and WebSocket through that process. The test does not start a Tailscale network. The Go race detector covers the E2E harness, not the child binaries.

Cuts 1–3 kill the proxy after closing a temporary file, after renaming it to the content ID, or after publishing the workspace grant. The handler cannot advance beyond its barrier. The CLI must keep its pending entry even when the file and grant already exist. Cut 4 holds two publishers before rename. Two independent homes send the same bytes under separate operation IDs. Each returned ID must match its own receipt, File, attachment and history. The model permits either publication and commit order. The probe does not determine the SQLite winner.

Before staging cleanup, cut 1 left a 16-byte `.upload-*` file alongside the recovered blob after the last sweep. SIGKILL prevented `publishUploadFile` from running its deferred removal. The collector skipped the file because its name was not an attachment ID.

Cuts 5 and 6 stop the receipt transaction before or after COMMIT. The test kills the CLI and runs the real collector three times: the server lock must refuse the first attempt, the proxy lock alone must refuse the second, and the offline run must succeed. Only an unreferenced blob may move to quarantine. After restart, the CLI has no source file. It must leave an uncommitted write pending until the source returns, or replay a committed File without another POST. Every schedule ends with an offline sweep, a comparison of SQLite rows and a download through the restarted proxy.

`ProxyGC.json` records cut, operations, staged files, active blob, workspace grant, outstanding confirmed entries, refused sweeps, remaining active blob, quarantine copies, pre-retry receipts, missing-source refusals, POST attempts, explicit retry replays, final receipts, pending journals and final active blob. Cut 4 has no outstanding journal or explicit retry. Its zeros do not describe either publisher's intermediate checkpoint or acknowledgement order.

TLC checks those snapshots. The model uses receipts as a stand-in for live references because each operation creates one File that survives both sweeps. The Go probe checks the actual attachment rows and downloaded bytes. Negative traces change one field at a time. The transition mutants change the model only.

## Interrupted staging cleanup

`Staging.json` reuses cut 1 and adds a proxy stop before the workspace grant rename. Each row starts with the scope (1 for blob, 2 for grant), whether the blob was published at the cut, and the source mask after recovery. Bit 1 denotes the proxy file and bit 2 a partial file added by the harness. The model permits either directory order.

Five pairs of source and quarantine masks follow: dry run, SIGKILL after the first rename before directory sync, restart under default retention, zero-day expiry and another zero-day sweep. The probe checks file contents and the first quarantine name across restart. It also checks the live blob, grant and an unrelated file at every checkpoint. The Odin test checks the one-day boundary to the nanosecond. These tests cover process death, not power loss or disk failure.

## Durable publication and I/O faults

Before the fix, Linux recorded two writes and two renames but no sync before the proxy returned HTTP 200. `DurableUpload.json` records what the production handler does in a fresh process and what a second process does with the same bytes. `strace` observes writes, file syncs, renames and directory syncs up to the first response body write. The first four bits describe the blob, the next four the grant. Bits 9 and 10 represent the syncs of `.workspace-access` and the storage root after grant publication. Reuse skips writes and renames. The probe checks the returned ID, exact bytes, final paths and absence of temporary files.

Each row gives the failed operation (0 for success), fault class (0 for none, 1 for ENOSPC, 2 for EIO, 3 for a short write), successful operation mask, HTTP success, visible names (blob 1, grant 2), partial byte count, then the retry mask, success and names. The harness injects both errors at each of ten syscall positions. A three-byte file limit makes the kernel write part of the 15-byte body before failing with EFBIG. A separate build omits directory syncs: both names remain visible, but its trace must not replay.

Classes 4 and 5 inject ENOSPC and EIO at each of the six syncs when both files already exist. The probe matches each sync to the exact staging or reused path and matches the rename source to the file written. The injected errors suppress the syscall. They do not reproduce a real writeback error that a later file descriptor might no longer report.

TLC explores loss of unsynced state at operation boundaries, including after acknowledgement. Before the first reply it also retries with the retained names. It assumes a durable storage root, working sync semantics and identical content for concurrent publishers of the same name. The child tests use a local filesystem and a recorder for the HTTP response. Neither a real power cut nor physical media corruption is part of this experiment.

## Batch interruptions

`GCCrashes.json` uses the production sweep with two sorted candidates and a fixed clock. The second key marks whether the first blob becomes live. Cuts 1–4 stop after the manifest, the first move, both moves and the completion marker. Cuts 5–7 interrupt a live restore after the first 64 KiB, after file sync and after publication. Cuts 8–10 stop before deletion, during deletion and after batch removal. Each row records active names, batch entry count and temporary file state, then refusal, active names and entry count at normal and zero retention, followed by the last repeat's refusal. The harness compares file contents independently of the model.

The previous restore wrote directly to the active path. Killing it after 65,536 of 65,540 bytes left a short active file and a complete backup. A retry refused the mismatch. The new restore publishes only a synced copy. Incomplete quarantine or purge batches still require operator inspection. The model treats refusal without further changes as the correct outcome there.

## Repeated storage recovery

`StorageRetry.json` crosses three proxy stops (temporary file, named blob, published grant) with two second-transaction outcomes. The first retry always stops before SQLite COMMIT so a second real transaction is possible. After offline collection the next retry republishes the missing blob. The harness kills the proxy after rename but before directory sync. On separate HEAD requests it injects a file sync failure and a storage directory sync failure. Each must return HTTP 500 without another POST or changes to SQLite or the journal. The trace counts both refusals. The model clears the sync flag when GC removes the blob and requires a fresh sync on republication.

The next confirmation succeeds. The test interrupts the second transaction before or after COMMIT and restarts again without the source. An uncommitted operation must wait for the source. A committed one must replay without another upload. The test checks journal bytes, both storage locks, SQLite rows, POST counts and the final download. These process stops do not simulate SQLite power loss.
