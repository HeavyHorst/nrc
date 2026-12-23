# The failure site determines who rolls back

`workspace_db/executor_linux.odin:743-789` runs the handler in a transaction,
seals its output and calls `commit` only after success. `store.odin:145-161`
finalizes projections before issuing COMMIT. A deferred constraint leaves the
write transaction open, as does an immediate ABORT. SQLite's RAISE(ROLLBACK)
ends it itself. The executor checks autocommit before explicit rollback and
destroys failed output before returning the status.

`finish_lane_job` advances the ordering frontier even on failure. `receive`
advances the reply sequence; `release_completion` returns reservations and
deletes the order only at zero outstanding jobs. Submitting the retry before
release distinguishes an advancing stream from an accidentally fresh key.

`store.odin:72-125` opens the default VFS and selects WAL with synchronous
FULL. A failed spill can leave the pager unreadable until the transaction ends.
Sample autocommit there, then read the writer's rows after rollback. A sync
error during COMMIT can end the transaction inside SQLite. The fixture tests
one failed call before the underlying sync, followed by a successful write.
It makes no durability claim for arbitrary storage failures.

`executor_linux.odin:698-716,775-789` closes the store on rollback failure and
opens a nil store before the next job. A WAL rollback need not write a file.
Use SQLite's authorizer to deny the transaction statement independently of
the I/O tests. Observe close, a nil handle at result delivery to the lane,
and the loss of the TEMP marker on the next writer. The worker must still
receive the original constraint error, not the cleanup error.
