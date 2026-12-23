# Can socket callbacks postpone ready SQLite work?

Follow one worker through its pre-tick drain, io_uring tick and post-tick
drain. Check the path that polls the ring and two eventfds, and the path
that yields after a callback batch without polling. Distinguish consuming a
notification from consuming a completion. Check that a callback budget yield
preserves both the remaining I/O and the remaining SQLite work.

Use one worker, a local stream socket pair, real SQLite lanes and successful
Linux operations. Bound the workload to two turns. Exclude timeout expiry,
failed I/O, connection setup and wall-clock latency claims.
