# Trace handoffs at their owners

Observe both submissions, writer selection, each completion push, receipt, callback,
worker release, return pop and spool disposal. Record stopping, connection
removal, detach, each executor exit and the join. Capture the job before any
ownership transfer. Compare pending count and credits after each release.
Validate requester and subscriber queue deltas inside the callback. At disconnect,
check each queued header and payload against that recipient's marker sequence.
Check the task IDs from a separate SQLite handle after join.

`own_slots` samples the producer request cursor on submit, consumer cursor
minus lane list length on take, completion head advance on publish, and
completion tail on receive. On release and consume it reads the producer
and consumer return cursors respectively. Capacity two means three ring slots.
`found` checks pending handle/correlation at submit, pending membership on
receive, handle resolution after disconnect, open spool on consume, return
readiness after disposal and attached port on detach/join. `accepted` reads
pending membership during callback and after release. Stop compares both
the worker stopping flag and atomic port closure. Join reads streaming count
and charged bytes after both executor threads have returned.

Gate the writer after publishing chunk one for midstream interventions and
after publishing chunk three for the detach case. The gates only delay the
next executor step. Never substitute a release or a shutdown drain in the probe.
