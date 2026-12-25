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

The [analysis notes](analysis-report.md) describe the observations and bounds.
