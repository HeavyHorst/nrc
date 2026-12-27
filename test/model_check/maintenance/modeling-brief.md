# Monitor maintenance retries on credit release

When all 48 writer slots are occupied, the worker remembers the refused maintenance job. It retries after a final completion returns credits, before processing more socket input. A retry uses the current tick's budget and never reserves a slot permanently. [Admission.tla](spec/Admission.tla) checks progress assuming writers finish. With retries disabled, 32 writes can finish and 32 replacements can arrive before every tick. `saturation.log` must reproduce that old cycle.

The [cycle replay](../../admission_replay.py) checks the TLC state and action chain, including the closing edge. It feeds two iterations to the worker test before the WebSocket probes add instrumentation. Each schedule runs against the current source and a disposable build with one historical behavior restored. The current worker must admit maintenance on the first release. The build without retries must let clients refill twice after 32 releases each. Both builds must pass the Odin test and report the expected counters. A build failure or timeout proves nothing.

The [pressure probe](../../e2e/maintenance_load_test.go) fills the port with 48 WebSocket clients and disables further ticks after one refusal. The first release must return occupancy to 48 with maintenance at FIFO position 49. Clients refill the queue behind it. [Pressure.tla](spec/Pressure.tla) checks this order and the final drain. The probe checks SQLite after refusal, after the group containing the page commits and after all 111 client writes finish.

## One small write returns enough bytes

Maintenance returns two cursors inside the completion. The live probe checks that it charges only the completion and ordering record, which every writer already pays for. The [worker test](../../../worker_db_test.odin) fills a reduced byte budget with two CreateTask writes and six slots left, with and without reserved read bytes. The regular test stops at the first release. Under replay the old frame charge must cause two timer refusals and two failed retries. The retry step observes the attempt inside release without injecting an extra timer.

The byte model scales each small write to three units and maintenance to two. With the old frame allowance, maintenance needs four units and a replacement write can win every retry. `byte_saturation.log` must show this cycle in the reduced configuration. This does not establish that the old cycle could repeat indefinitely with the production mix of requests and 10 MiB writer budget. The guarantee concerns credit availability after a final writer release, not allocator failures or elapsed time.

## Large transactions can exhaust bytes before slots

The [blend probe](../../e2e/maintenance_blend_test.go) holds the writer while eight transactions of 30 tasks each queue behind one small write. A ninth transaction exceeds the 10 MiB writer budget. Another 39 small writes still fit. The timer now sees 48 occupied writer slots. An independent read completes, but its release leaves all writer slots occupied. Only the first writer release admits maintenance. The worker checks the identity and remaining credits at each release. Release 32 opens the second group so the page joins the remaining 16 writes. The probe verifies 280 tasks before retrying the refused transaction and 310 afterward, including receipts and history.

`blend.json` records cumulative writer bytes. The matcher checks each increase and the refusal boundary before mapping small and large charges to [Blend.tla](spec/Blend.tla). Its representative costs preserve which requests fit in this workload. The read must finish after the timer's refusal to trigger the second attempt. This finite burst tests progress through one refusal and drain, not fairness under unlimited arrivals.

## A slow subscriber and a held stream have separate lifetimes

The [stream probe](../../e2e/maintenance_stream_test.go) completes a blocker with 340 dependents. The subscriber stops reading with small socket buffers on both ends. At least 64 updates queue and a send must still be in flight when an independent read completes. A test gate holds the first returned chunk on the executor. The gate, rather than TCP, keeps the writer occupied. The read must see an empty workspace while two writes and a maintenance page wait behind the stream.

The worker then withholds the final return until the executor scans the queued work. The executor must consume the return before it begins the next group. Removing the dispatch guard must trigger the pre-BEGIN assertion. Event 12 requires the maintenance callback, an empty pending map and zero outstanding slots and bytes.

[Flow.tla](spec/Flow.tla) explores read positions and three outcomes. Live delivery checks all 341 updates. SIGINT begins shutdown with four writer credits outstanding. In both cases the final chunk releases its credit before the next group commits. SIGKILL leaves only the unblock transaction durable. After restart, the probe checks SQLite and runs the missing page. The group waits in the queue at this cut. The separate commit gates below cover a kill inside the group.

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
