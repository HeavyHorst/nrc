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
| Executor | header | Native xFileSize after the first frame header write: 32 WAL header bytes plus 24 frame header bytes |
| Executor | sync | Commit marker, task, history and receipt counts and both sequence floors in the post-xSync copy |
| Executor | commit | Group commit return code, autocommit and task ID in the request before the executor moves it into the result |
| Executor | publish | Result ID after successful completion queue push |
| Worker | receive | Result ID from await_completion and `queue_empty` after removing the result |
| Controller | kill | Child signal and availability of exclusive POSIX locks on the database and WAL index before recovery |
| Controller | wal | File class: empty, first header only, or whole frames ending in a commit marker |
| Controller | recover, check | Task count, history count and both sequence floors on a copy before restart and the original after the second process exits |
| Worker | reopen | Task, history and receipt counts read through NRC on the original, plus the retry decision |

The xSync hook waits for a separate process to copy the database and WAL
before it returns to SQLite or triggers SIGKILL. The copier never opens a
SQLite connection. The controller queries that frozen pair separately from
the post-kill files. It never reads a later recovery result into `sync`.
The lock probe measures the release of SQLite resources. The model drops
process-local jobs on death; the controller cannot read a dead worker's queue.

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
