# Reading the monitoring campaign

The [runner](../../run_monitor_model.py) freezes the checkout and records thirteen
histories. Each model must reach `Done` while consuming its entire history
before free exploration. A timeout or a TLC error fails the campaign.

## Incident lifecycle (`monitor1` through `monitor4`)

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

This model covers one instance, one route, two episodes and two process kills
after replies. The probe checks the 60-second lease before reclaim and settlement.

## Additional observations

Each additional model has a safety invariant, a reachable scenario (`Hunt`)
and a deliberately faulty transition that must violate safety.

- `lease1/2`: subject, action, requested generation, result (9 for constraint), then persisted head ID, generation and owner. The probe supplies nanosecond timestamps to the production SQLite routine. It runs both serial orders at expiry, not a wall-clock thread race. The model compresses idle time. The probe checks exact deadlines and attempt counts.
- `overflow1`: action, state, sync-version flag, loss count, item count and cursor. Action 0 records measured queue occupancy in place of state. On rejection the state is the SQLite code and item count is the frame count. Synthetic rows on another route fill the budget. The probe compares the original firing ID and body, exact page and settlement versions, and incident IDs across a 32+1 page split and a replacement set of 32. Each cycle includes one recovery. The model varies its position relative to paging and counts missed transitions rather than allocating global IDs.
- `race1` through `race4`: tag 0 selects the scenario. Tag 1 gives both outcomes in socket order, tag 2 the sequence, value, failure count and open flag, tag 3 the run outcome against a confirmed edit, and tag 4 a restart. Cases 1 and 2 race identical and conflicting inputs respectively, then race a run against an edit. Both writes finish before either read. Cases 3 and 4 retain the conflicting inputs but order the edit after and before the run respectively. The model requires witnesses for both orders in case 2.
- `commit1/2`: tag 0 selects the cut. Tags 1 and 3 count run receipts, instances, episodes, incident assets, webhooks and snapshot pages before and after retry. Tag 2 records sequence and replay flag. The probe also compares full rows on replay. The gate stops the process on either side of SQLite COMMIT, not inside a filesystem write.

These runs do not simulate power loss or exercise HTTP receivers or DuckDB history.
