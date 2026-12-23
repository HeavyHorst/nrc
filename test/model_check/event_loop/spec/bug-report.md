# No lost SQLite work in the measured worker turns

The five [workloads](../harness/trace-coverage.md) cover a poll with one or
three ready descriptors and the callback-only fast path. The model checks
that reading a wake preserves credits and that both budgets hold. It varies
initial lane order and replacement timing within the budget fixture's gates.

Five changes to disposable model copies produced counterexamples. Leaving
the database eventfd readable violated `Drained`. Keeping the other eventfd
set, omitting the pre-tick rearm or dispatching 1,025 callbacks violated
`Limits`. Dropping the ring-only receive violated `CompleteTurn`.

No production defect was confirmed. These are bounded progress checks under
successful I/O. The gates establish readiness for a specific turn; they do
not measure wake latency or establish fairness under unlimited socket traffic.
