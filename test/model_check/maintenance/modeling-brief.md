# Monitor maintenance retries on credit release

When all 48 writer slots are occupied, the worker remembers the refused maintenance job. It retries after a final completion returns credits, before processing more socket input. A retry uses the current tick's budget and never reserves a slot permanently. [Admission.tla](spec/Admission.tla) checks progress assuming writers finish. With retries disabled, 32 writes can finish and 32 replacements can arrive before every tick. `saturation.log` must reproduce that old cycle.

The [pressure probe](../../e2e/maintenance_load_test.go) fills the port with 48 WebSocket clients and disables further ticks after one refusal. The first release must return occupancy to 48 with maintenance at FIFO position 49. Clients refill the queue behind it. [Pressure.tla](spec/Pressure.tla) checks this order and the final drain. The probe checks SQLite after refusal, after the group containing the page commits and after all 111 client writes finish.

## One small write returns enough bytes

Maintenance returns two cursors inside the completion. The live probe checks that it charges only the completion and ordering record, which every writer already pays for. The [worker test](../../../worker_db_test.odin) fills a reduced byte budget with two CreateTask writes and six slots left, with and without reserved read bytes. It checks admission immediately after the first release, before a second release or tick. Restoring the old frame charge must fail that assertion.

The byte model scales each small write to three units and maintenance to two. With the old frame allowance, maintenance needs four units and a replacement write can win every retry. `byte_saturation.log` must show this cycle in the reduced configuration. This does not establish that the old cycle could repeat indefinitely with the production mix of requests and 10 MiB writer budget. The guarantee concerns credit availability after a final writer release, not allocator failures or elapsed time.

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
