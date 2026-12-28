# Reproduce the paired check

Run `python3 -B test/run_executor_model.py --output /tmp/nrc-sql-pair` with a
fresh directory. The [executor probe](../../sqlite_executor/harness/probe.odin)
supplies both models. The runner takes every `execute` event from each accepted
long workload without changing times, order or values. Each lane must supply two.

Mode 7 keeps both lanes alive for 256 rounds. It alternates submission orders
1234 and 1243, varies read 1's SQL work and runs independent SQL before
submitting job 3 every fourth round. After all four completions, a separate
handle checks both task IDs and clears the table. Each lane logs 512 calls.
The focused search advances the round only after four matched calls. The
temporal replay repeats the lane cursors for each of the 255 resets.

Mode 8 alternates which lane receives the first submission every two rounds.
Reader 1 and writer 3 rendezvous before their SQLite calls. Odd rounds run
a table-free aggregate on the reader first. In the last two rounds of each
block of 16, the writer then the reader takes a longer aggregate before its
timed call to encourage disjoint windows in both directions. Only the final
two pairs require a particular order: first snapshot before commit, then
commit before snapshot. The second lane waits outside its measured interval
for the first call to finish. Both pairs stay in the overlap denominator.
The reader must still have no snapshot on main. A separate connection verifies
task 3, clears the table and checks it is empty before the next pair. The lanes
and database stay warm. Mode 4 of the TLA+ model collects all witnesses in one
search with 127 resets. Temporal replay starts from 128 independent initial
states, each with access to just one writer and one reader call.

Mode 9 repeats mode 7 on a fresh database. Only writer 3 and reader 4
rendezvous, using the same pre-call work as mode 8. Reader 1 can finish
without either of them, so writer 2 can still run first. The timers start
after the rendezvous and the extra work. The runner reuses the four-job
model and stores this replay under `transactions/contended`.

Mode 10 adds two rendezvous per round on another fresh database. Writer 3
meets reader 1, then writer 2 meets reader 4. Writer 2 depends on reader 1,
so only writer order 32 can occur here. Odd rounds sweep a table-free
aggregate of up to 256 rows on each reader after rendezvous but before
timing the first step. Even rounds start both calls without that work.
`transactions/two_waves` has its own search, replay and controls. Mode 7
remains the only four-job batch without a rendezvous.

The `swap_inserts` control rebuilds only the disposable fixture. Its first
writer must see the other task, with count one. Both final IDs still exist.
The runner passes the same mutated run through the detailed replay before
requiring the focused search to exhaust all orders without a witness.
