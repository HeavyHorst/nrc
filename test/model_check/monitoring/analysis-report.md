# Reading the monitoring campaign

The [runner](../../run_monitor_model.py) freezes the checkout and records four
WebSocket histories in `monitorN.json`. The model must reach `Done` while
consuming the entire history. A timeout or a TLC error fails the campaign.

| Tag | Remaining fields |
|---|---|
| 0 | Case number |
| 1 | Run sequence, input (0 healthy, 1 failing, 3 absent, 4 query error, 5 failing with changed value), current revision flag, outcome (0 rejected, 1 applied, 2 replayed) |
| 2 | Instance sequence, observation, failures, missing count, incident open, retired |
| 3 | Episode, status (1 firing, 2 recovered, 3 removed), acknowledged by operator |
| 4 | Incident acknowledgment outcome, encoded like a run, and operator flag (0 checker, 1 operator) |
| 5 | Retirement replay flag |
| 6 | Delivery action, response state (9 for rejection), generation, event (1 firing, 2 recovery, add 2 for acknowledgment) |
| 7 | Reconnected after killing the process |

The probe checks correlation IDs, incident identity and revisions, acknowledgment
timestamps, webhook identity and lease details before projecting the replies.
Run errors must match the constraint response. Incident and delivery errors
identify the command but do not distinguish individual rejection reasons.
The two connections send requests serially. Actor and subject change together.
Replay binds each case to the ordering in the brief. Free exploration drops
this restriction and checks the entire pending queue against the expected FIFO suffix.
The [model](spec/Monitor.tla) also explores settlement between operator and
evaluator actions. `NoEarly` and `NoLate` must each produce a witness. The
negative traces change replies or the log length. The server control rebuilds
the command handler with the run replay flag cleared. The runner requires
exactly that difference before it accepts a rejected trace as evidence.

The bound is one instance, one route, two episodes and two process kills
after replies. The probe checks the 60-second lease before reclaim and settlement.
It does not cover power loss, in-flight commits, lease
expiry, overflow, HTTP delivery, DuckDB history or simultaneous socket writes.
