# Can a failed writer leave a visible task or a success frame?

Use the single-job path on a WAL database. Writer 1 inserts task 1 and builds
a reply before a constraint or WAL operation fails. Reader 3 pins a snapshot on a
different key and reads again after writer 2 commits on the original key.
Keep the failed completion until the retry has been admitted. Does the retry
use the same writer handle and sequence 2? Does an independent connection see
only task 2? Can a failed reply retain a frame or a reservation?

Cover immediate ABORT, automatic ROLLBACK, deferred foreign-key failure,
a failed WAL write during a spill and a failed sync during COMMIT. When SQLite
refuses ROLLBACK, require the executor to close the writer before returning the
original error. Check the recovered rows in a fresh process after clean shutdown.
Exclude group commit, torn writes, process crashes and power loss.
