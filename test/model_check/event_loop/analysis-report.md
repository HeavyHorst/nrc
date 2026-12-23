# The worker drains SQLite on both sides of the wait

`worker.odin:404-414,459-487` runs `worker_run_pre_tick` before `worker_wait_io`.
It then calls `worker_finish_callback_wave`, which drains SQLite again at
`:351-355`. Both calls use the 64-result loop in `worker_db.odin:103-150`.
`worker_db.odin:181-189` passes the connection wake and SQLite wake to nbio.

`nbio/nbio_linux.odin:202-255,278-329` first flushes available I/O. One wave
of callbacks can return without reading either eventfd. Otherwise `ppoll`
watches the ring plus both external descriptors. An external wake drains the
ready eventfds before the final flush. A ring-only wake flushes immediately.
`nbio/nbio_internal_linux.odin:356-366,456-471` alternates buffered receives
and ordinary callbacks, keeping work past the callback limit for later ticks.
