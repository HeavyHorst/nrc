# Monitor maintenance can miss every free slot

When a worker finds all 48 writer slots occupied, it abandons the maintenance attempt until a later timer tick. [Admission.tla](spec/Admission.tla) lets 32 writes complete between attempts. If 32 new writes take their places before every tick, users make progress but maintenance never enters the queue. `saturation.log` must show that cycle. A passing campaign confirms this limitation. It does not certify starvation freedom.

The [pressure probe](../../e2e/maintenance_load_test.go) exercises the finite prefix with 48 WebSocket clients. It arms two real timer attempts at capacity, with a drain and refill between them. The third attempt gets slot 32 in its group. Another 16 writes wait behind that group. The probe checks SQLite after each refusal, after the page completes and after all 111 writes finish. [Pressure.tla](spec/Pressure.tla) explores the timer at positions 81 through 96. The cyclic model assumes the worker keeps taking steps and ignores other limits such as byte credits. It guarantees admission only when a tick sees a free slot in this abstraction.

## A maintenance page shares the outer commit

The [mixed probe](../../e2e/maintenance_model_test.go) queues two transactions around one maintenance job on shard 0. Each transaction creates two tasks, a note and an edge. The executor checks the actual three members before COMMIT. A separate SQLite reader checks monitor freshness, failure counters, records and receipts. The first page ages 64 of 65 instances.

| Trace | Cut | Required observation |
|---|---|---|
| maintenance1 | Release | Both graphs commit with the first page. The worker resumes at 64. |
| maintenance2 | SIGKILL before COMMIT | No graph or stale row survives. Restart takes two pages. |
| maintenance3 | SIGKILL after COMMIT, before callbacks | Both graphs and 64 stale rows survive. The scan starts at zero and only one row remains eligible. |
| maintenance4 | No crash | Shards with 321, 257 and 193 instances rotate. All three still have work when the second tick starts with shard 2. The two ticks complete eight and seven pages. |

Both writers retry twice. The harness checks their result IDs and correlations and rereads SQLite after each round. Both kills precede the callback. The `resume` mutation fabricates a cursor that the worker never received. [Maintenance.tla](spec/Maintenance.tla) explores all six assignments of the three shard sizes. Tags 0–6 denote case, snapshot, page callback, result, admission, commit gate and kill. Page events carry shard, input and output cursor pairs, tick and remaining budget. The harness records observations in collection order, not network arrival order.

The [runner](../../run_maintenance_model.py) instruments a disposable build. It gates the timer during setup, defers unrelated shards, advances only the maintenance request timestamp by one hour and holds the writer at selected boundaries. It leaves queue capacities and the SQLite page size unchanged. A second build reduces the tick budget to seven. The runner checks the exact changed tick and budget fields and rejects that trace. The scenarios cover process death, not power loss, elapsed-time guarantees or a live production deployment.
