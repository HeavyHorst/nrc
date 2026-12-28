# Test Matrix

NRC separates fast correctness checks, deterministic simulation, real-process behavior, scheduled fault campaigns, and performance monitoring. Use the narrowest tier that exercises the changed boundary.

## Revalidate the bounded models

Run from the repository root on Linux with Python 3.11+, the normal test tools, Java, and a kernel that permits io_uring. Use a persistent report directory outside the checkout. Keep it private: the source patches include uncommitted and untracked files. The runner locks that directory and runs campaigns serially. Use one directory per checkout and avoid other root builds during a run.

```bash
out="$HOME/nrc-specular"
base=$(git merge-base HEAD origin/main)
python3 -B test/run_specular.py changed --base "$base" --plan
python3 -B test/run_specular.py changed --base "$base" --reports "$out"
python3 -B test/run_specular.py nightly --reports "$out"
python3 -B test/run_specular.py weekly --reports "$out"
```

For a branch check, use the merge base above. For a push, pass the pre-push commit instead. `changed` compares the working tree, including deletions and untracked source. Shared or unknown code selects every campaign. Documentation alone outside the model directories skips the run. `check` in the regular matrix checks TLA+ paths and runner presence without invoking TLC.

`nightly` runs all bounded campaigns with their built-in controls, including process crashes. `weekly` also rebuilds simulation mutants and repeats the SQLite executor, crash and monitoring campaigns with fresh processes at the same bounds. `--only lifecycle` selects a focused run that cannot replace a full baseline. The [example crontab](../test/specular.crontab.example) does not install a schedule or update the checkout.

After an interruption, run the same full `weekly` command against the same reports directory. The runner resumes the latest incomplete week in place if the checkout is clean and the commit, tree, comparison base, review keys, job list and saved evidence still match. Otherwise it starts a fresh report. It moves partial output to `interrupted/`, keeps completed failures and runs only pending jobs. The report becomes a baseline only after all jobs pass, including the three repeats. A focused rerun cannot fill gaps in an earlier week.

Each timestamped `report.md` and `summary.json` records the source tree, selection, previous clean passes and child results. A missing report, nonzero exit or different source fails the suite. A dash means the runner did not supply the measurement. State counts sum distinct states per exhausted search and can overlap. Mutation counts cover recorded controls on passing runs. Check the child logs for failures. Overlap pools cross-thread pairs across baseline calls. Simulation has no measured thread overlap.

The instrumentation review flags changed SQL writes, protocol names, queues, state transitions and unmapped paths. Compare those changes against the named campaigns' probes even when the run passes. The scan is heuristic and cannot prove that probes cover every write. Nightly and weekly runs compare with the last successful clean full run on the current history, or HEAD if none exists. Set `--base` to the last manually reviewed commit to keep earlier changes visible until review.

`model_review` in the plan and report lists candidate modules and review questions for each affected campaign. Check `removed` and `added` against the intended contract. The scan reads literal invariant and property names from configs and application runners. It cannot infer dynamically generated checks or decide whether a changed assumption is valid.

### Separate real actions from accepted scenarios

Open `real-coverage.json` in each passing job. The [audit](../test/real_coverage.py) counts actions with an implementation counterpart, including ones that no trace reaches. It lists exclusions and the reasons. A counted action needs a reviewed source for its observations and a complete accepted trace. The report separates event-only actions from actions with measured fields. A run can pass below the 90% target. Read `missing` before interpreting the result.

A correct end state can leave every intermediate action unverified. For example, a SQLite snapshot establishes which tasks survived a restart, but cannot tell when an executor transferred ownership. The application inventory lists direct TLA+ writes as review leads. Check helper calls and whole-record replacements by hand. The audit covers the named model actions, not all code paths or every possible fault.

For graph acknowledgments the browser records pending asset and edge calls by correlation ID. Cascade checks the task, asset and edge caches at reconnect and after reload. Chat checks the sequence and message IDs in history pages. Monitoring checks row counts after restart and retry. Each sample supports only its own transition. The monitoring reads, for example, cannot establish the time of the commit.

### Check a change against unchanged actions

`python3 -B test/run_specular.py weekly --only maintenance --reports "$out"` exercises the historical slot retry in [Update.tla](../test/model_check/maintenance/spec/Update.tla). The focused view stops after the first group. The open view allows bursts of replacement writers. A separate check verifies that the full model's transitions fit the open view. The runner matches the full witness against the live worker prefix and checks that delaying the retry violates `FirstRelease`.

`incremental` in the maintenance job compares the two revisions at this slot-pressure boundary. It records a stale model repair separately from an implementation change. Unknown source revisions require human review even if TLC passes. A decision about slot pressure says nothing about byte pressure.

### Check the source of a guarantee

Each selected job records `contracts` in `summary.json`. The [source index](../test/property_sources.py) links every campaign to at least one production site, observation and named model check. `check` rejects missing or ambiguous anchors. Six campaigns also index individual mutation controls: SQLite Executor, Maintenance, Group Commit, Concurrent Groups, Admission and Stream Return. The other 34 have one representative guarantee each. A source link alone does not show that a mutation would fail.

When a search model changes, `property_deltas` compares the old and new obligations on each bounded graph separately. An `old_only` witness satisfies only the old predicate, so it shows a tightening. `new_only` shows a relaxation. Witnesses in both directions mean neither implies the other. A predicate equivalent to `TRUE` on correct runs may still be essential: the mutation controls check it on faulty runs. `--plan` does not invoke TLC.

For a standalone comparison run `python3 -B test/property_delta.py OLD_SPEC NEW_SPEC --module Maintenance`. Both sides need matching variables and scalar constants. The suite reads each revision's primary search config or application invariant list and repeats Linux checks per mode. TLC compares state predicates on reachable states, action predicates on transitions and temporal formulas on configured behaviors. It compares fairness on graphs without the fairness assumptions. Equivalent obligations do not imply equivalent graphs. Unsupported inputs and incomplete searches produce no equivalence verdict. Generated hunts, replay helpers and mutant configs are separate checks.

### Recheck a finding after a correction

`python3 -B test/run_specular.py findings --reports "$out"` shows the local `findings.json` ledger. Each failed job opens or reopens an observation keyed by campaign, exit code and error text with the run directory normalized. A failed test alone does not establish a product bug. Keep the original report directories alongside the ledger. A routine pass leaves open findings alone.

Inspect the failing trace and source, correct the model or implementation, then run:

```bash
python3 -B test/run_specular.py repair --reports "$out" --finding "$id" \
  --resolution model-repaired --reason "$explanation"
```

Read `diagnosis` in the failed job first. The runner routes snapshot, trace, property and reproduction failures to different checks. For a failed executor baseline it can also run the independent checker on the raw trace before the regular comparison stage. These are leads. The reviewer decides what failed and edits the source. A failed repair keeps the finding open and links a different failure through `follow_up`.

Choose `model-repaired` for a model correction, `instrumentation-repaired` for a probe correction, `fixed` for an implementation correction or `false-positive` to explain a spurious failure. The runner compares against the failed tree, including its local patch. File filters cannot prove causality. A changed verdict or removed invariant requires `property-revised`: justify the witnesses against the source in `--reason`, or restore the old rule and explain why. A property review reruns the comparison against the original base.

A successful review applies only to the same base tree, model directory and per-case verdicts. Nightly and weekly runs still execute both graphs. They reuse the decision only if the review key matches. An incomplete search cannot yield approval, even when another failure hid it in the first run.

Before recording a resolution the runner repeats the entire campaign at weekly strength, including any scheduled repeat. For Linux model and property repairs it also verifies and replays saved baseline `Search_<case>.ndjson` histories from failed jobs. For SQLite executor repairs this includes all ten available negative inputs, the Python comparison and the three baseline transaction projections. See `rechecked` for the verdicts. Probe fixes use fresh traces because the old observations may be wrong. Maintenance repairs compare the archived admission schedules with fresh worker runs. Malformed cycles retain their digest and require an explicit instrumentation correction with fresh valid schedules. Other scenarios and controls run on fresh fixtures.

The SQLite executor campaign also runs an independent Python model of the four-job probe. It checks queue and credit ownership, execution order and SQL visibility from the raw events. `comparison` records whether it accepted each of seven histories and ten altered inputs. The campaign requires agreement with TLC on all 17. The Python model checks observable constraints; only TLC searches for a complete ordering.

### Reproduce a refusal and check progress

Run `python3 -B test/run_specular.py nightly --only admission group_commit concurrent_groups fairness stream_return event_loop budget starvation wakeup rearm --reports "$out"` for these executor checks. Each campaign requires a successful replay covering every action in its event inventory. An event with no sampled fields establishes occurrence only.

- `admission` translates two finite TLC counterexamples into `submit` calls. The fixture holds publication until the final attempt. On the fifth submission, the count mutant reports a worker limit instead of a connection limit. On the third submission, the byte mutant refuses a write that fits exactly. The original executor must disagree with each mutant only at that last attempt. See `executor_replay` for the inputs and observed balances. The translator rejects other schedules.
- A separate `admission` search varies which of five held completions the worker releases before retrying. It tries zero through three releases without repetition. Each order runs against the original executor and a build with a lower writer limit. The runner minimizes differences by deleting releases while preserving the same verdict pair. To repeat a saved case and its subsequences, run `python3 -B test/run_executor_model.py --model admission --replay-order "$input" --output "$fresh"` with the saved `inputs.json` and a new directory. This checks worker choices, not all thread schedules.
- `admission` and `group_commit` check eventual release and completion in every finite mode. Group Commit also checks that every submitted write gets a decision. These checks assume runnable actors eventually run and SQLite calls return. The `progress` controls reach a held final chunk and a pending rollback, then relax fairness at those points. TLC must show a stalled cycle in each case. This does not prove fairness under unbounded arrivals.
- `fairness` supplements exhaustive searches with three seeded samples of 20,000 transitions under four-queue pressure. Each of 20 consecutive, non-overlapping 1,000-step blocks must serve and replenish each queue at least 32 times. The `DeepLost` control drops a replacement after the first block. `deep_simulation` lists the logs, seeds and command receipts. These samples exclude idle lane scans and do not count toward the exhaustive state total.
- `stream_return` races the worker's rearm with publication of the next chunk. `event_loop` races reader and writer publications to the same worker wake. These are separate from ordinary schedules. The report gives strict overlaps among targeted pairs separately from all cross-thread pairs. The producer race does not measure time inside `ppoll`.

