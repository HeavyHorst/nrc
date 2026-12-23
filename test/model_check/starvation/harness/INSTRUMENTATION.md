# Track the age of the send left behind

The [event-loop fixture](../../event_loop/harness/INSTRUMENTATION.md) retires
real io_uring completions without dispatching callbacks. `load.odin` adds
1,024 sends per turn on one socket pair. A single receive takes the first
callback slot. Each send keeps a unique flag across all turns. At tick return
`own_slots` counts pending I/O and `own_writes` counts unset flags from
earlier turns. The latter distinguishes FIFO from serving new sends first.

The worker cannot enter `ppoll` in this workload. The probe checks the
SQLite eventfd separately with a zero-timeout poll. The two lane gates and
the wait after each new submission make the result ready before the worker
continues. These are service checks, not measurements of production latency.

The matcher uses the budget model for initial group widths, lane identity,
delivery order and the drain boundary. `Scheduler.tla` supplies the same
publish, drain and tick operations to replay and cyclic exploration. Replay
counts individual deliveries against the aggregate drain. Exploration drops
IDs and the turn limit and varies how many results arrive between drains.
