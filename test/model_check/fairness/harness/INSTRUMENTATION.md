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

Repeat the four backlog cases with two producer threads, one per port. Logs 3 and 4
record every initial `enqueue`, including request ID and port balance. Pair
the first five submissions by position, starting the clocks after each
rendezvous. Change the first ID on port B to test rejection. The second
producer joins before the executor gates open. The driver then drains both
ports. Check overlapping nonempty visits on distinct ports separately from
submission overlap. This does not model two simultaneous drains.

In `rolling`, the two port owners use the first two CPUs in their inherited
Linux affinity mask and restore the mask on exit. This case needs at least
two available CPUs and a kernel CPU mask of at most 1,024 bits. The executor
lanes remain unpinned.
Each thread keeps its port until shutdown. It submits three
requests per lane before the gates open. After each release it immediately
replaces that request on the same queue until it has submitted 24. The final
three releases per queue drain the window. The window counts outstanding
requests, including completed ones. The executor can find a queue empty.
Each rolling read adds a recursive sum over 1,500 integers to the task count.
This gives the workers time to refill without pausing either executor lane.

Time only successful `receive` calls and the calls to `release_completion`
and `submit` with `CLOCK_MONOTONIC_RAW`. Polling and the rendezvous before
releases 9 through 20 stay outside those intervals. The suite requires at
least three strictly overlapping release pairs out of twelve. Count a new
request as shared service only if both its submission and its nonempty visit
fall between the later first refill's end and the earlier last refill's start.
The next visit on that lane must take a peer replacement submitted in the
same interval before the counted visit began. Require at least two such IDs
per queue. Read and write competition can occur at different times.

## Four queues with a shared backlog

In the last four load cases each lane visits both ports once per sweep.
After each of six sweeps, both lanes and both workers meet outside the timed
calls. Workers replace each completed request before they meet. The tail
runs freely. Check the raw clocks and IDs: the last submission in each
queue's window must finish before the first visit of the sweep. At least two
requests per queue are then ready, and each visit takes one. Require a reader
and writer visit to overlap in at least two sweeps. These are visit intervals,
not measurements of simultaneous SQL execution or production throughput.

* `four_queues`: each worker submits nine reads and nine writes, three at a time per lane.
* `asymmetric`: A submits 15 of each with window three, B nine with window two.
  A's writes also sum 15,000 integers in SQLite. After the first sweep, A's
  writer visit must last at least twice as long as the longest of the three
  other visits in at least three of five sweeps.
* `full_ports`: each port has six admission slots. Try the replacement before
  releasing the held completion. Require `Worker_Limit`, release and retry the
  same ID on the same lane. Check all 24 retries. This fills the worker budget,
  not each underlying SPSC ring.
* `loaded_shutdown`: close each port after its sixth refill on both lanes.
  A new write must fail with `Unavailable`. Dispatch the remaining twelve
  requests after both refusals, release every completion and join. Close the
  last handle, reopen the database and check the row count and all 18 task IDs.
  This tests orderly executor shutdown between sweeps, not process death.
