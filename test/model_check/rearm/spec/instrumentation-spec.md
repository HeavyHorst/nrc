# Observe each boundary between turns

Reuse the wakeup probes on one descriptor. Capture the request ID before
publishing and record both successful and empty pops. Record delivery after
release, replacement submission, every list and queue scan and final poll.
For `refill`, copy the replacement job's lane and request ID on the worker
immediately before the request push. Emit them as `job` (one-based lane) and
`counter` after successful submission, without dereferencing the transferred job.
Hold the first writer after exchange across two rearms in the second trace.
Join both owners before the last drain to rule out further writes.
