# The slot limit exceeds the reachable backlog

At `8f0e557`, `sqlite_startup.odin:11-13,102-114` sets 64 slots, 16 MiB
per port and 1 MiB per result. Writes cannot use 16 slots or 6 MiB reserved
for reads. `workspace_db/executor_linux.odin:275-337,803-855` charges each
read the full result allowance plus metadata. Thus 48 small Put_Task writes
and 15 Get_Task reads saturate the port. A sixteenth read needs more than
the remaining bytes. The extra SPSC cell is a sentinel, not a usable slot.

`worker_db.odin:103-159` invokes a callback before releasing its credit.
Starting at callback two we can reuse the preceding connection. `receive`
appends queued results to the persistent list on each call. A submission
inside callback 64 can therefore leave a queue entry even with an empty
list. A previous callback's submission may already be on the list. Both
paths must keep the descriptor readable across `worker_finish_callback_wave`.
