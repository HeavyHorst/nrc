# Trace handoffs at their owners

Observe both submissions, writer selection, each completion push, receipt, callback,
worker release, return pop and spool disposal. Record stopping, connection
removal, detach, each executor exit and the join. Capture the job before any
ownership transfer. Compare pending count and credits after each release.
Validate requester and subscriber queue deltas inside the callback. At disconnect,
check each queued header and payload against that recipient's marker sequence.
Check the task IDs from a separate SQLite handle after join.

Gate the writer after publishing chunk one for midstream interventions and
after publishing chunk three for the detach case. The gates only delay the
next executor step. Never substitute a release or a shutdown drain in the probe.
