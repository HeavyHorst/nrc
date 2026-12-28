# One target eventfd per trace

For completions, measure both real publishers and the worker. Bracket the SPSC
push, pending exchange and successful write separately. Record the old flag,
drained count, reset, per-lane observations, self-signals and poll readiness.
Use gates outside the measured intervals. Leave the other eventfds untouched.

For each successful write, compare the full-width syscall result and the
actual addend to the fd transition. Immediately sample the target's Linux
`/proc/self/fdinfo` counter in a separate interval. A drain may occur between
the two. Match the sample against the live counter at its own position, not
the value predicted immediately after the write. Poll reports both the number
of ready descriptors and the target's `POLLIN` bit.

Compare each push against the producer's head movement, using the request ID
copied before handoff. On close read the stored flag instead. A partial receive
reports both rings' readiness, the entire remaining merge list and the ID it
returned, if any. After selection check the request tail and whether both the
ring and private list are empty.

For requests, target the writer's first idle pass. The worker publishes one
request then closes admission. Record the closed snapshot, actual rescan
decision, poll return if needed, selection and both executor exits. Stop
recording idle passes after the first. Validate completion status and zero
credits after join. No timeout or follow-up notification may rescue a lost wake.
