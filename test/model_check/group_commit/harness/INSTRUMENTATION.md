# Group trace replay

Run `python3 -B test/run_executor_model.py --model group_commit --output /tmp/nrc-group-check`
with a fresh output directory. The runner uses the [shared timebox protocol](../../sqlite_executor/harness/INSTRUMENTATION.md)
and copies the search and replay modules into a temporary snapshot. The group
model supplies `Match.tla` and the [probe map](../spec/instrumentation-spec.md).

Keep the single-test filter. The snapshot instruments `group_commit_test_command`
and reads back task IDs from the writer inside its transaction. Each bit in
`counter` at stage, execute, observe and check identifies a task: 1, 2 or 4 for
tasks 1, 2 or 3. At resolve, the same field counts group members. After a local
constraint the mask changes from 3 to 1. The negative replay substitutes 2, so
checking just the row count would miss it.

Four additional schedules pair `execute(COMMIT)` with the first step of one
aggregate on a second connection. The barrier precedes both clocks. Repeat
the aggregate after join to check the full surviving set: 5 for a constraint
or size rejection, 0 for deferred FK failure and 7 for success. Replay must
reject mask 1 during the race. Only the first snapshot counts toward overlap.
