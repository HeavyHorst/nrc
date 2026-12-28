# Separate the kernel boundary from callback delivery

Reuse the Linux close-barrier fixture in a disposable checkout. Harvest
CQEs without running callbacks and dispatch one callback at a time. Record
the actual receive result and the live parser accumulator. Sample
the old handle, pins, FD ownership, active lookup, retained allocations,
completion leases and provided-buffer counters after each operation.

`bytes` sums `receive_accumulator.used` over distinct live handles. This
fixture sends one byte, shorter than any complete WebSocket header. The
parser entry hook remains a separate assertion, not a recorded reading.
`rows_before` and `rows_after` are simultaneous depths of `buffered_recvs`
and `completed`. A selected buffer is in the former; cancel, error and close
callbacks are in the latter. `ids_after` reads replacement pins when present.

Acquire a free descriptor with `F_DUPFD_CLOEXEC`, never replace an open
one. Install the second connection through the normal test handle table.
Check the two directions with different bytes after all old callbacks.
