# Follow a single group through process death

The controller compiles one filtered Odin test in the frozen tree. Each case
uses its own directory. A child writes a point and value to stderr before
SIGKILL. The parent requires exit by that signal. No sleep determines a cut.
The second process starts only after the first exits. The trace uses ordinal
positions across three serial roles, not estimates of cross-thread overlap.

| Role | Probe | Source of value |
|---|---|---|
| Executor | stage | Allocated task ID after savepoint release, before group commit |
| Executor | replay | Original task ID restored from the operation receipt |
| Executor | header | Native WAL xWrite completed a 24-byte frame header |
| Executor | sync | Native WAL xSync succeeded after a commit marker |
| Executor | commit | Group commit return code |
| Executor | publish | Result ID after successful completion queue push |
| Worker | receive | Result ID from await_completion and `queue_empty` after removing the result |
| Controller | kill, wal | Child signal and file class: empty, first header only, or whole frames ending in a commit marker |
| Controller | recover, check | Task count, history count and both sequence floors on a copy before restart and the original after the second process exits |
| Worker | reopen | Task count read through NRC on the original before resubmission |

Each child submits at most one request. After the publication gate and receipt,
the worker checks both ends of its merge list and calls `spsc.can_pop` on each
completion queue. It writes the ID and emptiness bit together before SIGKILL.

The controller copies the main file and WAL, never shared memory. It checks
integrity, foreign keys, task IDs, titles, ordering and history links. The
second process uses the original files. Both requests have the same subject,
workspace, title and ordering key. The request ID changes from 71 to 95 and
the proposed timestamp from 173 to 294. The controller checks the receipt
against the task. The worker checks the returned timestamp on replay.
No automatic client retry is assumed.
