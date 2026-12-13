# Tear browser campaigns

`test/run_all_tests.sh` installs Tear from the lockfile and runs three trials
per campaign with seed 12345. Timed runs and mutation audits stay opt-in.
Run the same smoke test from the repository root with Odin, Python 3.11+, Node 22+
and Playwright with Chromium. If Tear is missing, the runner installs it in the temporary copy.
After a lockfile change, run `npm ci --prefix test/tear`.

```bash
python3 test/run_tear_campaign.py --runs 3 --seed 12345
python3 test/run_tear_campaign.py --seconds 900 --seed 12345
python3 test/run_tear_campaign.py --test task-multi-client --runs 20 --seed 37
```

The runner builds Odin (or uses `--server PATH`), starts the local test proxy
and server on free ports, and removes the temporary data on exit. Each trial
uses fresh workspaces and browser contexts. Without either limit, the runner
starts five trials per test. `--seconds` splits the time equally across the
selected tests, with a minimum of one second each. For timed runs the runner
sets a ceiling of 1,000,000 trials per test because Tear 0.3 otherwise stops at
50. An explicit `--runs` replaces that ceiling. Whichever limit comes first
stops new trials. Startup, the last trial and shrinking can add time.
The runner stops on the first failure and prints the directory containing the
fixture log, host logs and JSON reports. Use `--output <new-directory>` to choose
the destination. See [campaign reports and source replay](../../docs/TEST_MATRIX.md#campaign-reports-and-source-replay)
for the source patch and the tree ID shared with Hegel and the Odin audit.

`task-page-live-update` holds a request, reply or broadcast and preserves FIFO
order in each direction. `task-reconnect` checks reads against committed rows.
`task-multi-client` compares three caches in two workspaces with an independent
model after every step. It varies writers, updates, moves, deletions, status
filters and reconnects. A new connection discards frames from the old socket.

`note-revisions` opens a note in a second browser and checks its cached content,
list title and open preview after edits and deletions. The reader fetches either
the list or the full note. The fixture serves Markdown and sanitization scripts
from the lockfile so replay does not need CDN access.

`slice-membership` adds a note to two slices with the same name and removes it
again in generated sequences. The model tracks membership by ID. It checks the
register counts and cached edges after each change. Both record tests vary
whether the read arrives first or a broadcast overtakes it (`late: true`).

`workspace-authorization` uses the same identity in two workspaces. It checks
that Odin accepts a matching workspace claim (HTTP 101) and rejects a missing
or mismatched claim (401). A task in the first workspace must stay unreadable
and unchanged from the second, including after reconnects. The local proxy
signs fake identities. This tests Odin's checks, not the production proxy's
access policy or SSO.

`dm-privacy` checks that Carol cannot subscribe to, send to or leave Alice and
Bob's DM. After each refusal, one member sends a message to the other. The test
checks the acknowledgement, raw WebSocket deliveries and all three DM lists
so the client cannot hide an unexpected delivery by ignoring it.

```bash
python3 test/run_tear_campaign.py --test workspace-authorization --runs 5 --seed 12345
python3 test/run_tear_campaign.py --test dm-privacy --runs 5 --seed 12345
```

To replay the deletion that left an old preview open during a list reset:

```bash
python3 test/run_tear_campaign.py --test note-revisions --twice --replay tpbt1_VFBCVAEBu-w_Uo9q0UkBAAYIAAAAALWL7W0
```

The `latePage` variant, `project-change-during-query` and `delete-between-id-batches`
deliberately let later frames pass a selected reply. These synthetic orders test
the client's merge rules. They do not imply that WebSocket reorders messages.
Tear replays actions and barriers; the browser and server still use real clocks.

## Audit the browser tests

```bash
python3 test/run_tear_campaign.py --audit --seed 12345
python3 test/run_tear_campaign.py --audit --test delete-between-id-batches --runs 15
```

The audit plants one fault at a time in the reader's browser. It leaves the
writer, server, model and files on disk unchanged. It searches up to 15 trials
per fault by default, then replays the reduced sequence twice with the fault
and twice without it. Each phase has a 180-second timeout.

`audit.json` records the verdict and replay token for each case. A detection
requires the expected assertion and field, two identical failing replays and
two identical passing controls. Inspect `search/`, `replay/` and `control/` for
the individual reports and logs. A surviving fault means the search budget
expired without a counterexample. It fails the audit, as do timeouts, crashes,
unrelated failures and stale tokens. Only the five cases in the
[audit results](../../docs/TEST_MATRIX.md#tear-mutation-audit-2026-12-12) have planted faults.

## Reproduce a stale cache

The first command injects a browser-only fault and should exit 1. Tear shrinks
the sequence automatically. Set `report` to the printed JSON path and replay the
same token twice with the fault, then without it. The last command should exit 0.

```bash
python3 test/run_tear_campaign.py --test task-reconnect --seed 37 --runs 15 --plant-bug
token=$(jq -r .failure.replayToken "$report")
python3 test/run_tear_campaign.py --test task-reconnect --replay "$token" --twice --plant-bug
python3 test/run_tear_campaign.py --test task-reconnect --replay "$token" --twice --fixed
```

Use `--shrink TOKEN` for an unminimized failure. Keep a confirmed regression in
the smallest regular client or server suite that can observe it. The standalone
`filter-membership.mjs`, `note-order.mjs` and `page-order.mjs` experiments are
outside this runner.
