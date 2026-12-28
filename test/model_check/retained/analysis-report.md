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

`sitesN.json` groups worker readings by server process. In version 2 each row
starts with the scenario, zero-based process generation and one-based worker
ordinal. The probe collects and removes the files after each exit. The keys
identify a sequence (`stage`, `write`, `sync`, `seal`, `recovered`, `expire`),
a request (`result`, `follow`, `hold`, `membership`, `pin`, `release`, `block`,
`config`) or an exit code. Case 2 records `exit-82` after applying the sync.
Case 3 records `due-1` and `resumed-1` before applying it. `open-0` records
the initialized shard's high water, durable active record count, pending and
sealed counts, and retention in nanoseconds.

The [archive check](../../retained_evidence.py) checks each model state and
cursor, including steps that consume no event. It joins the append result to
the cleared batch and the applied fsync snapshot by sequence within a process.
It credits restart recovery of the complete row set only for empty or single-row
shards, and credits duplicate retries from the handler result rather than the
later broadcast count. In cases 6 and 8 the worker publishes membership, releases
the reader and only then stages the held send. `Leave` includes the release;
`Deny` records the client's subsequent checks. In case 7 the send completes
before the reader is pinned. The second restart uses only recovery readings;
the offline membership observation belongs to the later `Pair`.

The probe waits for both an ACK and the previous seal before continuing. The
worker can publish the seal while the write is in progress. The checker bounds
that publication by the surrounding requests rather than ordering it by the ACK.
Case 4 also allows either worker order for the two concurrent duplicate retries.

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
