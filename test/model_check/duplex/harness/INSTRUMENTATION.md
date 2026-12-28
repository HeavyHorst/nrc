# One owner records three ordered streams

The runner instruments a disposable `nbio` copy. Each socket pair has at most
one pending receive. The peer withholds input until sends on the first stream
complete. At `supply`, `kernel` counts pending receives. It drops as the
owner processes each `select`. Both callback queues are full at tick entry.
The harness calls `tick` with `yield_after_callbacks` and a 16-entry ring.

The receive log records selected buffer IDs. The supply log records the
number of new send CQEs. The owner log records callback wave boundaries, callbacks,
returns and published descriptors. Replay orders the three serial streams
by observation time. It does not treat callback roles as concurrent.

Each mode also saves `MODE-io.json`: owner and peer rows contain Linux TID,
`CLOCK_MONOTONIC_RAW` start and stop in nanoseconds, operation, count and byte.
The independent peer starts a read before the first send. It retries on
`EAGAIN` until it gets byte 42. The owner measures `send_all_tcp` through the
first send CQE, with both receives in the kernel. The socket replay requires
strict overlap, distinct threads and a send before the read in the chosen
order. Controls change the owner count, peer result or real-time order.

The receive callback checks the byte for its socket and generation and
compares the slice address with the selected buffer. The replay checks the
ID again after return and at publication. `tail` and `produced` start at 2;
`consumed` starts at 0. `credits` counts outstanding completion objects.
Each raw send row records a single callback, including its outstanding lease.
`duplex_runs` checks every queue and loop-budget decrement before replay.
The replay row uses the final callback's readings and the run length in `job`.
