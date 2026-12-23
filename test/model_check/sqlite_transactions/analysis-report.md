# A call spans snapshot acquisition or commit

`workspace_db/executor_linux.odin:695-716` runs one job at a time per lane.
The readiness check at `:595-619` may bypass a blocked key. `execute_job`
at `:743-789` begins the transaction, calls the command handler and commits
before returning success. The command inserts before counting. A reader
has acquired its snapshot by the first count. Commit follows the final count.

Search inside the first reader step and the writer's COMMIT call. SQLite's
transaction state on either side confirms that each call spans the transition.
The precise instant inside the call remains unknown. A read overlapping a write
does not automatically see that write. The model tracks IDs while the probe
reads the actual task table twice. An independent handle checks the inserts
after drain or join. No commit timestamp is inferred from a queue push.

In the pair fixture the writer has already inserted task 3 before it waits.
The reader has prepared a statement but has no read transaction on main yet.
Both use different executor lanes and ordering keys, so neither has to finish
before the other can reach the barrier. This tests visibility at the SQLite
boundary, not how often an ungated executor reaches the same schedule.
