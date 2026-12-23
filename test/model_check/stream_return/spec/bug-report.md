# No missing return in the bounded worker model

TLC explored 3,643 states summed across six configurations (1,789, 337, 574,
78, 70 and 795 in [fixture order](../harness/trace-coverage.md)). The first
configuration varies all teardown boundaries. The narrower runs overlap it.
Every callback led to a return pop for its chunk, and every run reached join
under the [scheduling and I/O assumptions](../modeling-brief.md).

Seven changes to disposable copies produced counterexamples. Suppressing a
subscriber event after disconnect broke `Delivery`. Early credit refund broke
`Accounting`, a duplicate pop broke `Ownership`, and a premature second write
broke `Ordering`. Early detach and early writer exit each broke `Shutdown`.
Skipping releases while stopping deadlocked with chunk two held and the second
write queued. The unmodified worker returned that chunk during shutdown.

Trace search rejected a missing subscriber event, a missing terminal pop and
a nonzero balance after join. No production defect was confirmed. The tests
do not establish TCP delivery or progress if a runnable owner never wakes.
