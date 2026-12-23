# A write arrived after its result had been released

Both Linux traces at `8f0e557` delivered all 12 IDs in lane order, submitted
10 replacements and completed 13 rearms including the last drain after join.
The final nonblocking poll found no readable eventfd in either run.

| Drain in `carry_write` | Counter | What happened |
|---|---:|---|
| First | 0 | The writer owned the signal. Both queues held results. The worker cleared pending and signalled itself. |
| Second | 1 | The worker had released request 1 and submitted 3. Request 2 remained on the merge list and caused another self-signal. |
| Third | 2 | The delayed write for 1 and the worker's second signal reached the same eventfd. One read consumed both. |

Trace search rejected a delivery of ID 7 in place of 9, a third drain of
one instead of two and a nonzero credit balance after join. Each control
changes one observation in a copy of an accepted trace.
