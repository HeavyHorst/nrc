# One owner records three ordered streams

The runner instruments a disposable `nbio` copy. Each socket pair has at most
one pending receive. The peer withholds input until sends on the first stream
complete. At `supply`, `kernel` counts pending receives. It drops as the
owner processes each `select`. Both callback queues are full at tick entry.
The harness calls `tick` with `yield_after_callbacks` and a 16-entry ring.

The receive log records selected buffer IDs. The supply log records the
number of new sends. The owner log records tick boundaries, callbacks,
returns and published descriptors. The replay uses cycle-counter intervals
to preserve order. These hooks share a thread, so kernel concurrency does
not imply overlapping log intervals.

The receive callback checks the byte for its socket and generation and
compares the slice address with the selected buffer. The replay checks the
ID again after return and at publication. `tail` and `produced` start at 2;
`consumed` starts at 0. `credits` counts outstanding completion objects.
For consecutive sends, the trace keeps the first callback's credit count,
the last callback's queue depth and the run length in `job`. The harness
checks each individual send against enqueue order before compressing it.
