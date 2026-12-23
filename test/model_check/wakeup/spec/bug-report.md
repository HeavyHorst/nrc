# No lost wake in one rearm cycle

TLC checked 616 distinct states summed across the [eight configurations](../harness/trace-coverage.md).
The delayed writer explains why `pending` alone cannot predict readability.
After an empty scan, a publisher can own the write while another skips it.
The worker needs either a readable descriptor or a publisher still responsible
for signalling. A future request cannot be required to wake it.

Three changes to disposable model copies produced counterexamples:

* Keeping `pending` set after drain suppressed the worker's own write.
  `NoLostWake` failed before the second publisher started.
* Giving closure priority over queued work broke `Shutdown` on the final request.
* Treating any merge entry as ready broke `QuietBlocked` before the predecessor arrived.

The original model reached completion under weak fairness. This result covers
one worker port, two lanes and one idle or rearm pass. It does not bound wake
latency or establish progress across repeated cycles. No production defect
was confirmed.
