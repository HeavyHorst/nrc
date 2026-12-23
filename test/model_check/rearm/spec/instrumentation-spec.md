# Observe each boundary between turns

Reuse the wakeup probes on one descriptor. Capture the request ID before
publishing and record both successful and empty pops. Record delivery after
release, replacement submission, every list and queue scan and final poll.
Hold the first writer after exchange across two rearms in the second trace.
Join both owners before the last drain to rule out further writes.
