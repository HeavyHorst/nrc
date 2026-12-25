# Paired backup and restore

Can a failed discovery, copy or verification publish a backup? Can a second
backup with the same timestamp change a previous copy? Observe service stops
and restarts independently of the exit status and count published archives.
Exercise both an occupied staging directory and a final directory that appears
just before publication.

Take two stopped backups of one workspace, before and after a second File
commit. Keep the second operation's CLI journal outside both backups. Check
each archive pair against one checksum list. Interrupt the manual restore
after either volume and repeat it from scratch. Do the restored references,
grants, bytes and receipts agree with the selected generation? Does retry
preserve the journal on refusal and return the original ID on replay?

The operator keeps services offline until both volumes are ready. Startup
does not enforce this procedure. Bound the test to one pending operation,
two files, one workspace and at most one interrupted extraction per restore.

For the managed offline restore, identify the running mounts even when older
volumes remain. Can a substituted archive, another generation's descriptor,
bad workspace grant or damaged file pass validation? Compare an old journal
after a successful restore with the same journal after manual extraction.
Require the new recovery scope to survive a normal proxy restart.