- `budget`, `starvation`, `wakeup` and `rearm` measure competing publications, callback dispatch, eventfd operations and repeated refills respectively. The suite recomputes overlap from raw intervals. Less than 20% overlap or a missing required outcome fails the coverage gate. Scheduling alone can cause that failure.
- `rearm` and `starvation` each run three seeded samples of 20,000 transitions. Separate finite searches check progress under weak fairness. The negative controls keep one lane busy while another stalls, or serve new sends while an old send waits forever.
- `group_commit`, `concurrent_groups` and `stream_return` each ask TLC to reach two predefined worker cuts. Observe after submission two or three, release the held chunk or the read first, or disconnect the requester or subscriber before draining. The harness follows the worker projection of each witness. Other threads can interleave freely. Each `worker_plan` branch stores the path, inputs, observed intervals and a rejected result change. Model repairs replay saved worker and contention histories including their negative controls.
- `concurrent_groups` checks seven invariants and changes the scope of W2 in a separate executor build. R7 waits for W3's finished sequence. The reader can start before the writer closes its spool file.

### What a passing replay establishes

`--plan` lists `evidence_classes` by campaign. Each job in `summary.json` records its `evidence_class`, shown as **Replay method** in `report.md`. Weekly repeats use the same method. Check the result separately: skipped and failed jobs provide no new passing evidence. These classes describe NRC's trace checks, not grades or a claim that every implementation behavior has been modeled.

| Replay method | What the matcher checks | Limit |
|---|---|---|
| `interval-linearization` | A complete model order fits the measured intervals and each owner's event order. | One compatible order suffices. The method alone does not establish that operations overlapped. |
| `serial-observation` | The model accepts the recorded sequence from deterministic simulation or ordered Linux observations. | No search over competing thread orders. |
| `scenario-with-intervals` | Selected calls must also admit a complete real-time order against an independent reference state. | Only the named histories have timeboxes. Overlapping calls need not execute SQL simultaneously. |
| `projected-scenario` | Selected events or snapshots agree with a scenario model, such as maintenance retries or records after restart. | Concurrent clients can run, but the matcher does not order all their internal operations. |

The [application matcher](../test/interval_replay.py) records owner, monotonic start and stop in nanoseconds, then the operation and observations. TLC may reorder overlapping calls. A call that ends when another starts goes first. The child report keeps the raw rows and a one-based witness order. The suite checks the order and overlap counts against the raw times. Each altered history must exhaust the search without a witness. The application counts appear separately from the baseline table.

| History | Measurements and reference state |
|---|---|
| `duplex`, `recovery`, `close_reuse` | A separate socket peer reads the sent byte, supplies a receive or observes EOF during close. Each case requires strict overlap and rejects wrong outcomes and reversed time. The dispatch callback sequence remains serial. |
| `sqlite_streams` | The reader and writer lanes overlap during reads and frame construction. TLC checks decoded values, credits and worker delivery order for two 200-frame streams and a dependent read. This does not time execution of that last read. The separate simulation covers cancellation. |
| `shared1`, `shared2` | Three writers each send three transactions. Go measures through frame read and times independent SQLite snapshots. The model allocates IDs and preserves original receipts across rejection and retry. The existing scenario checks group atomicity and crash cuts. |
| `mixed` | Two WebSocket writes and the first timer page span the same commit gate. The model stages their results, publishes them together and checks snapshots on both sides. The page ends when Go observes its callback marker. |
| `system1` to `system4` | Four writes on two shards span two held SQLite snapshots. Two further reads check the durable prefixes after release or restart. An unresolved call ends at the observed stale callback or process exit, with no ACK. |
| `incident3`, `incident4` | After an edit and restart, evaluators using the old and current revisions compete, then retry the same observation. The model checks the replies, failure streak and incident state. |
| `retained5`, `expiry`, `retained6`, `retained8` | Room reads compete with append and expiry. DM membership changes compete with writes and reads. The checks include observations after restart. |
| `graphRace`, `cascadeRace` | Two clients compete to delete an edge and its parent, or to edit a child while deleting a task. The checker compares replies and subsequent reads with the persisted graph and history. |
| `optimisticRace` | Playwright times two patches and subsequent reads, retry, merge and replay. The test executor waits for both admissions before starting the group. The model checks guards, bodies and receipts against the final SQLite state. |
| `BrowserStorageC…P…` | After restart, two tabs resume a journal while the CLI writes a separate File. The [recovery brief](../test/model_check/browser_recovery/modeling-brief.md) describes the eight schedules and their RPC and process boundaries. |

The Linux runner searches for a complete order of the recorded intervals, then replays the witness with `TraceMatched`. During replay, `Audit.tla` changes each listed observation separately and checks that `Matches` rejects the change at that step. Search runs without those extra assertions. The selected replay must also reach the hunt trigger. Only accepted baseline traces contribute to `trace-coverage.md`.

The [hunt definitions](../test/model_hunts.py) generate `Hunt.tla` and `MC_hunt_*.cfg` in the report directory. After ordinary exploration, TLC must disprove `Unreached` on the model independently of replay. The runner then checks safety and, where specified, progress under the model's fairness assumptions. An incomplete exploration fails the run. `summary.json` separates altered traces, changes to model transitions and rebuilt Odin mutants. The latter change frame scope in Group Commit, swap stream recipients or reverse queue order under sustained load. The runner must observe the intended effect before replay rejection counts.

Read `bug-report.md` alongside `summary.json`. A passing run covers the selected bounds. `workflow_complete` in the Linux templates stays false: the automatic field checks cannot establish that every observable production write has a probe. Compare the [field inventory](../test/model_coverage.py) with each model's `spec/instrumentation-spec.md` and `harness/INSTRUMENTATION.md` when changing the implementation. Historical controls in the source notes are separate from the controls recorded for a run.

The three files in duplex, recovery and close reuse come from **one dispatch thread**. These campaigns and `sqlite_crash` replay observations in stop-time order. The other Linux campaigns report overlapping interval pairs divided by all cross-thread pairs. The report flags ratios below Specular's 20% target. Gates enforce specific races and often serialize the rest of the trace. Repeating a gated order cannot establish fairness under arbitrary load.

## SQLite executor on Linux

Run `python3 -B test/run_executor_model.py --output /tmp/nrc-executor-check` with a
new output directory on a host with synchronized cycle counters. This instruments
a disposable checkout, runs real SQLite threads, then checks the recorded intervals
and explores seven bounded workloads. The two ungated SQL workloads require overlapping
reader and writer work inside transactions. A serial schedule fails this coverage check.
The report lists the job pairs separately from Specular's full-trace overlap ratio.
See the [modeling brief](../test/model_check/sqlite_executor/modeling-brief.md)
for scope and the [harness notes](../test/model_check/sqlite_executor/harness/INSTRUMENTATION.md)
for how to read the logs. This runs separately from the simulation pilot below.

The [transaction model](../test/model_check/sqlite_transactions/modeling-brief.md)
replays all four database calls from each long workload and a separate control
where the first read starts after a commit. It also replays 256 rounds on warm
lanes and 128 synchronized writer/reader pairs. The pair barrier precedes the
timed COMMIT and first reader step. See `transactions.windows` and `transactions.pairs`
for the ungated and synchronized results respectively. `transactions.contended`
synchronizes one pair per four-job round. `transactions.two_waves` synchronizes
two pairs in each of 256 rounds. Each pair must overlap in at least 20% of
rounds and show both visibility orders. The two-wave run also requires 20%
overlap across all 1,024 within-round writer/reader combinations. These
measurements exclude time at barriers and do not replace the free baseline.
The focused replay checks task identities as well as counts. A rebuilt test handler
swaps the two inserts: the detailed count check must still accept these runs and
the transaction model must reject them. This control does not modify production code.

For [single-writer rollback](../test/model_check/sqlite_rollback/modeling-brief.md), run
`python3 -B test/run_executor_model.py --model sqlite_rollback --output /tmp/nrc-rollback`.
A reader holds a snapshot across a failed write and a successful follow-up on
the same ordering key. The [cases](../test/model_check/sqlite_rollback/harness/trace-coverage.md)
include WAL write and sync errors and a denied rollback that forces a new
writer connection. This campaign needs `cc`, SQLite headers and Python's `sqlite3`.

For [crash recovery](../test/model_check/sqlite_crash/modeling-brief.md), run
`python3 -B test/run_executor_model.py --model sqlite_crash --output /tmp/nrc-crash`.
The Linux runner kills disposable test processes at six boundaries and tests
both retry choices after worker receipt. All seven keyed cases must finish
with one task, one receipt and one history entry. Only the legacy control
without an operation ID must violate `AtMostOnce` after COMMIT.

For [asset recovery](../test/model_check/asset_recovery/modeling-brief.md), run
`python3 -B test/run_asset_recovery.py --output /tmp/nrc-asset-recovery`.
One model replays three note histories and explores up to two process crashes
before a reply. The other replays a mixed WebSocket workload with a process
kill after each of the nine wrapped writes, then explores late retries.

For [browser recovery](../test/model_check/browser_recovery/modeling-brief.md), run
`python3 -B test/run_browser_recovery.py --output /tmp/nrc-browser-recovery`.
This requires Playwright and Chromium. It checks the upload handler under
Go's race detector and replays six browser restarts against a disposable
NRC server before exploring up to two restarts per submission.

