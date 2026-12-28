# Three workspaces on one SQLite shard

Can three workspaces reuse the same writer name and operation ID without mixing receipts or events? The [probe](../../e2e/shared_shard_test.go) holds the first request until the worker admits all three. The executor reports the actual members and frame counts inside one open transaction on shard 40. Each request creates two tasks, a note and an edge from the second task to the note.

| Trace | Middle request | First commit boundary |
|---|---|---|
| bundle1 | Valid | Release |
| bundle2 | Edge to A's asset | Release |
| bundle3 | Valid | Kill before COMMIT |
| bundle4 | Valid | Kill after COMMIT, before delivery |
| bundle5 | Edge to A's asset | Kill after COMMIT, before delivery |

An independent SQLite reader checks the graph, history, counters and receipt at each cut and after release or restart. Restart moves shard 40 from worker 0 to 1. The probe reads all three workspaces before retrying twice with new correlations. In the live rejection cases, A has staged asset 1 before B tries to reference it. The model abstracts the target as foreign in every permutation. B retries with its own newly created note. A committed operation must keep its original receipt and produce no new broadcasts.

[Shared.tla](spec/Shared.tla) explores all six admission orders per round. The live rounds use ABC, CBA and BAC. Tags 0–3 record the case, admission, group member and gate. Tags 4–7 record the SQLite snapshot, kill, release and result. Tags 8–10 record subscriber frames, paired ping fences and workspace reads. The test build queues pongs behind earlier events and skips periodic monitor maintenance to isolate the group. Socket reads record observation order only.

The [load probe](../../e2e/shared_load_test.go) fills 48 writer slots, observes two overload replies and retries those operations at positions 57 and 73 among 112 admissions. Groups of 32, 32, 32 and 16 leave work pending through both refills. [Load.tla](spec/Load.tla) checks nine pairs of retry positions. It accounts for returned credits at ACK collection because the probe waits for all group replies before refilling. This bounds progress after admission, not waiting time before a retry or fairness under arbitrary traffic.

After the queue drains, both peers resend their accepted operations. The probe checks the original task IDs and fields before reading the final task lists. The delayed-peer mutation swaps the second peer with the first job of the last group, preserving the final counts.

`bundleN-sites.json` joins worker admissions to SQL readings by correlation and request ID. The executor reads each workspace after its savepoint and all three immediately after COMMIT. The audit checks task, edge and history counts, asset IDs and original receipt correlations. A killed process supplies no rollback reading. `load-sites.json` pairs each successful admission with its credit return using the request ID and operation ordinal.

Replay must reach `Done` and consume every event. Separate searches check both models without a trace. Negative logs alter the observations. A second server build suppresses just the third workspace's edge broadcast in bundle1. The runner checks the exact difference before rejecting that log. The crash cases cover one process kill, not power loss.
