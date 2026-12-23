# Running the executor check

Run `python3 -B test/run_executor_model.py --output /tmp/nrc-executor-check` from
the root with a fresh output path. The runner copies `probe.odin` into the
snapshot as a package test and wraps the operations in the [probe map](../spec/instrumentation-spec.md).
If a source anchor moves, check both ownership and timing before changing `instrument()`.
Keep the test filter: the buffers belong to one executor at a time.

The merge fixture waits for publication of the first read before submitting the
independent writer, then waits for all publications before draining. `visible_first`
waits for writer 3 to publish before the first read call starts. The other modes
use no publication gate. Use a host with synchronized cycle counters. Files in
`traces/` use zero-based thread IDs. The merged input has one array per line.

`Search` must violate `NoMatch`: this gives one legal interleaving. `Trace` then
checks `TraceMatched` on that witness. Weak fairness applies only to replay, so
the checker cannot stop forever before consuming the next event. The negative
control changes the final worker credit and must yield no witness. An error in
`MC` is a separate result: inspect the schedule against the actual drain order
before treating it as an executor defect.
