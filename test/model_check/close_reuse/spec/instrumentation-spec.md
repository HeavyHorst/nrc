# Separate the kernel boundary from callback delivery

Reuse the Linux close-barrier fixture in a disposable checkout. Harvest
CQEs without running callbacks and dispatch one callback at a time. Record
the actual receive result and entry into the WebSocket input path. Sample
the old handle, pins, FD ownership, active lookup, retained allocations,
completion leases and provided-buffer counters after each operation.

Acquire a free descriptor with `F_DUPFD_CLOEXEC`, never replace an open
one. Install the second connection through the normal test handle table.
Check the two directions with different bytes after all old callbacks.
