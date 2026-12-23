# A worker credit and a spool have different lifetimes

At 8f0e557, `worker_db.odin:103-159` resolves the handle on each delivery.
Stopping or missing recipients get a nil callback argument. A successful
command still runs the callback, then releases its borrowed result. Only the
terminal chunk removes the pending entry. `sqlite_task_commands.odin:429-465`
copies frames to worker-owned buffers before sending. No socket completion
is needed to release SQLite output. See `docs/DEVELOPMENT.md:1330-1337`.

`workspace_db/executor_linux.odin:459-480` refunds terminal credits before
pushing the spool to the lane. At `:675-716` the writer consumes that return,
advances the order, frees the job and decrements the stream count. The closed
port check at `:718-741` still waits for streams. `worker.odin:608-668` keeps
draining until pending requests and connection work are gone, then detaches.
The coordinator joins separately. Detach need not imply physical spool cleanup.

`worker_db_test.odin` already exercises delayed routing and failed delivery.
Commit `1080c78` added delivery resynchronization and `cf0891a` expanded the
deterministic SQLite tests. The issue search for spool shutdown found no match.
