# Both lanes progressed with repeated refills

TLC explored 1,562 states in the cyclic model. Every active request eventually
left its lane and both lanes delivered repeatedly. Weak fairness applies to
the two producers and the worker, not to the choice of which result to deliver.
The joined model explored 52,717 states with six distinct IDs per lane. Both
publishers finished before the final drain, which left the descriptor quiet.
`Quiet` checks only that post-join poll. Zero credits alone do not imply silence.

`Ordinary.cfg` explored 52,824 states without joining. An outstanding write
can wake the worker after the last result is released. The worker can poll,
find no jobs and rearm again. `Progress` checks eventual stable quiet under
weak fairness, not silence on the first empty turn.

Three mutations of disposable model copies produced counterexamples:

* Prepending new results instead of appending them let a reader repeatedly
  overtake a waiting writer. TLC found a cycle violating `Delivery` and `Progress`.
* Skipping the merge list left a reader ready with two empty queues and no
  outstanding signal. `NoLostWake` failed before the next writer publication.
* Keeping a popped result in its queue broke `Ownership`.

No production defect was confirmed. The [bounds](../modeling-brief.md) cover
one independent request per lane and one delivery per turn. They give no
latency guarantee for a full production queue or an unscheduled thread.
