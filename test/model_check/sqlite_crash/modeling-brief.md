# What survives a lost task completion?

Submit one Create_Task to the production group path. Kill the entire executor
process before COMMIT, inside WAL writes and sync, after COMMIT, after queue
publication or after receipt. Recover the original database with NRC. Compare
with a separate SQLite replay of the main file and WAL without shared memory.

If the worker did not receive the completion, submit the same request once.
After worker receipt, test both stopping and retrying with an unknown client outcome.
Check task identity, operation receipt, history and both sequence floors together.
Keep the operation ID across restarts, change the executor request ID and time,
and check at-most-one creation. Repeat the post-COMMIT cut without a key as a control.
The boundary is worker receipt, not network delivery. SIGKILL leaves the OS cache
intact and says nothing about power loss.
