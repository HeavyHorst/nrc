# Task creation and completion have different lifetimes

`task_handlers.odin` routes creation to `.Create_Task`. `worker_db.odin` assigns
the pending request ID. `workspace_db/task_create.odin` looks up the client
operation ID under the workspace and principal before allocating a task ID.
A match restores the creation result. A miss writes the task, receipt and
history together. Legacy calls skip the receipt. `executor_linux.odin` runs
the operation in a savepoint, commits the group, transfers the task to the
result and pushes it to the port. A process exit loses that queue.

`workspace_db/store.odin` uses WAL and FULL. A partial first frame cannot
commit the group. Successful WAL sync can precede the SQL call's return.
Validate these boundaries against actual WAL contents and independent reads.
The single group member and gated receiver isolate crash order, not fairness.
