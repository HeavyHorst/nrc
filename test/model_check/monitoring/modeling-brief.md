# Monitoring across two restarts

Can an old command change an incident after it closes? Can a dispatcher replay
a settlement without removing the next event? The [contract](../../../monitoring/README.md)
gives the evaluator, operator and webhook dispatcher different retry rules.

The [Go probe](../../e2e/monitor_model_test.go) creates a monitor in a fresh NRC
server. The evaluator reports failure, absence, query error and two failures.
The instance should open one incident on run 5. The evaluator claims its firing
event, then the probe kills the process. After reconnect the evaluator changes
the condition, then just the measurement. Both retries must fail. It then
repeats the original run with a new correlation ID and reclaims the same event.

| Case | Operator uses the original Incident revision | Closure | Firing settlement |
|---|---|---|---|
| 1 | Before closure, retry before and after | Recovery | After closure |
| 2 | After closure | Recovery | Before closure |
| 3 | Before closure, retry before and after | Retirement | After closure |
| 4 | After closure | Retirement | Before closure |

In cases 1 and 3 the checker also tries to replay the operator's acknowledgment.
Only the operator should receive the original receipt. The dispatcher first
tries the wrong generation, then settles the live lease. After the second kill
it tries a different action on that generation, repeats the exact settlement and
drains the route. Only recovery should have queued a second event. Retirement
also changes the Monitor revision. An old run must fail, while two new failures
reactivate the same instance and open a distinct incident. Replaying the old
retirement must leave the new incident open and both incident revisions intact.

## Four additional boundaries

| Model | Probe | What must survive |
|---|---|---|
| [Lease](spec/MonitorLease.tla) | [SQLite writer](../../../sqlite_monitoring_test.odin) | Two subjects compete for one event. At the exact expiry instant, either order of claim and stale ACK must leave the new owner in control. |
| [Overflow](spec/MonitorOverflow.tla) | [SQLite commands](../../../sqlite_monitoring_overflow_test.odin) | Fill the 10,000-row budget twice. A recovery after paging invalidates each snapshot. Settling an obsolete token must preserve the newer loss marker. |
| [Race](spec/MonitorRace.tla) | [Concurrent sockets](../../e2e/monitor_race_test.go) | Two evaluators submit identical or conflicting measurements at the same sequence. An operator changes the threshold while a run is outstanding. Only current-revision failures count toward the new threshold. |
| [Commit](spec/MonitorCommit.tla) | [Process kills](../../e2e/monitor_commit_test.go) | Kill the server just before SQLite COMMIT and just after it returns, before the reply. An exact retry must leave one copy of all six effects. |

The [analysis notes](analysis-report.md) describe the observations and bounds.
