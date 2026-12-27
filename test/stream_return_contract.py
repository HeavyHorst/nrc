"""Stream-return obligations for one worker port and a three-chunk writer spool."""

RULES = {
    'Accounting': (
        'Each submitted job holds one credit and one pending entry until its final release.',
        'workspace_db/executor_linux.odin', 'port.in_flight += 1',
        'Submit(j) ==',
        'Worker credits track in_flight; release.counter counts pending entries. Job IDs and more '
        'identify final releases, but the pending keys and byte charges are not sampled per release.'),
    'Ownership': (
        'Each stream callback borrows one chunk until release, then exactly one writer pop accounts '
        'for that return. Completion requires all three pops.',
        'workspace_db/executor_linux.odin', 'spsc.try_push(port.lanes[lane].returns, job)',
        'Release(j) ==',
        'Count callback, release and consume events for job 1 through dispose. The matcher checks '
        'more and frames, not pointer identity or the lifetime of copied send buffers.'),
    'Ordering': (
        'The same port’s writer cannot take the second job until it consumes the final return '
        'and disposes of the first job’s spool.',
        'workspace_db/executor_linux.odin',
        'if lane == 0 && port.streaming != 0 do continue\n\t\t\tjob := take_lane_job(port)',
        'Take(j) ==',
        'Writer take.job follows three consumes and dispose.credits = 0 (remaining streams). '
        'The second job uses another key; no cross-port or reader ordering is asserted.'),
    'Shutdown': (
        'Detach requires shutdown and the final release, not the final pop. Writer exit requires '
        'spool disposal, and join requires all jobs done with no credits outstanding.',
        'worker_db.odin',
        'assert(td.database.stopping && len(td.database.pending) == 0 && td.database.port.in_flight == 0)',
        'Detach ==',
        'Observe stop, detach.credits, consume, dispose, exit.job and join. Mode 5 gates the last '
        'pop until after detach; the reader is idle.'),
    'Delivery': (
        'Each stream callback queues a reply only for a live requester before shutdown and an '
        'event for a live subscriber even during shutdown.',
        'sqlite_task_commands.odin', 'if frame.audience == .Requester {',
        'Callback(j) ==',
        'Callback found, own_slots and writers capture recipient and queue deltas. Disconnect '
        'counter, bytes, sequence and failed check frame prefixes, not network delivery or retries.'),
    'Returns': (
        'Under weak fairness, the writer eventually consumes the return for every stream callback, '
        'including the final one after worker detach.',
        'workspace_db/executor_linux.odin', 'if job, ok := spsc.try_pop(port.returns); ok {',
        'Consume ==',
        'Compare job 1 callback and consume counts using more and callback.counter for chunk order. '
        'Finite traces show handoffs, not scheduler fairness or a time bound.'),
    'Drain': (
        'Under weak fairness, the finite workload eventually finishes all jobs, returns all '
        'credits and joins both lanes after worker detach.',
        'workspace_db/executor_linux.odin', 'for t in e.threads do thread.join(t)',
        'Join ==',
        'Observe detach, both exit.job values, join.credits and join.counter (sum of stored task '
        'IDs). No new submissions, failed deliveries or unbounded workloads are modeled.'),
}


FAULTS = [
    (0, 'base', '!.credits = @-Bit(~More(j))', '!.credits = @-1', 'Accounting'),
    (0, 'base', '!.pops = @+1', '!.pops = @+2', 'Ownership'),
    (0, 'base', r'(j = 1 \/ s.phase[1] = "done")', 'TRUE', 'Ordering'),
    (5, 'base', r's.live = {} /\ s.pending = {}', 's.live = {}', 'Shutdown'),
    (3, 'base', r'j=1 /\ 2 \in s.live', r'j=1 /\ 2 \in s.live /\ ~s.stopping', 'Delivery'),
    # A stalled final pop or join can stutter forever without hitting a TLC deadlock first.
    (5, 'base', "s' = [s EXCEPT !.phase[1] = IF More(1)",
     "s' = IF ~More(1) THEN s ELSE [s EXCEPT !.phase[1] = IF More(1)", 'Returns'),
    (0, 'base', '!.joined = TRUE', '!.joined = @', 'Drain'),
]
