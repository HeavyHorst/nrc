# Admission and backpressure on one worker port

Which request can use the last slot or byte, and when can it be reused? Derive
the contracts from `docs/DEVELOPMENT.md:1261-1296,1330-1337` and the slow-port,
connection and reserve tests in `workspace_db/executor_linux_test.odin:1090-1292`.
Use Category B timeboxes for worker calls and the two SPSC publishers. A held
result can outlive publication by an arbitrary number of worker calls.

## Workloads

| Case | What distinguishes correct admission |
|---|---|
| Slots | Repeat writers stop at half. New writers fill the other half. A read still fits. Releasing it cannot create a writer slot. |
| Bytes | One byte over the repeat threshold fails. An exact fit succeeds. A read takes the last reserved byte. |
| Connection count | Reads and writes share four slots. Internal key zero can hold five jobs. |
| Connection bytes | Two exact charges fit 8 MiB. An extra byte fails. Internal requests still pay the port budget. |
| Held stream | A second writer stays blocked after a nonterminal return and while the terminal result is held. Closing admission rejects new work. |
| Reader borrowing | Readers fill unused writer capacity. A repeat writer at a full port gets worker overload. |

Check rejection reason, absence of side effects, slot and byte conservation at
each level, and restored capacity after terminal release. Use a second connection
to compare exact task IDs after drain. The harness chooses specific releases;
the model varies release order and retry timing after the initial burst.

## Bounds

One port, two lanes, successful SQLite commands, up to eleven attempts, one
two-chunk stream, no allocation failure. Use smaller port budgets while retaining
the real per-connection limits. No network retry policy, fairness, physical queue
occupancy, or memory bound outside charged requests. [Source map](analysis-report.md).
