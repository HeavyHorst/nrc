# Where the worker can yield

`worker_thread` calls `worker_run_pre_tick`, `worker_wait_io` and
`worker_finish_callback_wave` in order. Both outer calls run `worker_db_drain`
even if the tick never reads the wake fd. Each drain tries up to 64 results
and rearms the port. With at most 63 ready, independent one-shot requests
and no replacements during a drain, one drain can empty the port.

`nbio.tick` returns after the first productive `flush` because the worker
sets `yield_after_callbacks`. `run_completed_callbacks` snapshots the count,
caps it at 1024 and pops FIFO within each class. One initial provided-buffer
receive leaves one ordinary send behind. Adding 1024 sends before every next
tick preserves the count of one outstanding send even if that same send
never runs. Track its generation to distinguish those outcomes.

Assume successful CQ retirement, callbacks that return, and a scheduled
worker. Exclude executor scheduling before publication, blocked ordering
keys, callback-generated refills within a drain and elapsed-time guarantees.
