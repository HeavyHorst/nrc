# Progress depends on FIFO dispatch and drain service

The [two Linux traces](../harness/trace-coverage.md) agree with the shared
scheduler. The model **assumes** the pre-drain, productive tick and post-drain
order, a drain budget of 64, FIFO sends and a tick returning after one wave.
Only the combined next step has weak fairness. Under these premises TLC
checked that each ready batch empties and the previous send runs on the
next tick. Neither result proves that the implementation follows this policy.

Run `MC.tla` with `NoDrain.cfg` or `FreshFirst.cfg` for two counterfactuals.
Both keep adding 1,024 sends per tick and offer a nonempty SQLite batch at
each vacant arrival opportunity. Zero drain service leaves an existing batch
waiting forever (`DatabaseProgress`). Serving fresh sends first leaves the
same old send behind forever (`SocketProgress`). That config omits `NextTick`
so TLC reports the cycle rather than stopping at the first missed deadline.

For an implementation control, a disposable copy of `run_completed_callbacks`
popped ordinary callbacks from the back instead of the front. The backlog
and total send count still looked correct, but the oldest pending send ran
only after replenishment stopped. NRC uses the front in production.

The cyclic check covers one scheduled worker, one initial receive, 1,024
newly retired sends per tick and up to 63 independent ready results per
drain. It assumes callbacks return. It says nothing about the time to retire
a CQE, a blocked executor, or simultaneous sustained receive and send load.
