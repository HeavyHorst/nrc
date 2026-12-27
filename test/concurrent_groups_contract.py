"""One port and shard, four writes and three reads, at most one two-chunk spool. No progress or reconnect claim."""

EXECUTOR = 'workspace_db/executor_linux.odin'

RULES = {
    'FirstGroup': (
        'The first group takes W2, W3 and then W4 via its speculative predecessor W2, stopping at W3 if it spills.',
        EXECUTOR, 'if predecessor.order == job.order do finished = predecessor.sequence', 'Ready(j) ==',
        'Writer take.job and take.key give membership in order; resolve.counter gives only group size.'),
    'ReadBeforeWrite': (
        'W1 cannot start until the same-key R5 has finished execution, even while other keys share a group.',
        EXECUTOR, 'return job.sequence == finished + 1', 'Take(j) ==',
        'Compare finish.key and finish.sequence for R5 with take.key and take.sequence for W1, not worker receipt.'),
    'StreamGate': (
        'The writer holds W1 and W4 until W3 returns its terminal chunk. R7 waits for the W3 finished sequence.',
        EXECUTOR, 'if lane == 0 && port.streaming != 0 do continue\n\t\t\tjob := take_lane_job(port)', 'Take(j) ==',
        'release.more, finish.job and take.job bracket logical completion. R7 may start before physical spool closure.'),
    'FIFO': (
        'Terminal deliveries preserve writer execution order and put R5 before W1 and W3 before R7.',
        EXECUTOR, 'if job.sequence == job.order.received + 1 && !(job.lane == 0 && writer_blocked) {', 'Receive(j) ==',
        'Compare take.job with receive.job, receive.key, receive.more and receive.counter, not network order.'),
    'Results': (
        'Each terminal write delivery has a row, frame and success exactly for the expected surviving writes.',
        EXECUTOR, 'destroy_command_output(&completed.result.command)', 'Finish(j) ==',
        'receive.status and receive.frames show outcomes; check.counter samples the final row mask, not every delivery.'),
    'Credits': (
        'Each submission holds one port credit through intermediate returns until final release.',
        EXECUTOR, 'port.in_flight -= 1', 'Release(j) ==',
        'submit.credits, release.credits and release.more track slots, not byte charges.'),
    'Drained': (
        'At drain seven jobs have delivered, rows and frames match survivors, and R6 and R7 find surviving W2 and W3.',
        EXECUTOR, 'sync.atomic_store(&job.order.finished, job.sequence)', 'Finish(j) ==',
        'finish.found and finish.task_id identify reads; receive.frames, check.counter and check.credits cover final outcomes only.'),
}

FAULTS = [
    (0, 'base', 'IF Lane(j) = 1 /\\ prior # <<>>', 'IF FALSE', 'FirstGroup'),
    (0, 'base', 'Key(k) = Key(j)', 'TRUE', 'ReadBeforeWrite'),
    (2, 'base', 's.spool \\notin {"live","returned"}', 'TRUE', 'StreamGate'),
    (0, 'base', 'j = Head(IF Lane(j) = 1 THEN q ELSE SelectSeq(q,Eligible))', 'TRUE', 'FIFO'),
    (3, 'base', r'!.frames = IF s.rc # 0 THEN @ \ {j} ELSE @', '!.frames = @', 'Results'),
    (2, 'base', '!.credits = IF More(j) THEN @ ELSE @-1', '!.credits = @-1', 'Credits'),
    (1, 'base', 'IF (j-4) \\in s.rows THEN', 'IF FALSE THEN', 'Drained'),
]
