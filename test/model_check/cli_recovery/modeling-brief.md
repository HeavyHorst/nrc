# CLI recovery

Can a user resume a file attachment after losing the CLI, without overwriting a peer edit or recreating a deleted task? Check the journal, HTTP publication, SQLite receipt and CLI confirmation separately. A retry is an explicit user action. Discard forgets only the local entry.

Use one existing task, one operation ID, one file, one interruption, one competing edit or delete and a second account. Observe both sides of the SQLite commit with a server restart. Include a lost HTTP reply independently of a lost WebSocket reply. A confirmed upload needs no local source while the proxy still serves it. Remove an unreferenced file before retry to check restoration. A published upload without a local checkpoint can require another POST of the same bytes.

The bounded check concerns process death, not power loss, long-term blob retention or eventual network availability. A real authenticated proxy is required in production. The test proxy supplies the handshake identity and checks multipart bytes; separate proxy tests exercise WhoIs and the real HTTP upgrade.

## Three independent recovery questions

1. Can an interrupted note update overwrite an edit or resurrect a deleted asset? Contrast the revision guard with new notes and File assets, which have no prior target.
2. Can a ticket reply reach a changed recipient? Compare a public reply with an internal note on the same parent. Check whether deletion also removes the entry and whether a prior receipt survives the cascade.
3. For two different files, which POSTs may repeat? Interrupt publication on either side of each save. Change the first unconfirmed source or remove a confirmed blob. Require both identities in the committed task, even when only one POST has to repeat.

## Repeated recovery and competing retries

Kill a File upload after HTTP publication, then kill two successive retries. Can a second process acquire the same journal before the owner dies? Can it recover after the kernel releases the lock? Compare that local exclusion with two independent copies of the same pending entry. Hold both requests before forwarding, then release them together. Require one durable File, one attachment, one history event and one receipt even if the first commit predates both contenders. Include a second interruption while restoring a missing confirmed upload.

## Combined process death

After losing the initial upload reply, interrupt the first retry before or after its upload checkpoint. On the next retry kill both the CLI and the server on either side of the receipt COMMIT, in both kill orders. Does the reopened database agree with the phase before either final request reaches it? Can two independent journal copies then recover the same File without repeating a confirmed upload or changing an already committed row?

## Publication, collection and restart

Interrupt the real proxy before blob rename, between blob and grant, and after grant but before the HTTP reply. Distinguish temporary files, named blobs and grants. Race two uploads of the same bytes under distinct operation IDs. Check each File independently. Stop the writer before and after SQLite COMMIT, verify both offline GC locks, then kill all three processes and apply GC. Can the CLI recover a quarantined upload? Without the source, it must refuse a missing blob and still replay a committed File. Require a readable blob after the next offline sweep.

## Staging residue

Kill the proxy before renaming a blob or its workspace grant. After recovery, can an interrupted offline sweep resume without overwriting a quarantined file? Check dry run, interruption after rename, a repeated sweep inside retention, expiry and another sweep. Keep the published blob and grant readable and leave unrelated files untouched.

## Durable publication and I/O faults

Can HTTP success precede durable file contents or any directory entry needed to find them? Observe Linux writes, file syncs, renames and directory syncs for a fresh upload and a retry in a new process. Include reuse after a failed directory sync. Inject ENOSPC and EIO and force a real partial write. Reject partial named files, false success and lost acknowledgements after a modeled loss of volatile state. Assume the attachment volume is provisioned and directory fsync works.

Interrupt ordinary quarantine, restore and final deletion. Distinguish incomplete batches that require intervention from resumable work. Repeat proxy and client restarts around SQLite receipt commits and compare the recovered File, journal and download with the committed operation.
