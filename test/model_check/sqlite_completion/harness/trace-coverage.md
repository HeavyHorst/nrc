Real coverage: 0/7 (0%) - below the 90% target

`python3 -B test/run_model_check.py --model sqlite_completion` recomputes
simulation coverage from accepted traces. `Init` and terminal stuttering
are bookkeeping. `test_simulation_task_commit_across_socket_reuse` reads
real worker counters and checks SQLite through another connection. All
seven steps also compare output counts from simulated client inboxes.
Full real coverage needs observations across a real EOF and socket reuse,
including callback counts, frame counts and generation changes at each boundary.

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
