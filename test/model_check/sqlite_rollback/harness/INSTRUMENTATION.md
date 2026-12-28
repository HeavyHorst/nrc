# Run the rollback campaign

Run `python3 -B test/run_executor_model.py --model sqlite_rollback --output /tmp/nrc-rollback`
with a fresh output directory. The runner instruments a disposable source tree.
Use the single test filter: only one fixture at a time owns the shared buffers.

Each mode starts a fresh database. The command handler uses the non-grouped
writer path and the read-only lane. The mode gates arrange a reader while
the first writer is active. The worker waits for the first read before admitting
the follow-up, then releases the failed result. After the second commit an
independent connection must see only task 2 while the original reader still
sees no tasks. A second build deliberately retains failed output. The runner
checks that the worker actually received the unwanted frame before requiring
the model to reject that trace. Restoring only the two failed frame counts
at the producer and consumer must make the exact same schedule replayable.

The test binary registers `fault.c` before opening any database. Only WAL
files get wrapped methods. Only the writer arms a one-shot error, either
around `sqlite3_db_cacheflush` or around COMMIT after staging task 1. The
sync hook requires a successful write beyond the WAL header during that call.
The third case denies only ROLLBACK via `sqlite3_set_authorizer`. The hooks
record the injected failure separately from SQLite's API status. The
authorizer returns `SQLITE_DENY` and records `SQLITE_AUTH` (23).
The runner maps the shared probe's `trial` slot to `fault_code` for replay.

After the executor joins and the observer closes, a new Python process opens
the file read-only without the wrapper. It sends the task mask and child
count through a pipe. The restart event records both and the exit status. This tests the
database after the retry and clean close, not recovery immediately after an
interrupted write.
