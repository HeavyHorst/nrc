# Track the age of the send left behind

The [event-loop fixture](../../event_loop/harness/INSTRUMENTATION.md) retires
real io_uring completions without dispatching callbacks. `load.odin` adds
1,024 sends per turn on one socket pair. A single receive takes the first
callback slot. Each send keeps a unique flag across all turns. At tick return
`own_slots` counts pending I/O and `own_writes` counts unset flags from
earlier turns. The latter distinguishes FIFO from serving new sends first.
The matcher also checks the dispatch loop bound and both callback queue
lengths. The publishing lane's measured depth change supplies the change in
ready work. Each drain checks the remaining ready count against the two
ring depths plus the linked merge list length immediately after rearm.

The worker cannot enter `ppoll` in this workload. The probe checks the
SQLite eventfd separately with a zero-timeout poll. In ordinary runs the lane gates and
the wait after each new submission make the result ready before the worker
continues. These are service checks, not measurements of production latency.

The matcher uses the budget model for initial group widths, lane identity,
delivery order and the drain boundary. `Scheduler.tla` supplies the same
publish, drain and tick operations to replay and cyclic exploration. Replay
counts individual deliveries against the aggregate drain. Exploration drops
IDs and the turn limit and varies how many results arrive between drains.

Two `contended_` runs pair post-tick jobs 65, 67, ... with the dispatch of
1,024 callbacks. The writer and worker rendezvous after the backlog is ready.
The first send callback releases the writer with a single atomic store. The
worker never waits inside dispatch, so publication can still miss the wave.
The writer starts its measurement after seeing the matching job ID.
The tick's `point_start` and `point_stop` bracket `worker_wait_io`, excluding
both the rendezvous and the wait for publication before sampling the wake.
The matcher still sees the tick observation after that wait. Pre-tick jobs
stay gated. At least 20% of the 7 alternating and 15 both-drain pairs combined
must strictly overlap, with hits in each schedule. The post drain must serve
each result. Replay must reject a previous turn's send left in the queue.
