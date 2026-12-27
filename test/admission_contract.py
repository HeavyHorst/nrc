"""Admission guarantees and single-transition controls for the six one-port fixtures."""

EXECUTOR = 'workspace_db/executor_linux.odin'

RULES = {
    'Balance': (
        'Port, writer and per-key counters equal the demand of accepted jobs not yet released.',
        EXECUTOR, 'port.charged_bytes -= job.charge', 'Release(j) ==',
        'Worker samples report credits, bytes, writers and writer_bytes. Attempt, receive and release '
        'sample own_slots, own_bytes and own_writes for the event key only.'),
    'Ownership': (
        'Each live job is exactly one of pending, published or held by the worker.',
        EXECUTOR, 'unlink_job(&port.head, &port.tail, previous, job)\n\t\t\tif !job.result.command.more',
        'Receive(j) ==',
        'Reconstruct ownership from attempt.accepted and job IDs at publish, receive and release. '
        'The trace does not distinguish queued from executing jobs.'),
    'Limits': (
        'Live jobs stay within port and writer slot and byte budgets, and each nonzero key stays '
        'within four jobs and 8 MiB.',
        EXECUTOR, 'connection_remaining := CONNECTION_MAX_BYTES', 'Reason(j) ==',
        'Attempt key, write, counter and accepted plus terminal releases reconstruct demand. '
        'The fixture computes counter from request sizes and result allowance, not heap usage.'),
    'BurstReasons': (
        'Each initial burst attempt returns the expected success, connection limit or worker limit.',
        EXECUTOR, 'if request.ordering_key != 0 && exists && order.outstanding >= CONNECTION_MAX_REQUESTS {',
        'Reason(j) ==', 'attempt.job, attempt.accepted and attempt.status identify the result, '
        'not the internal budget that triggered a refusal. The expected lists stop at the burst.'),
    'Stream': (
        'The streaming writer keeps its slot through the intermediate return and held final chunk. '
        'A retry succeeds after final release and submission fails as unavailable after close.',
        EXECUTOR, 'if !job.result.command.more {\n\t\tport.in_flight -= 1', 'Release(j) ==',
        'Mode 4 only: receive.more, release.more, release.writers, attempt.status and close '
        'bracket two chunks of job 1 and retries 4 through 7.'),
    'Admission': (
        'An attempt succeeds exactly when the port is open and adding the job fits all budgets, '
        'including repeat-writer headroom when reads have reserved capacity.',
        EXECUTOR, 'if port.writer_in_flight >= max(1, writer_capacity / 2) {', 'Attempt(j) ==',
        'Compare attempt.accepted with prior live demand, close and attempt.key, write and counter. '
        'The fixtures use valid commands and assume successful allocation.'),
}

FAULTS = [
    (0, 'base', '!.bytes = @-Charge(j)', '!.bytes = @', 'Balance'),
    (0, 'base', r'!.posted = @ \ {j}', '!.posted = @', 'Ownership'),
    (3, 'base', 'Min(repeat,8*MiB-s.cost[k])', 'repeat', 'Limits'),
    (2, 'base', 's.count[k] >= 4 THEN 2', 's.count[k] >= 4 THEN 3', 'BurstReasons'),
    (4, 'base', "IF More(j) THEN s'", "IF FALSE THEN s'", 'Stream'),
    (1, 'base', 'Charge(j) <= available', 'Charge(j) < available', 'Admission'),
]
