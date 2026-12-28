# Count the SQLite boundaries separately from the outer calls

Count every writer/read pair, including non-overlaps. Report overlapping
`execute_job` calls and the tighter commit/snapshot windows separately. One
overlapping call pair meets 20% at this granularity. A call overlap alone does
not mean replay had a choice of serial orders. The executor still checks SQL
work overlap and both completion orders, and reports its own full denominator.

The gated `visible_first` control does not require concurrent calls. It must
reach a nonempty first snapshot and retain task 3 in the second read. Change
only the reader's ID at constant count, then independently remove the retained
task from the second read. Both changes must fail. On the ungated workloads,
the same dirty-read trace must pass with only the outer call bounds and fail
when the search also uses the internal SQL timestamps.

The batch requires both writer orders and an overlapping commit adjacent to
read 4 in the witness. A missing overlap fails coverage, not SQLite correctness.
Count all 1,024 within-round boundary pairs separately from the 262,144
cross-lane call pairs in the batch. Flip the competing writer's visibility in
read 4's second observation to force rejection. Flip both observations on the
same clocks to require the opposite order. Neither edit counts as a real run.

Apply these checks separately to the free and synchronized four-job runs.
`within_round_ratio` counts positive-duration overlaps across all 1,024
pairs. `focused_ratio` counts only writer 3 against reader 4 in 256 rounds.
The synchronized run must reach 20% on that pair and show both outcomes
among overlaps. Keep the free run and the full-trace ratios in the report
even when the synchronized run meets its target.

The additional two-wave run must reach 20% across all 1,024 within-round
pairs and 20% on each of 3–1 and 2–4 separately (256 trials each). Require
both visibility orders on overlaps in each wave. Endpoint ties do not count.
The drain between rounds rules out cross-round races, but the full-trace
denominator remains 262,144. Neither controlled run estimates free concurrency.

For the synchronized two-job workload, count every round, including late
readers. The pair target requires at least 20% overlapping rounds and both
visibility outcomes among overlaps. Report the full batch denominator of
16,384 combinations separately. The start barrier is inside `execute_job`,
so outer overlap cannot establish concurrency. Reject a changing snapshot.
Accept the opposite stable snapshot on identical overlapping clocks, then
reject a stable empty snapshot on a real read that started after commit.
Conversely, reject a visible insert if the first step ended before COMMIT
started. Keep both original clocks. Missing the pair target fails the runner
after it writes the coverage report.

Explore each job set once. In the pair model, require a counterexample to
each forbidden order before checking visibility. Separate controls replace an observed ID at constant count,
expose an uncommitted task, and remove the writer's own insert from its view.
