`python3 -B test/run_model_check.py --model sqlite_streams` also batches
200 SQLite dependent pages per client through the Linux executor spool.
The probe checks ordered parent IDs in both worker outboxes before transport,
samples pending jobs and port charges after each release and B admission,
and verifies the ordered read callback. Controls change the visible count
on each B chunk in turn. Only the live path earns real coverage. No Linux
cancellation is inferred from simulator event removal.

The hunt needs an A chunk after cancellation, so the final eight frames
are discarded. The simulator cancels at chunk one or two, not at every
offset explored by TLC. `a`, `b`, `stopped`, `joined` and `last` summarize
the schedule. The trace compares the current chunk size, not a running sum.
