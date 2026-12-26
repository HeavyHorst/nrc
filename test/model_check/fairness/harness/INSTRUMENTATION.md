# Reading the port logs

Run `python3 -B test/run_executor_model.py --model fairness --output /tmp/nrc-fairness-check`
with a new directory on Linux. The runner instruments a disposable checkout.
One driver owns both worker ports in the baseline. Writer and reader run on separate executor
threads. The [probe boundaries](../spec/instrumentation-spec.md) include the
two gates that control the initial backlog and peer refill.

For a `visit`, `job` identifies the queue: 1 and 2 are writer ports, 3 and 4
are reader ports. `counter` counts handler calls. `sequence` gives the first
request ID, or zero for a skip. The handler checks consecutive IDs within a
visit. `frames` encodes the return popped at entry: 0 for none, 2 for a
nonterminal return and 4 for the last return. `more` records a live spool at
exit. Logs stop after the last command in each lane, before idle shutdown.

The driver checks completion order, success and every committed task ID.
Search must find a complete order consistent with the intervals, then temporal
replay must consume the whole witness. `MC.cfg` checks cyclic schedules
separately, including runs where the worker retains a chunk forever.

Repeat each case with two producer threads, one per port. Logs 3 and 4
record every initial `enqueue`, including request ID and port balance. Pair
the first five submissions by position, starting the clocks after each
rendezvous. Change the first ID on port B to test rejection. The second
producer joins before the executor gates open. The driver then drains both
ports. Check overlapping nonempty visits on distinct ports separately from
submission overlap. This does not model two simultaneous drains.