For [browser recovery through the storage proxy](../test/model_check/browser_recovery/analysis-report.md#browser-and-cli-share-one-blob), run
`python3 -B test/run_browser_storage.py --output /tmp/nrc-browser-storage` on Linux
with Node 22.17+ and Playwright Chromium. Use a fresh output directory. The probe
kills disposable processes and runs offline GC only on the fixture volumes.

For [two tabs sharing a journal](../test/model_check/multi_tab/modeling-brief.md), run
`python3 -B test/run_multi_tab.py --output /tmp/nrc-multi-tab` with a new output
directory. This uses the same Chromium fixture, including real NRC and SQLite.

For [two browser clients and the Go CLI](../test/model_check/multi_client/modeling-brief.md),
run `python3 -B test/run_multi_client.py --output /tmp/nrc-multi-client` with a
new output directory. It checks delayed replies and reconnect against SQLite,
then races updates and moves against updates, moves and deletes.

For [notes, comments and links](../test/model_check/multi_client/analysis-report.md#deleting-a-note-also-removes-its-links),
run `python3 -B test/run_graph_model.py --output /tmp/nrc-graph` with a new
directory. Two Chromium clients edit or delete a note while replies are pending.

For [recursive deletes and reconnects](../test/model_check/multi_client/analysis-report.md#reconnect-after-a-partial-cascade),
run `python3 -B test/run_cascade_model.py --output /tmp/nrc-cascade` with a new
directory. The fixture builds the Go CLI and injects one transaction failure
in a disposable server build. `observed.json` includes both clients and SQLite.

For [two writers across repeated reconnects](../test/model_check/multi_client/analysis-report.md#two-reconnects-during-competing-writes),
run `python3 -B test/run_repeat_model.py --output /tmp/nrc-repeat` with a new
directory. Compare `observed.json` with `forget-observed.json` to see what
happens when the client forgets a document ID during the first reconnect.

For [disconnects around SQLite commit](../test/model_check/multi_client/analysis-report.md#disconnect-around-sqlite-commit),
run `python3 -B test/run_boundary_model.py --output /tmp/nrc-boundary` with a
new directory. Compare `baseline.json` and `mutant.json` for the effect of
changing the operation ID on retry. Only the disposable build pauses commits.

For [optimistic note updates](../test/model_check/multi_client/analysis-report.md#optimistic-note-updates),
run `python3 -B test/run_optimistic_model.py --output /tmp/nrc-optimistic`
with Node 24, Playwright Chromium and a new output directory. Compare the
editor state and SQLite snapshots in `baseline.json` and `mutant.json`.

For [guarded updates and deletes](../test/model_check/multi_client/analysis-report.md#guarded-updates-and-deletes),
run `python3 -B test/run_guarded_model.py --output /tmp/nrc-guarded` with a
new directory. Compare `baseline.json` with `unguarded.json` from the
disposable server mutant. The campaign builds the Go CLI and Odin server.

For [guarded operation envelopes](../test/model_check/multi_client/analysis-report.md#guarded-operation-envelopes),
run `python3 -B test/run_envelope_model.py --output /tmp/nrc-envelope` with a
new directory. `envelope.json` records WebSocket replies and SQLite counts.

For [CLI recovery](../test/model_check/cli_recovery/analysis-report.md), run
`python3 -B test/run_cli_recovery.py --output /tmp/nrc-cli-recovery` on Linux
with a new directory. The regular E2E suite keeps a stale edit and a late replay
after deletion. The campaign checks six projections against separate TLC models:
`cli-recovery.json` (18 task interruptions), `Assets.json` (10 note and File cases),
`Tickets.json` (14 ticket and entry cases), `MultiFile.json` (10 two-file
interruptions), `Retries.json` (16 repeated crashes and competing retries) and
`Combined.json` (eight paired CLI and server crashes with two final retries).
It also rebuilds a CLI without workspace isolation. The proxy
suite separately exercises authenticated HTTP upgrades.

Run `python3 -B test/run_proxy_gc.py --output /tmp/nrc-proxy-gc` on Linux with a
new directory for [publication and offline GC](../test/model_check/cli_recovery/analysis-report.md#proxy-publication-and-offline-gc).
It builds the proxy test binary in a disposable tree and runs the CLI, NRC and
`attachment-gc --apply` against temporary storage. `ProxyGC.json` covers three
publication cuts, two simultaneous publishers and two SQLite commit cuts.
`Staging.json` follows a temporary blob and a temporary workspace grant through
an interrupted sweep, restart, expiry and a second sweep after expiry.
The [storage campaigns](../test/model_check/cli_recovery/analysis-report.md#durable-publication-and-io-faults)
require Linux `strace` with syscall injection and permission to trace child processes.
They cover 34 publication and retry histories, 17 GC interruptions and six
combined restarts. Allow time for the server to reopen its shards on each restart.

For [paired backup and restore](../test/model_check/backup/analysis-report.md), run
`python3 -B test/run_backup_model.py --output /tmp/nrc-backup-check` with a fresh
output directory on Linux. Use Python 3.12+, the Specular Lite prerequisites, Odin, Go, curl,
GNU coreutils, tar and gzip. The Docker fixture needs no daemon. Allow at least
2 GiB of temporary space for the checkout, archives and disposable installations.

For [unversioned browser and CLI writes](../test/model_check/multi_client/analysis-report.md#unversioned-writes),
run `python3 -B test/run_unversioned_model.py --output /tmp/nrc-unversioned`
with Node 24, Playwright Chromium and a new output directory. Compare
`baseline.json` with `color.json` and `priority.json` from disposable builds.

For [cross-worker task recovery](../test/model_check/system/modeling-brief.md), run
`python3 -B test/run_specular.py weekly --only system --reports "$HOME/nrc-specular"`
on Linux with io_uring, Odin, Go, Python with SQLite and the Specular Lite prerequisites.
The runner builds two disposable servers in sequence. Run it separately from other root builds.

For [three workspaces on one SQLite shard](../test/model_check/shared_shard/modeling-brief.md),
use the same prerequisites and run
`python3 -B test/run_specular.py weekly --only shared_shard --reports "$HOME/nrc-specular"`.
The two builds exercise shared commits, retries after process death and a full writer port.

For [monitor maintenance under writer load](../test/model_check/maintenance/modeling-brief.md),
run `python3 -B test/run_specular.py weekly --only maintenance --reports "$HOME/nrc-specular"`
with the same prerequisites. The worker must admit maintenance on the first writer
release. `maintenance/saturation.log` reproduces starvation with the retry disabled.

For [retained rooms and DMs](../test/model_check/retained/modeling-brief.md), run
`python3 -B test/run_retained_model.py --output /tmp/nrc-retained` on Linux with
io_uring, Odin, Go and the Specular Lite prerequisites. Choose a new directory.
The Go fixture builds the root server. Run it separately from other root builds.

For [monitoring](../test/model_check/monitoring/modeling-brief.md), run
`python3 -B test/run_monitor_model.py --output /tmp/nrc-monitoring` with the same
prerequisites plus a C compiler and SQLite development headers. Use a fresh
directory. The runner tests lease expiry and overflow in SQLite, races evaluator
sockets and kills disposable servers at commit boundaries. It sends no HTTP webhooks.

For [group commit](../test/model_check/group_commit/modeling-brief.md), run
`python3 -B test/run_executor_model.py --model group_commit --output /tmp/nrc-group-check`.
This records which rows the writer sees before and after each savepoint, then
checks delivery against an independent connection. See the [seven scenarios](../test/model_check/group_commit/harness/trace-coverage.md).

For [concurrent groups](../test/model_check/concurrent_groups/modeling-brief.md), run
`python3 -B test/run_executor_model.py --model concurrent_groups --output /tmp/nrc-concurrent-check`.
Four ordering keys share a worker port. The [trace checks](../test/model_check/concurrent_groups/harness/trace-coverage.md)
cover a blocked writer, a mixed group, an independent read during streaming and
a deferred constraint that rolls back a group with a prepared spool.

For [admission and backpressure](../test/model_check/admission/modeling-brief.md), run
`python3 -B test/run_executor_model.py --model admission --output /tmp/nrc-admission-check`.
The [six traces](../test/model_check/admission/harness/trace-coverage.md) compare
rejection reasons and outstanding charges with the model, then check which
writes reached SQLite. The model varies when the worker returns held results.

For [multi-worker fairness](../test/model_check/fairness/modeling-brief.md), run
`python3 -B test/run_executor_model.py --model fairness --output /tmp/nrc-fairness-check`.
The [four baseline traces](../test/model_check/fairness/harness/trace-coverage.md)
swap the busy port. Four more use concurrent producers. In the ninth trace,
two workers drain and replenish their own ports. Both must get repeated turns
against a waiting peer on each lane. Four more traces keep all four queues
busy during six sweeps: balanced load, asymmetric load, full worker ports
with retries and shutdown with outstanding requests. TLC checks progress
under repeated refills. The bound counts competing dispatches, not elapsed time.

For [stream returns](../test/model_check/stream_return/modeling-brief.md), run
`python3 -B test/run_executor_model.py --model stream_return --output /tmp/nrc-stream-return`.
This builds the root test package and requires Linux io_uring. Run it separately
from other root builds. The [six traces](../test/model_check/stream_return/harness/trace-coverage.md)
follow worker callbacks through disconnect, shutdown, spool cleanup and join.
At disconnect the fixture checks the queued WebSocket frames byte for byte.
Swapping the recipients can preserve both queue lengths but changes their payloads.

For [eventfd rearming](../test/model_check/wakeup/modeling-brief.md), run
`python3 -B test/run_executor_model.py --model wakeup --output /tmp/nrc-wakeup`.
The [eight traces](../test/model_check/wakeup/harness/trace-coverage.md) distinguish
a delayed write from a lost wake, check the merge list after a partial receive
and follow the writer's final queue check before shutdown.

For [repeated rearming under load](../test/model_check/rearm/modeling-brief.md), run
`python3 -B test/run_executor_model.py --model rearm --output /tmp/nrc-rearm`.
The [two Linux traces](../test/model_check/rearm/harness/trace-coverage.md) refill
each lane after delivery. TLC checks progress with indefinite refills and
checks the last drain separately after refills stop.

For the [production worker budget](../test/model_check/budget/modeling-brief.md), run
`python3 -B test/run_executor_model.py --model budget --output /tmp/nrc-budget`.
Run this Linux io_uring fixture separately from other root builds. The
[four traces](../test/model_check/budget/harness/trace-coverage.md) saturate
admission, then cross the 64-callback boundary by submitting replacements.

For the [worker event loop](../test/model_check/event_loop/modeling-brief.md), run
`python3 -B test/run_executor_model.py --model event_loop --output /tmp/nrc-loop`.
Run this Linux io_uring fixture separately from other root builds. The
[five traces](../test/model_check/event_loop/harness/trace-coverage.md) cover
both SQLite drains, simultaneous ring and eventfd readiness, and a full
socket callback wave that returns without polling.

For [sustained socket load](../test/model_check/starvation/modeling-brief.md), run
`python3 -B test/run_executor_model.py --model starvation --output /tmp/nrc-starvation`.
Run this Linux root fixture separately. It tracks individual sends through
16 full ticks, then checks [recurring service](../test/model_check/starvation/spec/bug-report.md)
in a cyclic model that never stops adding socket work.

For [competing receives and sends](../test/model_check/duplex/modeling-brief.md), run
`python3 -B test/run_executor_model.py --model duplex --output /tmp/nrc-duplex`.
This Linux `nbio` fixture uses two provided buffers and callback limits of
1, 3 and 1,024. The [traces](../test/model_check/duplex/harness/trace-coverage.md)
follow each buffer from selection through callback return to republication.

For [receive recovery and cancellation](../test/model_check/recovery/modeling-brief.md), run
`python3 -B test/run_executor_model.py --model recovery --output /tmp/nrc-recovery`.
The Linux fixture exhausts both buffers without injecting errors. Expect
`ENOBUFS` warnings. Each [case](../test/model_check/recovery/harness/trace-coverage.md)
ends with another successful receive on the same stream.

For [connection close and FD reuse](../test/model_check/close_reuse/modeling-brief.md), run
`python3 -B test/run_executor_model.py --model close_reuse --output /tmp/nrc-close-reuse`.
Run this Linux root fixture separately. The [four traces](../test/model_check/close_reuse/harness/trace-coverage.md)
distinguish kernel close from the NRC close callback and check traffic in
both directions after the descriptor number changes hands.

## Connection lifetime and SQLite model checks

The regular simulation suite runs the Odin scenarios without Java. To check all three
TLA+ models and replay the simulator's observations, run from the repository root:

```bash
python3 -B test/run_model_check.py
python3 -B test/run_model_check.py --mutations
```

The second command includes the first. Add `--model lifecycle`, `--model sqlite_streams`
or `--model sqlite_completion` to select one. Both use a disposable snapshot of Git-visible files.
Pass `--output` with a new directory to keep the source patch, simulation logs, NDJSON traces,
TLC logs and `summary.json` there. The default is under `.amp/in/artifacts/`.
The first run needs network access, Python 3.10+, curl and sha256sum in addition to the Odin test tools.
`test/fetch_specular_lite.sh` pins the [Specular Lite runner](https://github.com/specular-org/Specular/tree/8305ecac6dad3ca1ee6667de3d86057898b316d2/skills/specular-lite)
and TLC by checksum. Lite uses Java 21+ or fetches a private JRE in its cache. Set
`SPECULAR_LITE_CACHE` to an absolute directory to isolate the downloads. Each TLC process uses
one worker and a 256 MiB heap. No agent account or global installation is required.

### Close waits for pending sends and receives

The [lifecycle model](../test/model_check/lifecycle/Lifecycle.tla) starts with a queued send
and receive. `test_model_close_barrier` retires them in both orders after physical close begins.
It repeats each order after partial progress, with success or an error on the final send.
The socket mapping must disappear at close initiation. The handle stays live until the close
callback retires its last pin. A replacement then reuses the socket. The `early` mutation
submits close with one operation still outstanding. This model excludes graceful timers and
the synchronous setup inside `connection_close`.

### SQLite streams share the worker but preserve per-connection order

The [stream model](../test/model_check/sqlite_streams/Streams.tla) starts with a query and
an ordered read on A. After two chunks, B submits an independent query. Each query uses
the test spool handler's 200 frames (six chunks of 32 and a tail of eight). TLC explores
chunk orderings across clients and cancellation at any A chunk. `test_model_sqlite_streams`
records actual executor order with no cancellation and with cancellation at the first or
second chunk. A cancellation discards the suffix while preserving B's output. The ordered
read waits for A's terminal chunk. The `suffix` mutation changes the simulator's discard
path, not the SQLite executor. The clients receive disjoint ID ranges (1–200 and 1001–1200).
The test checks overlapping admissions and delivery order, without imposing a fairness bound
on how soon B must progress. The traces sample the modeled orders, not all of them.

### SQLite completions follow the submitting generation

The [completion model](../test/model_check/sqlite_completion/Completion.tla) follows one writer,
its replacement on the same socket and a subscribed peer.
The original request (703) creates a task or tries to delete a missing task. The replacement
always creates one (901). Capture and delivery of the first result can each occur before EOF,
during close or after reuse. Capture must precede delivery. This gives six orders per outcome.

| Model action | Observable boundary in the simulation |
| --- | --- |
| `Create`, `DeleteMissing` | The protocol handler submits the original command. |
| `Commit`, `Reject`, `CommitNew` | The simulator captures an executor result. The test reads tasks and history through a separate SQLite connection. |
| `EOF` | The worker processes an empty receive in a callback wave. |
| `ReuseAndCreate` | Close completes, the old handle no longer resolves and the replacement submits its request. |
| `DeliverOld`, `DeliverNew` | The worker consumes one completion and the simulator drains outgoing frames. |

`Trace.tla` compares each action, pending count, worker credits, outstanding byte charge
(zero or nonzero), frame counts and callback entries per request. The Odin test checks the decoded correlations, task IDs
and final quiescence. A trace must reach `Done` and consume every line. A deadlock in this
check means the next observation or end of input did not match the model.

`--mutations` replaces generation lookup with socket lookup, drops a disconnected writer's
commit notification, duplicates a callback or skips a disconnected rejection, each in a separate build.
The skipped callback changes neither frame counts nor credits. For each fault
the run requires the named invariant to fail, the corresponding Odin assertion to fail,
the recorded observations to match TLC's counterexample through the failing step, and the
original model to reject that trace. A build failure or crash does not count as detection.

The model orders worker observations, not physical SQLite commit times. It combines close
completion, reuse and resubmission into one action and drains sends at each delivery. It does
not cover streaming results, storage failures, process crashes or arbitrary client counts.

## Browser coverage

`test/run_all_tests.sh` checks [the browser inventory](../test/browser-tests.txt) before
the Odin build. It fails if a tracked or non-ignored untracked `*.e2e.mjs` has no entry,
appears twice, or names an unknown group. Deleted scripts must also leave the inventory.

After `npm ci --prefix client` and `npm run build --prefix client`, run
`python3 -B test/run_browser_tests.py` to repeat just the local scripts. The runner
executes each group in file order and stops at the first failure.

| Group | How the script runs |
| --- | --- |
| `regular` | Node starts the script with its own mocks or server. |
| `static` | Chromium loads the source client from a loopback HTTP server. |
| `fixture` | The scripts share a disposable Odin server and JWT proxy. Use a distinct workspace per test. |
| `extended` | A Go acceptance test owns the stack. The entry names the test and its opt-in variables. |
| `external` | The entry describes the additional infrastructure, such as Nginx for Lighthouse. |

The last two groups require a reason after `#` and run separately. Chronicle acceptance
and the fixed-budget Tear smoke test have their own commands in the full matrix.

## Verification record — 2026-09-10

The verification work completed against committed
[`cd07c8f`](https://github.com/HeavyHorst/nrc/commit/cd07c8f40128870fdc62afce59e389263fd00e41)
in a Linux x64 Amp orb. Both commands below exited successfully. This is a historical
result for that commit, not a claim that later changes have been verified. GitHub Actions
credits were exhausted, so verification ran locally rather than through hosted CI.

```bash
PYTHONDONTWRITEBYTECODE=1 python3 test/run_mutation_audit.py \
  --output .amp/in/artifacts/final-six-mutant-audit
./test/run_all_tests.sh
```

| Check | Observed result |
|---|---|
| Mutation audit | Clean six-test baseline passed; all six mutants produced the required semantic failures |
| Root Odin suites | 480 normal and 554 simulation tests passed |
| Odin subpackages | WebSocket, protocol, persistence (normal and simulation), btree, byte pool, ULID, nbio, and Hegel suites passed |
| Python runner unit tests | 14 passed |
| Go suites | Protocol and full real-process server E2E passed |
| Client unit tests | 121 passed; zero skipped |
| Browser E2E | Command palette, virtual lists, and mobile shell passed |

The full matrix ended with `All test suites passed.` No new failures required code
changes, and the checkout remained clean after temporary mutation worktrees were removed.
The audit used strict memory checks and Hegel generation seed 12345. The full matrix used
the script's defaults; it was not an additional `go test -race` campaign.

Raw evidence from this run is retained in the originating orb under
`.amp/in/artifacts/final-six-mutant-audit/` and
`.amp/in/artifacts/final-local-test-matrix/run.log`. These ignored artifacts are not part
of a repository clone; this record preserves the result, and the commands reproduce the
checks. Choose a new output directory when rerunning the audit.

This establishes sensitivity to six selected injected faults, not an exhaustive mutation
score or formal proof. Real-process `SIGKILL` checks do not model loss of kernel-cached
writes; deterministic storage simulation covers that separate failure model. Use focused
tests during development, the full matrix for cross-boundary changes, and the existing
multi-seed Hegel and real-process fault campaigns before releases or after changes to
persistence, connection lifetime, or authorization. No new recurring job was enabled by
this verification work.

## Local fast

Use `./test/run_odin_tests.sh` for focused tests while iterating. It fetches and
verifies libhegel automatically. For the direct Odin commands below, first run
`HEGEL_LIBHEGEL_PATH="$(./test/fetch_libhegel.sh)" && export HEGEL_LIBHEGEL_PATH`
successfully from the repository root.

```bash
odin build .
odin build . -define:NRC_SIMULATION=true
odin test . -o:speed -define:NRC_SIMULATION=true -define:HEGEL_REQUIRED=true -define:ODIN_TEST_LOG_LEVEL=error \
  -define:ODIN_TEST_NAMES=main.test_hegel_sqlite_histories_match_model,main.test_hegel_retained_expiry_cancel_rollover_crash_histories,main.test_hegel_global_event_interleaving_campaign,main.test_hegel_simulation_generated_message_fanout_matches_model,main.test_hegel_simulation_delayed_send_completion_lifetime_choices,main.test_hegel_generated_jwt_tokens_preserve_validation_contract,
```

`ODIN_TEST_NAMES` accepts a comma-separated list of fully qualified tests. A trailing comma is supported and makes copied failure commands easy to reuse.

## AddressSanitizer detector and real I/O checks

On 64-bit Linux with an ASan-capable Odin/linker toolchain and usable io_uring:

```bash
./test/run_asan_checks.sh
```

This opt-in check first runs a valid allocation/resize/release control, then
requires five deliberately invalid accesses to fail with ASan `use-after-poison`
and exit code 86: `byte_pool` use-after-free and one-byte overflow with another
buffer still live, TLSF accesses past a shrunk allocation (both resize modes),
and access after Free_All. A crash, compiler error or missing diagnostic is a
failure, not evidence that the detector works. It then runs the TLSF contract
tests and five existing Linux connection-close-barrier tests with ASan and fatal
Odin memory checks. The lifecycle tests use one thread and exercise deferred
send, writev and shutdown, partial sends/writes, terminal callbacks and FD reuse
over real loopback sockets and io_uring. Compiler and tests run sequentially.

The same check runs the full `workspace_db` package and six worker tests for
request ownership, disconnects, shutdown, spool failures and allocation errors.
The simulation build adds three fixed SQLite completion tests and five Hegel
campaigns (seed 12345, multiplier 1). ASan instruments the Odin
code around SQLite, not the system SQLite library.

The runner repeats this with `TLSF_ASAN_QUARANTINE=false` and `true`. An extra
stale-pointer probe deliberately reallocates the same payload size after free:
the no-quarantine control must reuse the address and exit normally, while the
quarantine variant must retain the old poisoned block and fail in ASan. Allocator
tests also exercise FIFO eviction at the entry/byte limits, reset and allocation
pressure. Neither variant replaces the other.

Both smoke variants enable `TLSF_CHECK_INVARIANTS=true`: physical blocks,
neighbor links, coalescing, free lists, size classes, bitmaps and quarantine
accounting are checked after allocator operations. Eight deliberate metadata
corruptions must produce their exact invariant assertions. Double-free and
resize of quarantined storage must also be refused. These assertion probes have
a ten-second timeout; a hang or unrelated crash is a failure.

All tests retain the real TLSF: ASan builds poison free pool storage, headers and
rounding slack, unpoison requested payloads, and revoke access on free/shrink.
The hooks are compile-time conditional; normal builds retain the original
allocation path, layout and returned capacity. ASan builds return the requested
length rather than rounded capacity. See `vendor/tlsf/README.md`.

This is not complete memory-safety coverage: TLSF metadata helpers intentionally
bypass ASan, and other suballocators need their own instrumentation. `byte_pool`
headers/alignment padding remain inside a live TLSF allocation, so payload
underruns into that storage are not covered. ASan does not instrument kernel
io_uring accesses or detect stale handles after valid memory reuse. LeakSanitizer
only sees whole backing pools, not leaked TLSF blocks. Lifecycle assertions,
generation checks, ownership counters and normal allocator tests remain necessary.

The runner fixes ASan options (including leak detection) rather than inheriting
options that can suppress errors. It prints unexpected failure diagnostics and
removes temporary binaries/logs on exit. It is separate from the default matrix
because it requires sanitizer runtime support in addition to the usual tools.

For the complete root suites, keep the normal runs and additionally run ASan
with fatal allocator tracking (sequentially, never both root builds at once):

```bash
./test/run_odin_tests.sh . -sanitize:address -o:speed -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
./test/run_odin_tests.sh . -sanitize:address -o:speed -define:NRC_SIMULATION=true -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
```

Repeat both commands with `-define:TLSF_ASAN_QUARANTINE=true` for delayed reuse.
This opt-in mode is bounded to 128 blocks / 1 MiB per heap and releases oldest
blocks early under pressure; it cannot guarantee detection after eventual reuse.
Enabling it without ASan is a compile error. Ordinary builds retain the same
allocator size and allocation path.

For targeted structure validation without ASan:

```bash
./test/run_odin_tests.sh vendor/tlsf/ -define:TLSF_CHECK_INVARIANTS=true -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
```

The structure checker is opt-in and requires assertions enabled. Its per-operation
heap walks and independently allocated scratch map are intentionally expensive;
do not enable it for production or throughput measurements.

## Protocol fuzzing (coverage-guided)

`test/run_protocol_fuzz.sh` builds a libFuzzer + AddressSanitizer binary whose
target is the protocol request and response parsers, then runs a bounded
campaign. It complements the Hegel properties: Hegel checks named invariants on
generated messages, libFuzzer explores byte-level mutations of real client and
server messages.

Prerequisites are Odin plus clang 19 or newer with its sanitizer runtimes and
the matching `llvm-link` (Debian/Ubuntu: `clang-19 libclang-rt-19-dev llvm-19`).
Override the compiler with `CLANG=...`; `ODIN_BIN` selects Odin. The version
floor is set by the IR, not by taste: Odin emits `#dbg_declare` debug records,
which LLVM only accepts from version 19 on, and clang 15 and 16 reject the
module with `expected instruction opcode`. Opaque pointers alone would only
need version 15.

```bash
# Build only.
./test/run_protocol_fuzz.sh --build

# Bounded campaign: 60 seconds by default, or an exact run count.
./test/run_protocol_fuzz.sh --seconds 60
./test/run_protocol_fuzz.sh --runs 1000000

# Regenerate the committed seed corpus after a wire-format change.
./test/run_protocol_fuzz.sh --seeds

# Fail if the committed corpus no longer matches the serializers.
./test/run_protocol_fuzz.sh --check-seeds

# Re-run a crash artifact; the campaign prints this command on failure.
./test/run_protocol_fuzz.sh --replay test/protocol_fuzz/artifacts/crash-<hash>
```

The target covers every client-to-server opcode in `Opcode`: all task, asset,
edge, graph, ticket, direct-message, legacy-chat, retained-message and history
requests, and `C_ApplyTransaction` with its eight operation types. It also covers
every server-to-client response that has an Odin parser: handshake, chat,
presence, stats, auth, direct messages, retained-chat pages, tasks, slices,
assets, note lists, edges, and the graph result messages. Each one is parsed
through the same function its caller dispatches to. A unit test in the package
walks `Opcode` and fails if any `C_*` or parseable `S_*` member has no dispatch
case, so adding an opcode cannot silently shrink what the campaign reaches. The
handful of responses that only the Go CLI and the JS client decode are listed
explicitly as a manual inventory; adding an Odin parser requires removing the
opcode from that list and adding a dispatch case. The guard verifies the
target's dispatch, not whether a parser exists in the protocol package. The
target starts no workers, sockets or files.

It dispatches on the real two-byte opcode, caps inputs at 128 KiB, runs with a
nil logger, and asserts that every returned byte field borrows from the input
slice instead of fabricated memory. Request parsers run with a nil allocator;
response parsers that build lists get a per-input arena that is destroyed before
the next input. A returned error is a normal result; only an assertion, a
sanitizer finding, or a crash fails the run.

`test/protocol_fuzz/corpus/` holds the committed seed set, one seed per opcode
and direction. Every seed is produced by a serializer or `write_*` helper in the
protocol package — the client serializers for requests, the operation-body
serializers for transactions, and the server serializers for responses — and the
generator re-parses each one before writing it, so a serializer/parser drift
fails regeneration instead of silently shrinking coverage. Adding a request or
response format therefore means adding its serializer next to the others rather
than encoding bytes in the fuzz tooling. `--check-seeds` rebuilds the corpus in
a scratch directory and diffs it against the committed one; the full matrix runs
that check, so a wire change cannot leave the corpus stale. Campaigns grow a
working copy under `test/protocol_fuzz/.build/corpus`; both that directory and
the crash artifacts are ignored by Git.

The build has two non-obvious constraints. The first is the clang floor above.
The second is that the linked module must be compiled to an object without
`-fsanitize=address`. Clang adds no AddressSanitizer checks when it compiles
this IR (a one-line C function emitted to IR and recompiled the same way also
gets none), so Odin's `-sanitize:address` is what actually instruments the
parsers and clang contributes only the sanitizer-coverage pass. Enabling
`-fsanitize=address` on the IR as well produced a binary that
segmentation-faults during Odin runtime startup in `os.get_args`, so the runner
leaves it off. The
per-package modules are merged with `llvm-link` into one unit before compiling;
separate per-package objects also link on this toolchain, so merging is a
simplification rather than a requirement. Odin's generated `main` is kept as the
program entry so the same binary also runs as a plain Odin program for
`--seeds`, and it hands control to `LLVMFuzzerRunDriver` from
`libclang_rt.fuzzer_no_main`. Keeping it is a convenience, not a requirement:
the same target linked under libFuzzer's own `main`, without Odin's entry point
and therefore without `__$startup_runtime`, executed the whole corpus at
identical coverage.

The wiring is verified by a negative control: an injected one-byte heap
over-read in a parser is reported as
`AddressSanitizer: heap-buffer-overflow` at that file and line, written as a
`crash-*` artifact, and reproduced by `--replay`, both with exit status 134.

Coverage figures come from 30- to 40-second campaigns on one x64 machine with
`-max_len=8192`. They are indicative rather than stable, because the budget is
wall-clock time rather than a run count. The committed seeds cover 1,412
instrumented edges on load and a campaign reaches roughly 3,300 at about 65,000
executions per second. The response direction costs roughly half the throughput
of the request-only target because the allocating parsers get a fresh arena per
input. The corpus buys a large head start, not reachability: the mutator and its
auto-dictionary still find most of the same counters on their own within the same
budget.

This is not a substitute for the rest of the matrix. The target stops at the
parsers: it covers no handler state, persistence, or serialization, and it finds
memory errors reachable from a single message payload rather than logic errors
that need workspace state. ASan still cannot see TLSF metadata helpers, which
intentionally bypass it.

## Go client decoder fuzzing

The regular matrix runs Go Hegel after the Go protocol suite. To reproduce that
stage from the repository root with fresh response fixtures:

```sh
(
  set -e
  export NRC_WIRE_DIR="$(mktemp -d)"
  trap 'rm -rf "$NRC_WIRE_DIR"' EXIT
  ./test/run_odin_tests.sh . -define:ODIN_TEST_NAMES=main.test_client_wire_contracts
  env -u HEGEL_LIBHEGEL_PATH go -C test/hegel_go test -count=1 ./...
)
```

The Hegel role comparison covers every active Odin opcode. `TestRequestRoleParity`
checks a representative generated model against Go's encoder and each available
browser encoder, then sends the frames and malformed variants to Odin's parser.
`TestResponseOpcodeParity` varies one field per response in an Odin seed or fresh
server fixture, checks its value at every available decoder, and tests malformed
frames. These properties do not cover every optional field or handler. Unsupported
roles are distinct from malformed input. Review `get` requests have two accepted
JSON representations because Go writes defaults that JS omits.

`TestListIncidentsParity` checks complete request frames, including their opcode.
Go and JS must match the model's 24 bytes, and Odin must read back its exact
correlation, signed timestamp, unsigned incident ID, limit and priority. Bad
limits, priorities and cursor pairs must fail. `TestTaskListPageParity` compares
decoded response fields across all three languages, preserving 64-bit values.
These tests require Odin and Node as well as Go. Other request properties compare
encoder output with independently constructed wire fields. Response properties check public
values, including nested rows, cursors and correlation IDs, for sessions, messages, tasks,
assets, notes, edges, graph queries and customer projects. They also test malformed payloads.
Only the test module depends on the Go Hegel binding and its bundled native library.

Odin's corpus gate requires an accepted frame for every declared request opcode and every
response with an Odin parser. `RESPONSE_OPCODES_WITHOUT_ODIN_PARSER` lists the exceptions;
the regular matrix checks those at their client decoders. The normal and simulation root suites
write fresh NRC frames using production serializers or SQLite handlers. The matrix requires
byte-identical frames except for monitor status, which samples the wall clock, then decodes each build independently. The inventory requires a passing
Go field check for each exception and a separate receipt for each JS wire test. Node loads the browser decoder
directly; these checks do not require a browser or a live WebSocket connection. One fixture per
opcode tests a representative wire shape, not every optional field or error boundary.

In the opposite direction, `test/wire/requests.cjs` writes complete frames from the JS encoders
for task assignees, technical history, filtered monitor status, open incidents and incident history. The Odin inventory
suite parses them and checks the scope, IDs, limits, cursors and correlations.

`protocol-go/fuzz_test.go` routes a server-to-client frame through the same
decoders the CLI uses. It seeds from the Odin response corpus under
`test/protocol_fuzz/corpus/`, so both implementations see the exact bytes the
server serializers produce. Go must accept each baseline response. For mutated inputs a decoder error is a normal result; a panic, OOM or
timeout fails the run. Unknown opcodes return a decoder error.

```bash
cd protocol-go
# Seeds only; this is what the full matrix runs.
go test ./...

# Bounded campaign.
go test -run '^$' -fuzz '^FuzzDecodeServerFrame$' -fuzztime 60s .
```

The first campaign found two decoder bugs, both fixed with regression tests:
`S_AllEdgeList` trusted a four-byte edge count before allocating, so a 16-byte
frame could exhaust memory; and the graph query, shortest-path and
common-neighbors decoders read the edge count without checking that the node
list had left two bytes for it. Failing fuzz inputs are kept under
`protocol-go/testdata/fuzz/FuzzDecodeServerFrame/` and therefore run as ordinary
cases in every `go test`.

A follow-up review hardened the remaining count-derived allocations: every
decoder preallocates at most `recordCapacity` (256) records and grows the slice
as records are actually parsed, so a claimed count cannot allocate the full
slice before the first truncation error. Edges now go through
`parseEdgeStrict`, which rejects a creator length that runs past the frame
instead of letting missing creator bytes be read as the trailing correlation ID.
`TestRecordCapacityCapsCountDerivedSlices`,
`TestDecodeAllEdgeListRejectsTruncatedCreator` and
`TestDecodeEdgeCreatedRejectsTruncatedCreator` cover those contracts. The
`S_AllEdgeList` count is kept unsigned until the capacity check, so
`0xffffffff` is rejected on 32-bit builds instead of becoming `-1` and panicking
in `make`; `GOARCH=386 go test ./...` is part of the verification.

Zstd asset payloads are bounded before decompression: `DecodeAssetPayload`
rejects a `payload_raw_len` above `MaxPayloadLength` and a compressed payload
above the same limit, then caps `DecodeAll` at the declared raw length through
the destination capacity and `WithDecodeAllCapLimit`. The decoder memory limit
is 8 MiB, not `MaxPayloadLength`: zstd clamps the allowed frame window to that
limit, and a valid non-single-segment frame for 65535 bytes uses a 65536-byte
window. A small compressed frame therefore cannot expand into a multi-megabyte
allocation before the length check, while valid frames with a larger window are
still accepted. `TestDecodeAssetPayloadBoundsZstdExpansion` uses a 4096-byte
expansion so it isolates the capacity cap from the global memory limit;
`TestDecodeAssetPayloadAcceptsZstdAtLimit` and
`TestDecodeAssetPayloadAcceptsNonSingleSegmentWindow` cover the valid
65535-byte boundary in both frame layouts.

## JS client decoder fuzzing

`protocol-js/protocol.js` holds the shared record decoders and `protocol-js/frames.js`
holds the shared whole-frame decoders. Both are ordinary browser scripts; the
client loads them before the handlers, and the handlers in `app.js`, `tasks.js`,
`assets.js`, `edges.js`, `calendar.js`, `history.js`, `overview.js`, `slices.js`,
`task-query.js` and `transactions.js` call them. `client/fuzz/protocol.fuzz.cjs`
drives the same `decodeServerFrame` dispatcher, so a campaign exercises the
production frame path rather than a parallel copy.

`decodeServerFrame` covers every server-to-client response opcode the client
handles: 53 opcodes from `S_ServerReady` (100) through `S_CalendarPeople` (173).
`S_StatsResponse` (110) is deliberately excluded because the browser client
ignores it; `S_AuthResponse` (111) is not in the client opcode table. Other
opcodes return `null`.

The committed corpus under `test/protocol_fuzz/corpus/` is reused directly,
together with JS-only seeds under `client/fuzz/corpus/`:
`client/fuzz/seed-corpus.cjs` copies every supported server frame and fails if a
committed seed stops decoding or an opcode has no seed. Campaigns grow
`client/fuzz/.build/corpus`; rerunning `--seeds` overwrites only the named
seeds, so inputs discovered by earlier campaigns survive. The normal test
tier replays every supported seed, every truncation and one trailing-byte
mutation through `node --test client/protocol-fuzz.test.mjs`; it also checks the
opcode-to-kind table. The coverage-guided campaign is opt-in because it installs
Jazzer.js and its native addon.

```bash
# Seed replay; this is what node --test client/*.test.mjs runs.
node --test client/protocol-fuzz.test.mjs

# Bounded campaign (installs client/fuzz dependencies on first use).
./test/run_js_protocol_fuzz.sh --seconds 60
./test/run_js_protocol_fuzz.sh --runs 1000000

# Rebuild the working corpus only.
./test/run_js_protocol_fuzz.sh --seeds

# Re-run one artifact.
./test/run_js_protocol_fuzz.sh --replay client/fuzz/artifacts/crash-<hash>
```

A `ProtocolError` is a normal result for malformed input; a hang, OOM, or any
other exception fails the run. JS has no AddressSanitizer, so the campaign
looks for unbounded work and state-independent decoder faults rather than
memory errors. Jazzer's prototype-pollution and path-traversal detectors are
also active.

`@jazzer.js/core` is pinned to 2.1.0 because the 4.0.0 prebuilt addon requires
glibc 2.38 and Debian 12 ships 2.36. Bump the pin on a newer runner image.

## Full local

Run both production and deterministic-simulation root suites before merging changes that cross handlers, persistence, protocol, connection lifetime, or worker boundaries:

```bash
odin test . -o:speed -define:HEGEL_REQUIRED=true -define:ODIN_TEST_LOG_LEVEL=error
odin test . -o:speed -define:NRC_SIMULATION=true -define:HEGEL_REQUIRED=true -define:ODIN_TEST_LOG_LEVEL=error
```

Package checks can be run independently:

```bash
odin test websocket/ -o:speed -define:HEGEL_REQUIRED=true -define:ODIN_TEST_LOG_LEVEL=error
odin test protocol/ -o:speed -define:HEGEL_REQUIRED=true -define:ODIN_TEST_LOG_LEVEL=error
odin test persistence/ -o:speed -define:ODIN_TEST_LOG_LEVEL=error
odin test persistence/ -o:speed -define:NRC_SIMULATION=true -define:ODIN_TEST_LOG_LEVEL=error
odin test btree/ -o:speed -define:HEGEL_REQUIRED=true -define:ODIN_TEST_LOG_LEVEL=error
odin test byte_pool/ -o:speed -define:HEGEL_REQUIRED=true -define:ODIN_TEST_LOG_LEVEL=error
odin test clock/ -o:speed -define:ODIN_TEST_LOG_LEVEL=error
odin test nbio/ -o:speed -define:ODIN_TEST_LOG_LEVEL=error
odin test hegel/ -o:speed -define:HEGEL_REQUIRED=true -define:ODIN_TEST_LOG_LEVEL=error
```

## Hegel availability and diagnostics

Hegel properties use `libhegel` 0.47.1; no library binary ships in the current
source tree. The test wrapper, seed campaign and mutation runner fetch the pinned
Linux amd64 release into `.hegel/libhegel-0.47.1/` and verify its SHA256. A valid
cache works offline. Failed downloads and corrupt cache files stop the runner;
remove a corrupt cached file to download it again.

`./test/run_odin_tests.sh` sets `HEGEL_REQUIRED=true` unless a caller explicitly
supplies that define. Direct Odin commands should set it too, so a missing,
unloadable or incorrectly versioned library fails rather than skipping properties.
The wrapper accepts `HEGEL_LIBHEGEL_PATH` for a trusted local 0.47.1 library on
other platforms or offline installations. Campaign and mutation runners always
use the pinned Linux download, not a caller override.

The reproduction database remains separate under `.hegel/examples/0.47.1/`;
native reproduction blobs are only compatible with the library version that
created them. Server builds and starts do not fetch or load Hegel.

Set `HEGEL_DIAGNOSTICS=1` to print property progress, executed/interesting counts, and timing. Property failures print a focused `ODIN_TEST_NAMES` command; generated model failures may also print a literal replay fixture.

## Local multi-seed Hegel campaign

No GitHub Actions quota is required. Run from any directory with Python 3, GNU `timeout`,
and Odin installed (`ODIN_BIN` can select the compiler):

```bash
python3 test/run_hegel_campaign.py --seconds 900 --seed 2026090902
# Reproduce one generation seed with the same source/compiler:
python3 test/run_hegel_campaign.py --seed 2026090902 --runs 1 --seconds 190
```

The runner builds one optimized simulation executable, waits for the compiler to exit, then
runs the SQLite model, retained-storage and connection-lifecycle properties listed in its `TESTS` array in sequential
processes. Each process uses a distinct nonzero `HEGEL_SEED`, a fresh example database, one
test thread, multiplier 1, and fatal memory checks. Odin's test-order seed stays fixed; it
does **not** control Hegel generation. Diagnostics require exactly one start with
the requested seed and one successful finish with a positive executed-case count
for every selected property. Native errors, interesting cases and duplicate or
missing finishes fail coverage even if the test process exits zero. This proves
execution, not that a property body contains meaningful assertions.

Five properties schedule real SQLite results in simulated workers. Each case
starts a fresh executor with temporary databases. Hegel shrinks the delivery choices. Host
thread timing and SQLite disk recovery remain outside the simulation.

- `test_hegel_sqlite_commit_interleavings` (32 cases per seed) places EOF and
  socket reuse between completions for one to four task creates. The same user
  reconnects and creates another task. The subscriber must see every task once
  in ID order. Only the originating connection may receive a correlated reply.
- `test_hegel_sqlite_multi_worker_interleavings` (32 cases per seed) merges two
  workers' completion queues in FIFO order per worker. One worker can make
  progress while the other holds a result. Six clients in three workspaces
  check who receives each reply and broadcast after socket reuse or a failed
  insert. Both workers shut down with two reads pending each. The test checks
  that callbacks finish without recipients and both ports return all credits.
- `test_hegel_sqlite_post_commit_faults` (32 cases per seed) truncates a spool
  or fails an allocation for a reply, event, shared buffer or recipient list.
  Hegel varies the chunk, subscriber count and whether the requester can queue
  a close frame. Clients must see an ordered prefix and no broken suffix.
  A failed write delivery closes the workspace's connections with code 1011;
  a failed read closes only the requester. If the close queue is full, the
  requester disconnects immediately. A separate SQLite connection checks that
  the committed task survived and that the read-only control wrote nothing.
- `test_hegel_sqlite_authorization_interleavings` (16 cases per seed) holds
  three Portal or Chronicle replies. Each case changes one permission, identity
  or connection attribute at a time, then tries a generated combination and an
  unchanged control. Hegel chooses when to revoke and restore access. Only the
  original connection with matching rights may receive a reply. The test checks
  both the callback recipient and the frames delivered, then checks that the
  worker returned all credits. DM history uses a separate file-read path:
  `test_retained_dm_committed_membership_and_leave_during_history` covers leaving
  and rejoining before or after the pending read completes.
- `test_hegel_sqlite_stream_interleavings` (40 cases per seed) schedules a
  200-frame spool fixture ahead of a read. It checks frame order and credit
  release at each chunk. Cancellation suppresses the remaining frames but lets
  the read finish. Revoking authentication removes the read recipient. A
  simulated crash suppresses both the stream suffix and the read callback.

The SQLite model property generates 40 histories per seed, each with 16 transactions
of three mutations across two workspaces, four tasks, two Notes, one File,
one Ticket and two Slices per workspace.
It compares canonical tasks/assets and memberships, Slice counters/extrema/order keys,
project references and workspace coverage against an independent value-array model.
Generated mutations include task updates/deletion, membership toggles in both
directions, member-asset updates/deletion/recreation, and Slice deletion/recreation
with dangling edges. Member types remain fixed. Note project changes share
reference counts with Tasks and other Notes; File/Ticket previews must not
contribute projects. Asset movement timestamps can displace Task timestamps,
but assets must not change work counts, task coverage or oldest-task age. Slice creation
times vary on creation, recreation and low-level timestamp corrections; both the Slice and its
members can determine the ordering key. Project checks compare the exact row
set and positive reference counts, rejecting zero-ref and empty-project rows.
Every history includes full rollback, savepoint rollback, commit and database close/reopen.
Status Note, empty projects, overlapping memberships and zero/negative timestamps
exercise exclusion and extrema rules. Each case uses a fresh temporary SQLite file.
This checks storage/projection semantics, not WebSocket authorization, executor
scheduling, process crashes or power-loss recovery. Retained-message simulations
remain separate; the removed workspace-WAL replay properties are not selected.
The Python runner tests check that every selected name still exists in the root
suite. A focused negative-control test injects incorrect project rows and order
keys into disposable data and verifies that the model checker rejects them.
A mixed-member regression checks project changes, deletion of movement winners,
resurrection and membership removal across rollback and reopen. Its negative
controls swap member-category counts and introduce false project references.

The command property adds 40 histories per seed through `C_ApplyTransaction`.
Each history has eight create/reject/patch/delete cycles with two Tasks, a child
Note and an edge. It generates workspace, priority, project, patch ordering and
request timestamps on both sides of the monotonic-update boundary. Every history
executes all eight transaction operation types, both explicit and cascading
deletion, and both stale-guard and late dependency rejections. An independent
value model checks result IDs/status, canonical fields, preserved patch fields,
automatic unblocking, Note projections, edge endpoints, history action counts,
system-unblock events and record/history ID floors. Rejected batches must leave
state unchanged and emit no events. Successful patches and deletions are checked
after reopening the database. These are structured generated histories, not
arbitrary permutations of all operations or fields. The property calls the
command handler inside real SQLite transactions; it does not exercise executor
scheduling, WebSocket delivery, all asset types, crash recovery or all history
body fields.

Two additional command properties enforce mandatory coverage in every history:

| Property | Mandatory cases | Checks |
| --- | --- | --- |
| `test_hegel_sqlite_command_fields` (40 histories/seed) | All ten TaskPatch fields: set, change, clear, and invalid value or numeric endpoint; every valid status and color | Independent expected values for all ten patch fields, omitted-patch-field preservation, completion metadata, IDs, monotonic timestamps, rejection and periodic reopen |
| `test_sqlite_command_asset_rotations` (all 14 starting positions per root suite) | All 14 asset types: create, preview-only/payload-only/combined patch, clearing either field, stale guard, actor restriction, invalid encoding/Plain length, delete | Result status/IDs, canonical fields, omitted-field preservation, unchanged state on rejection, asset ID floor and reopen after every patch |

The field property follows its mandatory cases with 24 generated field/value
choices against the evolving model, including stale guards. Text fields exercise
their exact length limit and limit+1. Priority accepts the full u8 range and due
time the full i64 range; their endpoints must succeed. Empty titles and invalid
status/color values must fail. Coverage bits are set only after checking command
results and persisted state; a missing bit fails the history. Compile-time guards
require updates when TaskPatch fields or AssetTypes change.
The blocker-change case switches directly from existing blocker 1 to existing
blocker 3 before clearing it; it is not a repeated assignment of the same ID.
This field model does not compare `created_by`, `order_index` or `conv_id`.

The asset property rotates type order. Agenda and RoomMapping creation must fail
inside a transaction; it then checks their normal create command, including
Agenda upsert and RoomMapping's stable ID. RoomMapping mutation must fail.
Personal Reminder and version-2 Appointment patches and deletes by another actor
must fail. Rejected deletes have explicit coverage bits and are followed by
reopen, a presence check and a successful owner delete. Required preview/body
fields cannot be cleared. These are type-level
contracts, not exhaustive JSON-metadata-field coverage. The server-generated
RoomMapping payload is not compared byte-for-byte; its canonical preview and
unique mapping key are checked instead.

All rejected commands using the shared model helper compare logical snapshots
of every application table before and after the transaction, including canonical
records, history bodies, record/history ID floors, projections and pending Slice
work. This checks unchanged state, not the correctness of every history field.
Temporary tables and SQLite's physical page/WAL layout are excluded.
The root regression `test_sqlite_command_late_asset_rejection_rolls_back` also
rejects the fourth operation for Slice, Reminder, Appointment and TicketEntry
after a valid Task create, a linked Note project change and another Note create.
It checks the full snapshot again after reopen. The identical three-operation
prefix must then commit, reuse the rolled-back IDs and produce the expected
history count and Note/Slice project changes. This deterministic regression runs
in the root suites, separately from the seeded campaign.

Together these properties cover all transaction operation kinds and patch-field
envelopes, not every possible combination. Attachments, arbitrary metadata-field
combinations, valid compressed payloads, every parent/ACL interaction and all
history body fields remain outside this command model. Existing focused tests
for those areas are not replaced by the campaign.

The default execution budget is 15 minutes, excluding compilation. Each process has a
180-second timeout; the runner avoids starting another seed when it is unlikely to finish
within the remaining budget. Timeout cleanup may take five additional seconds. Any failure
or timeout stops the campaign and returns nonzero; an interrupted run is not a passing seed.
Ctrl-C during a seed stops its process group, preserves the database and reproduction
instructions, and records an `interrupted` result before removing temporary files.

Hegel writes compiler metadata, per-seed logs and case counts alongside the shared
campaign report. Failures also retain the Hegel database and a reproduction command.
With diagnostics enabled, native failures print their
minimized reproduction blobs even when the caller suppresses its logger. A native error or
timeout may not produce a minimized example. Successful campaigns demonstrate only the
selected histories, not exhaustive correctness. These runs measure correctness, not throughput.

Test the runner itself with:
`PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s test -p test_hegel_campaign.py`.

## Campaign reports and source replay

Hegel, the Odin mutation audit and Tear build and run in disposable copies of the
Git-visible working tree. A temporary index captures staged and unstaged edits,
deletions and non-ignored new files, including binary files. The working copy wins
over an earlier staged version. Local edits after capture cannot change the copy.
Run in a clean checkout to test committed HEAD alone.

Each runner accepts `--output <new-directory>` and defaults to
`.amp/in/artifacts/<campaign>-<UTC timestamp>/`. Keep reports outside the source
tree or under an ignored directory. Review `source.patch` before sharing: it can
contain any non-ignored new file. Toolchains and ignored dependencies are not
archived. Tear records the SHA-256 of an external `--server` instead of claiming
that the source tree produced that binary.

Compare `tree` in `summary.json` across runs, not just the base `commit`.
The summary also records campaign, UTC start, duration in seconds, options, seed,
tool versions and status. To replay in a fresh checkout, set `report` to the
absolute results directory and run:

```bash
git switch --detach "$(jq -r .commit "$report/summary.json")"
if test -s "$report/source.patch"; then git apply --index "$report/source.patch"; fi
test "$(git write-tree)" = "$(jq -r .tree "$report/summary.json")"
```

Only proceed if the tree IDs match. Install the same dependencies and rerun the
recorded options with a new output directory. A clean run has an empty patch.

## Local targeted mutation audit

On 2026-12-13, all 13 baseline tests passed. The tests detected all 20 targeted
Odin faults, each with the expected failure. All 21 builds succeeded and no build
or test timed out. The audit took 45 min 50 s with Odin `dev-2026-12-nightly:709b1cf`.

The run used working tree `de4c1194b1f05a8146e7c6de5d4822c1aff830eb`, including
uncommitted changes on top of `693a7eb`. To reproduce it, [restore the campaign
source](#campaign-reports-and-source-replay) from `mutation-audit-20261213T111413Z`.

On 2026-12-11, all four simulation tests passed against unchanged Odin source at
`830f33a`. Each test then detected its corresponding fault. In the ACK case the
sender received two frames before fsync completed; the unchanged server sent none.

To repeat the audit:

```bash
python3 test/run_mutation_audit.py
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s test -p test_mutation_audit.py
```

The runner builds 13 distinct tests against the unmodified snapshot. It then
introduces each of 20 Odin faults separately and runs only the corresponding test.
The [Tear audit](#tear-mutation-audit-2026-12-12) covers five additional client faults.

| Fault | Evidence the test must observe |
|---|---|
| Retained outbox treats appended WAL records as durable | The sender receives a frame before fsync completes. |
| I/O completion looks up a socket without checking its generation | The stale context resolves to the replacement connection. |
| DM send skips the membership check | A participant receives a message from a non-member. |
| Message fanout crosses workspace boundaries | A subscriber in another workspace receives a frame for the same conversation ID. |
| SQLite skips the task creation callback after disconnect | The subscriber misses a committed task. |
| The simulator discards a cancelled SQLite chunk without suppressing the suffix | The requester receives frames from a later chunk. |
| SQLite ignores a changed portal admin or bot flag (two separate mutations) | The original connection receives a reply after its rights change. |
| SQLite returns a worker credit on receipt | Only one of two requests remains charged while the first completion is held. |
| SQLite calls the completion twice | One dispatched event invokes two callbacks. |
| SQLite substitutes the internal request ID | The first callback receives 1 instead of correlation 73. |
| Fanout keeps the publisher reference | The shared buffer retains ten references instead of nine. |
| Shared broadcasts skip the durability check | A peer receives a frame before fsync. |
| Read delivery skips resync | The requester stays connected after losing its response. |
| Write delivery resyncs only the requester | An observer stays connected after missing a committed update. |
| Task pagination uses the first ID | The cursor points to task 9 instead of 1. |
| Task pagination drops the timestamp sign | The cursor reports 9 instead of −9. |
| Slice coverage counts every task as assigned | Four tasks appear assigned instead of three. |
| Slice summaries take blocked counts from backlog | One blocked task disappears. |
| Slice cache ignores local writes | The cache still hits after membership deletion. |

All 21 optimized simulation builds run sequentially with required Hegel, seed
12345, one test thread, and fatal memory checks. Each test process gets fresh
disposable data and a fresh Hegel database.

Success requires the baseline to pass and each mutant to produce its specific expected
assertion/property failure. For mutations targeting a Hegel property, Hegel must report the expected
failure origin and finish the named property with `Property_Failed`.
A surviving mutant, changed source anchor, compiler error,
crash, memory error, unexpected failure, or timeout makes the audit fail. This is a
targeted sensitivity check, not a general mutation score or proof of correctness.
Changed code or test diagnostics may require explicitly updating the audit anchors.

`--timeout 300` sets the limit in seconds **per build and per test process**, not for the
whole audit. Timeout or Ctrl-C stops the process group before cleanup. The disposable
copy is removed on completion or handled failure; the original worktree is untouched.

Results default to `.amp/in/artifacts/mutation-audit-<UTC timestamp>/`; `--output` accepts
a new directory. `summary.json` records the source commit, compiler version, fixed seed,
build commands, statuses, and exact mutation definitions. Each case retains build/test
logs, a mutation patch, and any Hegel reproduction database. To reproduce a failure,
[restore the campaign source](#campaign-reports-and-source-replay) first,
apply that case's patch with `git apply`, and use its recorded build flags (replace the
temporary `-out:` path). Run with `HEGEL_SEED=12345 HEGEL_DIAGNOSTICS=1
HEGEL_TEST_CASE_MULTIPLIER=1` and `HEGEL_LIBHEGEL_PATH` pointing to the downloaded
library version used by that run (currently 0.47.1); the test log retains native
minimized reproduction blobs when Hegel produces them.

## Local simulation stress

Run the full simulation suite with required Hegel support when needed:

```bash
HEGEL_DIAGNOSTICS=1 odin test . -o:speed \
  -define:NRC_SIMULATION=true \
  -define:HEGEL_REQUIRED=true \
  -define:ODIN_TEST_LOG_LEVEL=error
```

## Server resource soak

The regular Go E2E suite runs each soak for three rounds after warmup. Both
wait for the server to open all 256 shard WALs before sampling descriptors.
Write counts alone include client operations and can signal readiness too soon.
To keep one server under load for 30 minutes, select one workload from the repo root:

```bash
NRC_SOAK_DURATION=30m go -C test/e2e test -race -count=1 -timeout=40m -v -run '^TestServerResourceSoak$' .
NRC_SOAK_DURATION=30m go -C test/e2e test -race -count=1 -timeout=40m -v -run '^TestMixedServerResourceSoak$' .
```

Each of two workers hosts one workspace with a permanent observer. Each round
reconnects four clients per worker, moves an existing task, checks the broadcast
and verifies three pipelined reads per client. Each client sends one more read
and disconnects without waiting for the reply. The test checks that each worker
returns to one connection within ten seconds, drains the observer's send queue,
returns all SQLite credits and completes every admitted job. It also checks for
DB errors, rejections, pending I/O growth and buffer pool growth.

`TestMixedServerResourceSoak` adds a second workspace on each worker. A client
with a small receive buffer requests four 48 KiB documents and waits to read
them until healthy clients have finished their queries. The test verifies the
payload and order of every delayed reply. Each round also updates a note,
adds or removes its slice membership, checks the slice count, applies a monitor
observation, reopens a DM and verifies both room and DM delivery. Live records
stay bounded while history grows. The test limits each active SQLite WAL to
16 MiB of growth above its warm size, allowing several default checkpoint cycles.

Both tests report p50, p95 and p99 upper bounds for a wave and the time from
client closure until both workers report idle. The mixed test also times paged
task queries. Buckets span 100 µs; the overflow bucket reports the maximum.
These are client timings, including scheduling and polling, without latency gates.
Stats expose the observer's queue depth and whole-percent worker pool usage.
The worker checks for zero live byte-pool allocations at shutdown.

The test samples the Linux server process through `/proc` after each round.
It allows no sustained increase in open descriptors and up to 32 MiB of RSS
growth over the warm baseline for caches and allocator reuse. The reported peak
is the largest post-round sample. This check can miss smaller leaks and spikes
between samples. `-race` covers the Go harness; run ASan separately for Odin.

## Tear mutation audit, 2026-12-12

`python3 test/run_tear_campaign.py --audit --seed 12345` detected all five
browser faults. Each reduced sequence failed twice at the expected assertion
with the fault and passed twice on the unchanged client. A separate run of
all nine campaigns without faults passed 45 trials (372 actions).

| Campaign | Fault in the reader | First failing trial |
|---|---|---:|
| `task-reconnect` | Prefer the offline cache over the committed task | 1 |
| `project-change-during-query` | Accept the old project page after a move | 1 |
| `delete-between-id-batches` | Restore a deleted task from a late batch | 3 |
| `note-revisions` | Leave the deleted note open after a cache reset | 9 |
| `slice-membership` | Return the slice ID instead of its member ID | 1 |

The batch fault survived 15 trials when the test only deleted a task from the
first, already delivered batch. The generator now also deletes the task in the
held reply. With the fault, releasing that reply put `omega` back in the cache
even though the returned list correctly omitted it.

## Tear and server soak results, 2026-12-12

Both runs exited with code 0 on Linux x64. The [Tear browser campaigns](../test/tear/README.md)
used seed 12345 and reached the 180-second budget for each test. The table
excludes an earlier run that stopped at Tear's default of 50 trials per test.

| Tear test | Passed / attempted | Actions |
|---|---:|---:|
| `task-reconnect` | 151 / 151 | 2,416 |
| `task-page-live-update` | 261 / 261 | 2,088 |
| `project-change-during-query` | 251 / 251 | 753 |
| `delete-between-id-batches` | 242 / 242 | 726 |
| `task-multi-client` | 137 / 137 | 2,192 |
| Total | 1,042 / 1,042 | 8,175 |

The server completed 95,193 rounds in one hour after warmup: 761,544 reconnects,
2,284,632 verified reads and 190,386 moves. Open descriptors showed no sustained
growth above the baseline of 790. RSS rose from 477,728 KiB to a sampled peak of
488,660 KiB, a 10.7 MiB increase against the 32 MiB allowance.

The recorded run predates `note-revisions`, `slice-membership`,
`workspace-authorization` and `dm-privacy`. To give each of the nine current
tests the same 180 seconds, use 1,620 seconds overall.
The runner now supplies the recorded `--runs 1000000` ceiling for timed runs.
The number of trials depends on machine speed.

```bash
python3 test/run_tear_campaign.py --seconds 1620 --seed 12345
NRC_SOAK_DURATION=1h go -C test/e2e test -race -count=1 -timeout=75m -v -run '^TestServerResourceSoak$' .
```

## Local real-environment faults

The race-enabled real-process suite below runs four 60-step outside-in campaigns with consecutive
replayable seeds derived from `NRC_FAULT_CAMPAIGN_SEED`. The campaigns cover TCP reset,
half-close and delay, reconnects, process pause, and in-flight `SIGKILL`. Separate
once-per-run tests cover targeted multi-client isolation and concurrent multi-workspace
crashes. The suite also exercises a kernel `EFBIG` write rejection, a real partial WAL
write, and a non-writable shard directory at rotation, then checks acknowledged-prefix recovery and
continued writes. Abrupt restart, trailing shard-WAL garbage, worker-count resize, compaction
publication crashes, and slow-reader backpressure remain in the same suite. These tests exercise the
real kernel, filesystem, process lifecycle, and WebSocket stack rather than simulation failpoints.
`RLIMIT_FSIZE` reaches io_uring writes; the previous strace `write(2)` injector did not.
`ENOSPC` completion failures remain covered by the deterministic simulation suite.
`SIGKILL` coverage verifies kernel-accepted bytes; deterministic WAL crash tests model loss of
un-fsynced bytes.

`TestRepeatedCrashRecovery` keeps one reference model across three process kills
and four starts with 1, 3, 4 and 1 workers. The first kill interrupts a task
before SQLite commits it. The second follows a successful commit before the reply.
The third follows acknowledged writes. The test drains the connection after each
kill and checks that only the committed candidate survives, exactly once.

After each restart the test compares live tasks and their ordered history, checks
for reused task IDs, verifies membership history and monitor observations, and
runs SQLite integrity and foreign-key checks on the affected shard. On the first
restart it resumes writes before reading the other views. Subsequent checks compare
assets and edges, slice counts, customer search, DM membership and monitor state.
The regular Go E2E suite includes this test. Replay its logged seed from the repo root:

```bash
NRC_FAULT_CAMPAIGN_SEED=12345 go -C test/e2e test -race -count=1 -run '^TestRepeatedCrashRecovery$' -v
```

Run the wider fault suite:

```bash
cd test/e2e
NRC_FAULT_CAMPAIGN_SEED=12345 NRC_FAULT_CAMPAIGN_STEPS=60 NRC_FAULT_CAMPAIGN_RUNS=4 \
go test -race -count=1 -timeout=20m \
  -run '^(TestOutsideInFaultCampaign|TestOutsideInMultiClientFaultCampaign|TestOutsideInConcurrentMultiWorkspaceCrash|TestOutsideInWALWriteErrorRecoversAcknowledgedPrefixAndContinues|TestOutsideInPartialWALWriteTruncatesTailAndContinues|TestOutsideInNonWritableShardDirectoryDefersRotationAndRecovers|TestRepeatedCrashRecovery|TestDirtyRestartRecoversKernelAcceptedTaskAssetEdgeState|TestDirtyRestartTruncatesTrailingShardWALGarbage|TestCompactionCrashBoundariesRecoverExactStateAndContinueWriting|TestWorkerCountResizeReassignsReplaysAndContinuesWrites|TestSlowReaderBackpressureDoesNotStopHealthyPeer)$' -v
```

Replay one failed campaign with its logged seed, preserving the step count and selecting only
that seed's subtest:

```bash
cd test/e2e
NRC_FAULT_CAMPAIGN_SEED=12345 NRC_FAULT_CAMPAIGN_STEPS=60 NRC_FAULT_CAMPAIGN_RUNS=1 \
go test -race -count=1 -timeout=20m \
  -run '^TestOutsideInFaultCampaign$/^seed-12345$' -v
```

For the opt-in [paired performance comparison](BENCHMARKS.md#compare-a-revision-with-local-changes),
run `python3 -B test/run_perf_comparison.py` separately on an idle host. Timing
warnings do not block the correctness matrix.
