# Task creation across two workers

What can a subscriber see when two workspaces commit independently and the server stops before either writer gets an ACK? The [probe](../../e2e/system_model_test.go) uses the same principals and operation IDs in both workspaces, with distinct task titles. Each workspace has two writers and one subscriber. Worker stats identify the owner of each shard.

The [runner](../../run_system_model.py) adds gates around SQLite COMMIT in a temporary checkout. Both executors must reach their gates before either peer submits a write. Each worker reports successful admission of the peer while both executors remain blocked. The test build sends ping replies through the normal queue so they cannot overtake earlier task frames. An independent SQLite reader checks which writes are already visible.

| Case | Shard 40 | Shard 21 | Next observation |
|---|---|---|---|
| 1 | Before commit | Before commit | Release both writers. Each subscriber sees two new tasks. |
| 2 | After commit | After commit | Disconnect both primary writers, wait for handle removal and subscribe their replacements before release. Each worker reports a stale completion. The original subscribers and replacements see both new tasks. |
| 3 | After commit | Before commit | Kill the process. Shard 40 retains the second task. Shard 21 retains only the seed. |
| 4 | Before commit | After commit | Kill the process. Only shard 21 retains the second task alongside the seed. |

After a kill, three workers replace two. Shard 40 moves from worker 0 to 1 and shard 21 from 1 to 0. The probe reads SQLite and the subscriber's task list before either writer retries. Each writer then retries twice with fresh correlations. Replaying a committed operation returns its original task without broadcasting. Only a missing operation produces a new broadcast.

## What the trace checks

`system1.json` through `system4.json` record observation order, not a total order of execution on different sockets. Tag 0 selects the case. Tags 1–7 identify routing, send, ACK, broadcast, ping fence, durable prefix and task list. Tags 8–13 identify the commit gate, peer admission, replacement connection, process kill, release and stale callback. Task keys 1, 2 and 3 denote the seed, primary and peer. The probe checks task fields and stable identities before projecting them to keys. It joins each SQLite task to one history row and one receipt and compares the complete rows across reads.

Tag 14 records broadcasts on the replacement writer. The probe does not require reuse of a particular socket number.

Tag 15 means the probe retrieved a marker the executor wrote immediately after COMMIT. It does not timestamp the commit. The probe consumes each marker once before reading its completion. A post-commit gate (tag 8) takes the primary marker itself, leaving only the peer marker after release. A pre-commit gate reads the staged writer view instead, leaving both durable markers for release. Both tags carry the shard, correlation, operation key, writer row count, replay bit and SQLite autocommit flag. The executor checks that task, history and receipt counts agree. Tag 11 includes the worker count from a new stats request after restart.

Replay uses a cursor per shard. Each cursor follows the retrievals and socket observations on that lane. Scenario selection and the release or restart barrier advance both cursors together. A TLC witness can interleave independent observations differently from the collector. Its order does not establish which shard committed first. The audit maps each edge back to its original probe index.

[System.tla](spec/System.tla) interleaves the two lanes. A durable prefix represents the three linked tables because each lane processes the primary before the queued peer. Replay requires both lanes to finish and consume the entire log. A separate search explores the bounded model without a log. Negative traces change delivery, commit visibility and recovery. A rebuilt server drops broadcasts when the initiating connection disappears. The runner requires exactly four missing deliveries (two subscribers per shard) and rejects the resulting history.

The bounds are two workspaces, three create keys per workspace, two retry rounds and at most one process kill. The checks stop at the final response fences. They do not cover power loss, arbitrary socket scheduling or other mutation types.
