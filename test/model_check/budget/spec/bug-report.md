# No missed wake at the 64-result boundary

TLC explored 22,156 states summed across the [four workloads](../harness/trace-coverage.md).
It varied initial publisher order and which callbacks supplied replacements,
allowing at most one replacement per callback and maintaining continuous load
until the target count. Every run reached the last release and a quiet port.

Five changes to disposable model copies produced counterexamples. A limit of
63 or 65 broke `Budget`. Omitting the writer ring or the merge list from
rearming broke `Boundary`. Skipping the credit refund broke `Accounting`.

No production defect was confirmed. The model starts from the observed
admission limit. It abstracts work into counts because the initial receive
drains both rings in lane order and later receives can append at most one
replacement each. The harness checks connection identity and correlation on
each callback. This does not establish fairness across ports or cover streams.
