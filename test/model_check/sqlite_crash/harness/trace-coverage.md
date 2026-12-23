# Crash boundaries and controls

| Cut | Recovered tasks | Resubmit | Final tasks |
|---|---:|---|---:|
| Before group COMMIT | 0 | yes | 1 |
| First WAL frame header only | 0 | yes | 1 |
| Commit frame synced, still inside SQLite | 1 | yes | 1 |
| COMMIT returned, before publication | 1 | yes | 1 |
| Queued, worker has not received | 1 | yes | 1 |
| Worker received | 1 | no | 1 |
| Worker received, client outcome unknown | 1 | yes | 1 |
| Legacy request after COMMIT, no operation ID | 1 | yes | 2 |

The reference model abstracts everything between the first header and the
successful sync as one step. It does not predict a crash after the complete
frame write but before sync. Each cut has one gated order. `AtMostOnce` runs
separately from the atomicity and acknowledgement checks. The controller
rejects changed recovery counts, receipts and history. Allowing the model to
stage a second task despite a receipt must violate `AtMostOnce`. A second build omits history
creation. Repairing only the missing history counts and floors must restore
replay on the same schedule.
