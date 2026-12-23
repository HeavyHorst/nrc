Real coverage: 0/4 (0%) - below the 90% target

`python3 -B test/run_model_check.py --model sqlite_streams` recomputes
simulation coverage from accepted traces. `Init` and terminal stuttering
are bookkeeping. `test_model_sqlite_streams` reads actual pending jobs,
credits and byte charges. `ChunkA` and `ChunkB` use a test spool handler
and simulated inboxes. `Join` submits B but records literal zeroes for
visible and consumed frames. `Read` uses a test callback counter. Full real
coverage would need production query results and independent observations
of delivery and cancellation rather than simulator event removal.

The hunt needs an A chunk after cancellation, so the final eight frames
are discarded. The simulator cancels at chunk one or two, not at every
offset explored by TLC. `a`, `b`, `stopped`, `joined` and `last` summarize
the schedule. The trace compares the current chunk size, not a running sum.
