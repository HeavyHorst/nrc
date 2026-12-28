`python3 -B test/run_model_check.py --model sqlite_completion` also holds
a real executor result across loopback EOF, descriptor reuse and a second
create. The Linux probe checks committed tasks through a separate SQLite
connection, counts callbacks by request and decodes WebSocket outboxes
before transport. The negative control adds a stale requester reply. Only
the create path earns real coverage. Rejection remains simulation-only.

`Submit` creates a task or requests a missing deletion. `Capture` and
`CaptureNew` observe executor results, not the instant of commit. `EOF`
and `Reuse` separate original, closing and replacement generations.
`DeliverOld` and `DeliverNew` consume the ordered completions. The hunt
requires delivery of a successful old create after reuse. The model tracks
request phases, generation, operation, held IDs and captured commits;
the trace compares pending count, credits, charge, frame counts and cumulative
callback entries by executor request ID (original and replacement), not the
identities of held IDs or the full database contents. A missing deletion
delivered after EOF still needs one callback even though neither client gets
a frame. The `drop_rejection` mutant skips only that callback.
