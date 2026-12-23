# One target eventfd per trace

For completions, measure both real publishers and the worker. Bracket the SPSC
push, pending exchange and successful write separately. Record the old flag,
drained count, reset, per-lane observations, self-signals and poll readiness.
Use gates outside the measured intervals. Leave the other eventfds untouched.

For requests, target the writer's first idle pass. The worker publishes one
request then closes admission. Record the closed snapshot, actual rescan
decision, poll return if needed, selection and both executor exits. Stop
recording idle passes after the first. Validate completion status and zero
credits after join. No timeout or follow-up notification may rescue a lost wake.
