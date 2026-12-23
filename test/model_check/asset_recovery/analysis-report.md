# The receipt and note share a commit

`websocket_handler.odin` unwraps the frame before admission. In the writer's
savepoint `sqlite_execute_operation` looks up the scoped key. A miss calls
`sqlite_execute_asset_write`, which stages the note and history. The writer
records the ID before returning to the executor. A hit skips the write and
prepares a requester-only response. `executor_linux.odin` commits the group
before publishing. A crash drops the staged output in either case.

`test/e2e/fixtures/chronicle_commit_fault.c` identifies the intended write by
its payload on the writer connection. The Go harness checks for a lost reply,
restarts NRC, reads SQLite separately and decodes the next wire response.
The model hides individual SQL statements and WAL sync inside COMMIT. A
single row count also represents the ID only because each run starts empty,
never deletes and checks the response ID independently. The trace runner
requires a reachable matching terminal state before checking invariants.

For `Writes.tla` the interposer watches the growing receipt count inside
each successful write transaction. A recovered observation has six fields:
the original opcode and counts of tasks, assets, edges, history and receipts.
A retry adds the ordered entity IDs from the actual reply. `WriteTrace` must
consume all 20 observations in order. The model abstracts content and
timestamps. The Go test compares the rows before and after a retry, including
the history and receipt bytes, and separately checks changed payloads.
The negative control makes lookup return the most recent receipt instead
of the requested one. Retrying the initial transaction after another write
must expose the wrong result. Single writes in this fixture all target ID 2,
so the ID alone cannot distinguish them. The harness checks the opcode too.
