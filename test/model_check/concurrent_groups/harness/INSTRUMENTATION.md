# Replaying concurrent groups

Run `python3 -B test/run_executor_model.py --model concurrent_groups --output /tmp/nrc-concurrent-check`
with a new output path. The runner copies the [group probes](../../group_commit/harness/INSTRUMENTATION.md)
and [timebox search](../../sqlite_executor/harness/INSTRUMENTATION.md) into a disposable snapshot.
`concurrent.odin` supplies the handler and both gates. Keep the single-test filter.

The raw files use suffix 0 for the writer, 1 for the reader and 2 for the worker.
Compare `take` with `resolve` to reconstruct group membership. `resolve.counter`
is group size. `receive.counter` is the per-key terminal sequence, so the first
chunk of W3 leaves it at zero. At `check`, the low four bits identify stored tasks.
See the [probe map](../spec/instrumentation-spec.md) for the capture boundaries.
