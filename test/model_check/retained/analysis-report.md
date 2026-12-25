# What the retained traces measure

`chatN.json` records observations in probe order. Reading two sockets in order
does not establish which reply the server sent first. The worker markers
identify the internal boundaries that matter for each race.

| Tag | Observation |
|---|---|
| 0–2 | Scenario, ACK (correlation and sequence), page (exclusive cursor, high water, sequence/ID pairs) |
| 3–5 | Restart, process exit code, publication through sequence 3 |
| 6–10 | DM opened, leave confirmed, Alice's list size, correlated ID conflict, short retention active |
| 12–15 | Send admitted, reader pinned, Alice's requests denied, Bob's list size |
| 16–19 | Successful fsync callback held, pending duplicate found, rotation blocked, observer broadcast count |
| 20–21 | Reader blocks cleanup, worker adopts removal of four segments |

The probe checks timestamps and complete messages before reducing history to
IDs. It retries only explicit overload or maintenance responses within a time
limit. Those responses do not advance the model.

`Trace.tla` must consume the full log and reach `Done`. Each negative control
must exhaust the search without a match. The runner then checks the bounded
model without a log, finds witnesses for both DM orders and tests whether the
invariants catch deliberately altered transitions.

The runner also rebuilds a disposable server that broadcasts duplicates and
repeats case 2. This trace must differ only in tag 19 (one delivery instead
of zero). TLC must reject it even though the ACK and both histories agree.

The E2E build rotates at 128 bytes. The probe waits for the worker to adopt
each sealed prefix through sequence 4. The model tracks the prefix length and
the visible retention floor, not individual files or reclaimed disk space.
The probe passes a maintenance time that puts the cutoff one nanosecond after
the fourth segment's latest timestamp. It calls maintenance again after the
read finishes and waits for the worker to adopt the updated manifest. Restarts
use five minutes then 24 hours of retention with a fixed five-minute dedup window.

Only the first append separates staging, writing and sync. Later writes group
those steps. The exits test process loss on a running host, not power loss.
The eight schedules do not establish fairness or cover arbitrary interleavings.
