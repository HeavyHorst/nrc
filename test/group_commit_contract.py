"""Group commit contracts for three non-streaming writes and one same-key read."""

EXECUTOR = 'workspace_db/executor_linux.odin'

# Guarantee, production file and anchor, base.tla action, replay observations and limits.
RULES = {
    'Durable': (
        'Each resolved group keeps exactly its expected tasks: omit local rejects and discard an aborted group.',
        EXECUTOR, 'if rc == sql.OK do rc = commit(store, first.request.shard, count)', 'Commit(j) ==',
        'resolve.counter counts members; commit.status and check.counter show the outcome and final task mask, not crash recovery.'),
    'Isolation': (
        'Staged tasks stay out of committed rows; only a resolving or finishing group may expose newly committed rows.',
        EXECUTOR, 'execute(store, "SAVEPOINT nrc_group_job")', 'Stage(j) ==',
        'stage.counter and execute.counter include tentative rows; observe.counter and snapshot.counter sample a second connection, not every state.'),
    'AbortBoundary': (
        'An automatic rollback or spool seal failure on write 2 excludes write 3 from that group.',
        EXECUTOR, 'rc = job.result.status == sql.OK ? sql.ERROR : job.result.status', 'Execute(j) ==',
        'execute.status, execute.autocommit and take.job identify the failure and order; resolve.counter gives group size, not member IDs.'),
    'NoEarlyResult': (
        'A write cannot finish or publish before its group resolves.',
        EXECUTOR, 'finish_lane_job(port, completed, 0)', 'Finish(j) ==',
        'resolve.status and resolve.autocommit precede finish.sequence and publish.sequence in writer order; the decision set is inferred.'),
    'AtomicResults': (
        'A published write reports success and retains a frame exactly when its task survives.',
        EXECUTOR, 'destroy_command_output(&completed.result.command)', 'Publish(j) ==',
        'publish.status and publish.frames match the modeled rows; check.counter samples the final mask, not a query per publication.'),
    'ReaderBarrier': (
        'The reader starts after all three write decisions and finds task 1 exactly when it survived.',
        EXECUTOR, 'return job.sequence == finished + 1', 'Take(j) ==',
        'take.sequence orders the reader; finish.found and finish.task_id report the result of the single task lookup.'),
    'Drained': (
        'At completion all four jobs have published and been released, staging is empty and frames match committed tasks.',
        EXECUTOR, 'port.in_flight -= 1', 'Release(j) ==',
        'publish.sequence, release.credits, release.frames and check.counter cover the final drain; staging is inferred and termination is not required.'),
}

FAULTS = [
    (0, 'base', r'!.staged = IF auto THEN {} ELSE IF rc = OK THEN @ ELSE @ \ {j}',
     '!.staged = IF auto THEN {} ELSE @', 'Durable'),
    (0, 'base', r'!.staged = @ \cup {j}', r'!.staged = @ \cup {j}, !.rows = @ \cup {j}', 'Isolation'),
    (5, 'base', 'THEN "rollback" ELSE "collect"', 'THEN "collect" ELSE "collect"', 'AbortBoundary'),
    (0, 'base', '!.writer = "prepared"', '!.writer = "prepared", !.finished = j', 'NoEarlyResult'),
    (1, 'base', r'!.frames = IF s.rc # OK THEN @ \ {j} ELSE @', '!.frames = @', 'AtomicResults'),
    (0, 'base', r's.reader = "idle" /\ j = s.finished+1', 's.reader = "idle"', 'ReaderBarrier'),
    (1, 'base', 's EXCEPT !.staged = {}, !.writer = "resolve"',
     's EXCEPT !.writer = "resolve"', 'Drained'),
]
