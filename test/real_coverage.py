"""Real trace coverage, independent of exploration and matcher sensitivity.

Run after run_specular.validate on the same successful child. A mapping is
an allow-list, not a default: recording more fields cannot promote an action.
"""
from pathlib import Path
import hashlib
import json
import re

from group_replay import receipt
from model_coverage import inventory, sensitivity
from model_hunts import HUNTS
from property_sources import model_folder
from run_executor_model import CASES, CONTENTION, TRANSACTIONS, contention_cases, merge, transaction_logs
from run_model_check import ACTIONS


ROOT = Path(__file__).resolve().parents[1]

# Named alternatives of Action/Step/Next, not just the events in Obs. Expand
# Records.Common in both instantiations. Split inline dispatches by operation,
# not by request argument. Keep silent actions (e.g. Boundary.Sample).
RECORDS = 'Prepare Lose Peer Retry Execute Finish'
APPLICATION = {
    'asset_recovery': {'MC': 'Lookup Commit Kill Receive', 'Writes': 'Recover Retry'},
    'backup': {'BackupPublish': 'Select Discover Reserve Stop Resume Verify Publish',
               'BackupRestore': 'Choose Interrupt Extract StartServices Refuse Reupload Confirm Retry Download',
               'RestoreGate': 'Choose Descriptor Archives References Stage Retry Restart'},
    'browser_recovery': {'MC': 'Upload Save Create Store Reconcile Link StoreEdge Finish Restart Resume Late'},
    'browser_storage': {'BrowserStorage': 'FirstCreate FirstLink Kill Sweep Restart MissingHead LoseRename FileRefusal DirRefusal CLI Download Finish RemoveActive Restore TabHead Send Create Reconcile Link'},
    'cli_recovery': {'Recovery': 'Publish Checkpoint Forward Execute Reply Finish Crash Discard Quarantine Peer Resume',
                     'Assets': RECORDS, 'Tickets': RECORDS,
                     'MultiFile': 'SaveA SaveB Checkpoint Kill Fault Refuse Restore Resume Commit',
                     'Retries': 'Acquire Checkpoint Forward Compete Kill Remove Rendezvous Submit Probe Execute Cleanup',
                     'Combined': 'Begin Commit Restart Interrupt Kill Submit Apply Cleanup'},
    'proxy_gc': {'ProxyGC': 'Stage Rename Grant RaceCommit Checkpoint Commit Observe RefuseServer RefuseProxy Sweep Resume MissingSource Republish Retry Shutdown FinalSweep',
                 'StorageRetry': 'Rename Grant LoseHTTP Publish LoseRename Refuse Confirm Commit KillServer KillProxy Sweep Restart MissingSource Restore Finish',
                 'DurableUpload': 'BeginUpload Success Fail Reply Retry PowerLoss',
                 'GCCrashes': 'Prepare Stop Retry Repeat',
                 'Staging': 'Recover PreviewStep Partial Stop Sweep Age Purge Repeat'},
    'multi_tab': {'Comments': 'Restart Read Ack Stale Store Write',
                  'Contest': 'Reopen Save', 'Files': 'Upload Resume Create Reply Check Send Link Deliver Clear'},
    'multi_client': {'Clients': 'Write Mark10 Mark11 Mark12 Mark13 Mark14 Mark15 Mark16 Mark17 Mark18',
                     'Mutations': 'Commit Broadcast Deliver Read'},
    'graph': {'Graph': 'Read Remote Ack'},
    'cascade': {'Cascade': 'Stage Publish Deliver Close Ready Reload'},
    'repeat': {'Repeat': 'Send Close Ready Refresh Delete'},
    'boundary': {'Boundary': 'Cut Complete Peer Retry Sample Read Conflict'},
    'optimistic': {'Optimistic': 'Peer Save First Second Retry Merge Replay'},
    'guarded': {'Guarded': 'First Contend Fresh Replay'},
    'envelope': {'Envelope': 'Attempt'},
    'unversioned': {'Unversioned': 'Write'},
    'monitoring': {'Monitor': 'Choose Sample Inspect Initial Claim Kill Conflict ValueConflict Repeat After Ack Other AckRetry Close StaleRun StaleAck Closed ClosedStatus Wrong Settle Restart Retry Replay Survived Snapshot Drain Reactivated Opened Again Active Second Previous',
                   'MonitorCommit': 'Crash Inspect Retry Verify', 'MonitorLease': 'Claim Settle',
                   'MonitorOverflow': 'Fill Old Drain Routes Claim Delayed Page Interrupt Ack',
                   'MonitorRace': 'Choose Pair Status Restart'},
    'retained': {'Retained': 'Choose Pair Stage Follow Write Sync Exit Primary Follower Seal AppendRoom Pin Block Release Index Hold Peer Leave Deny Restart List Partner Offline ReadBack Observe Retry Conflict Shrink Snapshot Expire Reopen Config Expand'},
    'shared_shard': {'Shared': 'Choose Collect Stage Cut Snapshot Quiet Boundary Reply Observe Read',
                     'Load': 'Admit Refuse Dispatch Collect Audit'},
    'maintenance': {'Maintenance': 'Choose Audit Queue Gate Inspect Commit Kill Reply Scan',
                    'Pressure': 'Admit Refuse Dispatch Collect Drain', 'Admission': 'Tick Drain Refill',
                    'Blend': 'Admit Reject Tick Read StillFull Dispatch Retry Collect Extra Audit',
                    'Flow': 'ChooseMode Chunk Queue Read Cut Return StartGroup Commit Drain Deliver Restart Recover'},
    'system': {'System': 'Choose route send gate peer queued quiet held disconnect commit reply observe snapshot list Boundary'},
}

# A scenario output is a lead for the next instrumentation pass, not proof
# that the transitions TLC inserted between two snapshots actually emitted.
GAPS = {
    'asset_recovery': 'Recovery snapshots and result IDs do not trace the receipt lookup, allocated ID and row/history changes at each write.',
    'backup': 'Archive, extraction and readiness summaries do not emit each intermediate operation with its files, generation and journal state.',
    'browser_recovery': 'Need events at journal, receipt and edge changes; final browser counters cannot identify the silent steps.',
    'browser_storage': 'Need per-tab journal, grant and server row/edge state at each operation, not the end-of-run tuple or HTTP interval alone.',
    'cli_recovery': 'Need CLI lock, checkpoint, pending journal and durable receipt changes at the action, not a projected recovery history.',
    'proxy_gc': 'Need live file, grant, lock and journal state at each syscall or retry; final masks and post-crash samples do not establish each transition.',
    'multi_tab': 'Need storage slot and per-tab pending/send state at each callback, not only projected browser observations.',
    'multi_client': 'Need the commit rank and both cache revisions at the actual write, merge or delivery, not projected title pairs.',
    'graph': 'Need per-action DB, remote revision, cache and callback state; projected client observations do not establish all writes.',
    'cascade': 'Need the pending cascade, graph and recipient state at the actual stage, publication and delivery boundaries.',
    'repeat': 'Need per-operation pending, graph, peer and retry state; reload snapshots do not trace all intermediate changes.',
    'boundary': 'Need receipt, history and cache state at the action; the reader snapshot is silent and final state cannot supply it.',
    'optimistic': 'Need revision, draft, receipt and merge state at each transition; competing call intervals do not observe internal writes.',
    'guarded': 'Require a correlated reply and immediate SQLite observation, without inferring an intermediate state in a race.',
    'unversioned': 'Need a complete correlated task response with both SQLite snapshots and history.',
    'envelope': 'Obs compares only liveness and cardinalities for rev, files and saved receipts, not revisions, file identities and saved guards.',
    'monitoring': 'Need queue, lease, revision and receipt changes at the implementing handler; status samples and request outcomes alone do not establish them.',
    'retained': 'Need append, sync, membership and pin state at each handler; the replay explicitly allows silent WAL transitions.',
    'shared_shard': 'Need per-workspace jobs, rows, receipt and queue changes at each transition, not only bundle and call results.',
    'maintenance': 'Need cursor, budget, queue and graph changes at their implementing sites; schedule, page and interval results alone are insufficient.',
    'system': 'Need lane owner, pending, committed and replacement state at the transition; the replay permits silent commits.',
    'lifecycle': 'Simulator queues and callback records: need transport pins, sends and real error/close callbacks.',
    'sqlite_completion': 'Simulated inboxes: need real EOF/reuse, frame counts and callback generations.',
    'sqlite_streams': 'Test spool, simulated inboxes and literal counts: need real chunk delivery, cancellation and callback readings.',
}

CHOICE = 'Only chooses the scenario or input parameters.'
CHECK = 'Terminal harness assertion; only advances the model completion marker.'
EXCLUDED = {
    'BackupPublish.Select': CHOICE, 'BackupRestore.Choose': CHOICE, 'RestoreGate.Choose': CHOICE,
    'Monitor.Choose': CHOICE, 'MonitorRace.Choose': CHOICE, 'Retained.Choose': CHOICE,
    'Shared.Choose': CHOICE, 'System.Choose': CHOICE, 'Maintenance.Choose': CHOICE, 'Flow.ChooseMode': CHOICE,
    'DurableUpload.PowerLoss': 'External storage may lose unsynced names; no NRC transition.',
    'Staging.Age': 'Passage of the quarantine retention interval.',
    'MultiFile.Fault': 'External source/blob perturbation; the actual refusal and recovery stay in scope.',
    'Assets.Lose': 'External reply loss.', 'Tickets.Lose': 'External reply loss.',
    'StorageRetry.LoseHTTP': 'External HTTP reply loss and test snapshot.',
    'Maintenance.Gate': 'Test barrier before commit; no implementation state change.',
    'Blend.Audit': CHECK,
    'BrowserStorage.Finish': CHECK,
}

# Only controller observations with no product operation are excluded here.
# In particular real SQL reads, failed operations and shutdown remain in scope.
LINUX_EXCLUDED = {
    'check': CHECK, 'wal': 'Controller classifies a copied file; not the SQLite recovery operation.',
    'sample': 'Harness-only nonblocking readiness sample, distinct from the real wait.',
    'start': 'Opens the fixture sweep gate, not the executor scan.',
}

# Mapping to the actual reading, not the TLA+ prediction. The corresponding
# field names come from model_coverage.inventory and must survive replay.
GROUP = {
    'submit': 'Worker submit: assigned sequence and port.in_flight.',
    'take': 'Atomic finished frontier and ordered jobs[:count] after append; reader request tail minus remaining list length after unlink.',
    'stage': 'Handler task mask, SQLite transaction state and live command frames and spool after the first frame, before handler return.',
    'execute': 'Writer batch IDs, task mask, SQLite transaction state, result and open spool after execute_job returns.',
    'finish': 'Atomic frontier before store, value stored and immediate readback reaching it, plus result and spool before cleanup.',
    'receive': 'Consumer tails minus remaining merge-list length, selected job absence after unlink, received frontier and result including spool.',
    'seal': 'Successful continuation scan returned nil. Only the model writer program counter advances.',
    'finalize': 'store.odin finalize_slices return code -> rc.',
    'commit': 'Writer task mask and SQLite autocommit immediately after COMMIT, outside the timed call.',
    'resolve': 'Ordered request IDs in jobs[:count], group size, result and SQLite autocommit.',
    'publish': 'Completion-ring producer head advance and result identity captured before transfer.',
    'release': 'Remaining order.outstanding and port credits after release. Concurrent groups also read the return-ring head.',
    'rollback': 'SQLite rollback: task mask and get_autocommit -> staged set cleared.',
}
WAKE = {
    'claim clear': 'Atomic exchange returns old pending. The exchange fixes the new bit by definition; another owner can immediately change it.',
    'drain': 'Non-semaphore eventfd read returns the counter and atomically clears it.',
    'write': 'Full eventfd write return and addend; a separate timed fdinfo sample checks the live kernel count after each write, allowing a racing drain.',
    'poll': 'Linux poll return count and POLLIN from the target descriptor on return.',
    'publish': 'Producer ring head advance, push result and pre-transfer ID; closure instead reads back atomic port.closed.',
    'scan': 'Actual ready decision from the merge list or spsc.can_pop; scan cursor is model control flow.',
}
PORT = {
    'fill': 'Filled port: in-flight jobs, writers, reads and charged bytes at admission.',
    'publish': 'Producer completion ring depth before and after push(es), batch width and atomic wake.pending. The interval ends at wake_signal return, before sampling; no shared fd readiness is attributed to a producer.',
    'take': 'Callback entry: actual completion ID, result, lane, both post-pop ring depths and remaining linked merge list length.',
    'release': 'Completion ID before free; worker_db_drain loop slot, pending map size and port credits immediately after worker_db_release.',
}
PORT_DRAIN = 'Production drain loop slot count, merge length, both completion ring depths and readiness, atomic pending and eventfd after rearm.'
PORT_TICK = 'Dispatch loop bounds inside nbio.tick, both remaining callback queue lengths, pool leases, delivered sends/receives and external descriptors.'
PORT_SUBMIT = 'Replacement submission: request lane and port in-flight count.'
READINGS = {
    'sqlite_crash': {'stage replay': 'Task ID from savepoint release or receipt -> pending.',
                     'header': 'Native WAL file size immediately after writing the first frame header.',
                     'sync': 'Commit marker and SQLite rows, history, receipts and sequence floors from files frozen inside successful WAL xSync.',
                     'commit': 'COMMIT status, autocommit and task ID still owned by the request before result transfer.',
                     'kill': 'SIGKILL and exclusive POSIX lock availability on the original database and WAL index before recovery; not a read of dead process memory.',
                     'reopen': 'Task, history and receipt counts on the original NRC connection and its retry branch.',
                     'publish': 'Actual pushed completion ID -> queued.',
                     'receive': 'Returned task ID and post-pop emptiness of both completion queues and the worker merge list before the crash cut.',
                     'recover': 'SQLite reopen: task, history and receipt counts and both sequence floors.'},
    'sqlite_rollback': {'commit reject rollback': 'SQLite result, autocommit and task mask -> failed/staged/rows; real FK, CHECK, RAISE, WAL or authorizer failure.',
                        'stage': 'Writer task mask, TEMP marker, autocommit and staged requester frame including payload.',
                        'flush': 'WAL write failure, cacheflush status, main transaction state, autocommit and retained staged frame before rollback.',
                        'result': 'Completion status, key, sequence, command frame and writer or reader handle state before publication.',
                        'observe': 'Independent connection task mask, foreign-key child count and autocommit after the failed job and retry.',
                        'restart': 'Task mask and child count returned by the fresh read-only process separately from exit status.',
                        'discard': 'SQLite close return and writer handle presence.',
                        'snapshot reread': 'Task mask at first and repeated SQLite SELECT -> reader view.',
                        'retry release': 'Port pending credits plus assigned sequence or remaining keys and writers.',
                        'receive': 'Delivered result fields and order.received after await_completion.'},
    'sqlite_executor': {'submit': 'Assigned job sequence, key and port.in_flight after submit.',
                        'take': 'Selected job, key and sequence -> active lane; writes is the model history of selected writers.',
                        'execute': 'execute_job status and SQL task counts on both sides of the aggregate.',
                        'store': 'Atomic finished frontier before the store, value stored and immediate readback reaching that value.',
                        'finish': 'Atomic readback of order.finished with the selected key and sequence.',
                        'publish': 'Producer head advance modulo completion ring length and pre-transfer result identity.',
                        'pop': 'Consumer tail advance and ordered worker merge-list IDs after append.',
                        'empty': 'Failed pop: cached producer head compared with consumer tail for this lane.',
                        'miss': 'Ordered merge-list IDs and writer_blocked after the unsuccessful scan.',
                        'receive': 'Selected job, received frontier and remaining ordered merge-list IDs after unlink.',
                        'release': 'Held job result and measured port.in_flight after release.'},
    'sqlite_transactions': {'execute': 'execute_job key, sequence and result; SQLite task counts and ID masks at both reads -> committed and views; history records serialization only.'},
    'group_commit': {**GROUP, 'observe snapshot': 'Task mask and count from one SELECT on the observer connection, with SQLite read transaction active.'},
    'concurrent_groups': {**GROUP, 'snapshot reread': 'SQLite count inside the same R5 transaction -> samples.'},
    'admission': {'write': 'put_task return code at the contended write.',
                  'publish': 'Completion-ring producer head advance and pre-transfer identity, lane and chunk result.',
                  'receive': 'Returned lane, sequence and order.received, port and per-key balances.',
                  'close': 'Atomic port.closed after finish_submissions, with slot and byte balances.',
                  'attempt': 'Submitted job.charge at request handoff (zero denotes no handoff observed), submit result, port and per-key balances. The candidate counter is input only.',
                  'release': 'admission_sample reads port and per-key outstanding slots, writer counts and charged bytes after release.'},
    'fairness': {'refuse': 'Actual submit refusal code and port credits; retry is model history of failed offers.',
                 'enqueue': 'Request-ring producer head and port credits after submit.',
                 'visit': 'Lane, consumer tail less private list length, handler IDs and stream state; fixed batches also read producer head. Cursor and skips are model history.',
                 'receive': 'Returned lane, request ID and order.received while held by worker.',
                 'release': 'Remaining lane order.outstanding and port credits after release.',
                 'close': 'Atomic port.closed and live credits after finish_submissions.',
                 'refill': 'Gated peer request-ring head minus tail and port credits.',
                 'return': 'Return-ring head, pre-transfer chunk flag and remaining credits.'},
    'stream_return': {'exit': 'Executor took all_closed return; exits is only a model set of return events.',
                      'submit': 'Assigned request ID, pending handle and correlation, request-ring head and credits.',
                      'take': 'Selected job and request tail less remaining private lane-list length.',
                      'publish': 'Completion-ring head advance and pre-transfer result identity.',
                      'receive': 'Completion tail, pending membership and held result.',
                      'callback': 'Recipient, pending membership, stopping state, marker and both send-queue deltas.',
                      'release': 'Pending membership and size, port credits and return-ring head.',
                      'consume': 'Return-ring tail, open spool and chunk state at pop.',
                      'dispose': 'Lane streaming count and return-ring readiness after cleanup.',
                      'disconnect': 'Generation lookup after uninstall and queued frame lengths, headers and marker order before removal.',
                      'stop': 'Stopping flag and atomic port.closed after finish_submissions.',
                      'detach': 'Worker port absence, pending-map size and detached credits.',
                      'join': 'Streaming count, charged bytes, port attachment, credits and independent SQLite task IDs.'},
    'wakeup': {**WAKE, 'closed decision': 'Executor idle pass: actual all_closed and rescan decision.',
               'partial': 'Returned request or miss, remaining linked request IDs and both completion queues after receive.',
               'take': 'Selected request ID, request-ring tail and empty ring and private lane list after selection.',
               'exit': 'Executor took all_closed return; exits is only a model set of return events.'},
    'rearm': {**WAKE, 'refill': 'Replacement job.lane and job.request.request_id copied at the request push, plus port.in_flight after submit.',
              'pop': 'Consumer tail advance, pop result and request ID, ordered merge list after append or miss.',
              'deliver': 'Received request ID, remaining merge list, writer and total credits after release or miss.',
              'join': 'Thread Done and Joined flags for both lanes, merge list, charged bytes and credits after join_executor.'},
    'budget': {**PORT, 'refill': PORT_SUBMIT, 'wave': PORT_DRAIN},
    'event_loop': {**PORT, 'refill': PORT_SUBMIT, 'pre post': PORT_DRAIN + ' Pending connection descriptor at boundary.',
                   'tick': PORT_TICK, 'poll': 'ppoll revents on all three fds and both external descriptors sampled after the production reads.'},
    'starvation': {**PORT, 'submit': PORT_SUBMIT, 'pre post': PORT_DRAIN,
                   'tick': PORT_TICK + ' Per-send flags identify unfinished callbacks from earlier turns.'},
    'duplex': {'select recycle': 'duplex_event: actual CQ depths, bid, ring tail, produced, consumed and pool leases -> tx, rx, free and held.',
               'begin end': 'run_completed_callbacks wave size and remaining iterations at return to flush, with both queue depths and live leases.',
               'supply': 'Count of actual completed-queue pushes during refill, with both queue depths and pending kernel operations.',
               'rx returned': 'Selected slice at callback entry and op.bid immediately after return, before recycling, with dispatch budget and ring counters.',
               'tx': 'Individual send callback queue, lease and loop budget samples checked before replaying each consecutive run.'},
    'recovery': {'submit resubmit': 'recv_provided submission: actual handle identity, kernel, queued and live counts.',
                 'cancel': 'Target op.cancelled read inside cancel_recv_provided, with submission, kernel and live counts.',
                 'first second empty aborted ack late': 'recovery_cqe uses kernel result and bid (including real ENOBUFS, ECANCELED and ENOENT), queue depths, ring counters and leases.',
                 'callback': 'Popped completion identity compared with user data at callback entry, plus post-pop queues and buffer consumption.',
                 'retire': 'Target cancel_pending at release and live leases after recv_cancel_callback returns.',
                 'retry': 'ENOBUFS receive SQE user_data identity at enqueue, queued operation count and ring retry counter.',
                 'success error': 'Actual callback result and identity, queue depths, last class, returned buffers and leases after dispatch.'},
    'close_reuse': {'arm ready detach collect unpin ack data error physical reuse reclaim':
                    'reuse_sample: live accumulator bytes, buffered and ordinary callback depths, replacement pins, old state, FD validity, connection and I/O counts, leases and buffer recycling. Callback sites distinguish receive outcomes.'},
}

BLOCKED = {
    'sqlite_crash': 'Need the actual returned task, durable row/history/receipt changes or volatile queue reset at this cut; process death alone is not a post-state sample.',
    'sqlite_rollback': 'Need a direct post-operation reading of the staged output and writer/reader state, not a test marker or later check.',
    'sqlite_executor': 'Need the post-store frontier or queue/list ownership at the transfer, not only the job and credit sample.',
    'group_commit': 'Need group membership, durable changes or transferred result ownership at the transition; fixture frames and later reads are insufficient.',
    'concurrent_groups': 'Need live batch, spool and queue ownership at transfer; prepared fixture frames are not proof of those writes.',
    'admission': 'Need the closed bit or actual pending/posted/held ownership after the operation, not just counts.',
    'fairness': 'Need per-queue backlog, held job, cursor or closed state at the transition; visit counters alone are insufficient.',
    'stream_return': 'Need actual pending, client, spool and stop state at the handoff; synthetic frames and counts do not establish ownership.',
    'wakeup': 'Need actual queue/list or wait state at the operation. A successful write changes an observable fd, not just ghost state.',
    'rearm': 'Need the post-operation queue/list or fd state at the handoff; an event label or ID alone is insufficient.',
}
for campaign in ('budget', 'event_loop', 'starvation'):
    BLOCKED[campaign] = 'Need live list, lane and budget state at the transition; callback counts and readiness alone do not establish all writes.'


def checked_run(folder, stem, module, cfg, invariant):
    """Cross-check the TLC invocation, process outcome and runner's final receipt."""
    if not all((folder/f'{stem}.{suffix}').is_file() for suffix in ('log', 'log.run.json', 'runner', 'cfg')):
        raise ValueError(f'{stem}: missing runner receipt or configuration')
    log = receipt(folder, stem, module+'.tla', invariant)
    record = json.loads((folder/f'{stem}.log.run.json').read_text())
    args = record['command']
    reports = [json.loads(line) for line in (folder/f'{stem}.runner').read_text().splitlines()]
    # Archives can move. The paths recorded at launch must agree with one
    # another, not necessarily with the current directory of the archive.
    base = Path(args[-2]).parent / stem
    start = dict(log=str(base)+'.log', receipt=str(base)+'.log.run.json')
    if ('tlc2.TLC' not in args or args[-6:-3] != ['-dumptrace', 'json', str(base)+'.log.trace.json']
            or reports != [start, dict(start, exit_code=record['exit_code'])]
            or (folder/f'{stem}.cfg').read_text() != cfg):
        raise ValueError(f'{stem}: inconsistent runner receipt or configuration')
    return log


def checked_control(dest, stem, module, cfg, expected_wrapper, stats):
    from model_hunts import bfs_result
    checked_run(dest, stem, module, cfg, None)
    if (dest/f'{stem}.tla').read_text() != expected_wrapper:
        raise ValueError(f'{stem}: changed control projection')
    try:
        actual = bfs_result(dest/f'{module}.tla', cfg, dest/f'{stem}.log', stem, None, 0)
    except RuntimeError as error:
        raise ValueError(f'{stem}: incomplete control search') from error
    if actual != stats or actual['distinct'] < 1:
        raise ValueError(f'{stem}: inconsistent control statistics')


def connected(folder, stem, module, action):
    trace = json.loads((folder/f'{stem}.log.trace.json').read_text())['counterexample']
    states, edges = trace['state'], trace.get('action')
    if not edges or len(states) != len(edges)+1:
        raise ValueError(f'{stem}: incomplete counterexample')
    for i, (left, step, right) in enumerate(edges):
        expected = action(i) if callable(action) else action
        if (left != states[i] or right != states[i+1] or left[0] != i+1 or right[0] != i+2
                or step['name'] != expected or step['location']['module'] != module):
            raise ValueError(f'{stem}: disconnected or wrong transition at {i+1}')
    return [s for _, s in states]


def endpoints(name, mode, first, last):
    """Check model start markers and Done separately from exhausting the trace."""
    a, b = first.get('s', first), last.get('s', last)
    if name == 'sqlite_transactions':
        return not a['history'] and set(b['history']) == {1, 2, 3, 4} and a['trial'] == b['trial'] == 0
    if name == 'sqlite_executor':
        return (a['phase'] == ['new']*4 and b['phase'] == ['done']*4
                and b['credits'] == 0 and len(b['delivered']) == 4)
    if name == 'stream_return':
        return not a['joined'] and b['joined'] and not b['credits'] and set(b['phase']) == {'done'}
    if name == 'sqlite_crash':
        return a['phase'] == 'ready' and b['phase'] == 'done'
    if name == 'recovery':
        return not a['done'] and 5 in b['done'] and not b['live']
    if name == 'duplex':
        return (first['turn'] == 1 and last['turn'] > 16 and b['phase'] == 'fill'
                and not b['rx'] and not b['tx'] and b['free'] == [0, 1] and b['held'] == 2)
    if name in ('budget', 'rearm'):
        return a['pc'] == ('new' if name == 'budget' else 'drain') and b['pc'] == 'done'
    if name in ('event_loop', 'starvation'):
        if a['d']['pc'] != 'new' or b['d']['pc'] != 'done':
            return False
        if name == 'event_loop':
            return b['l']['phase'] == 'end'
        return b['turn'] == 18 and not b['x']['carry'] and b['sent'] == 16384 and b['d']['released'] == 63+15*(mode+1)
    if a['checked'] is not False or b['checked'] is not True:
        return False
    if name == 'admission':
        return not b['slots'] and not b['bytes']
    if name == 'fairness':
        return not any(b['q']) and not b['spool']
    if name == 'group_commit':
        return b['writer'] == 'idle' and b['reader'] == 'done'
    if name == 'concurrent_groups':
        return b['writer'] == 'idle' and not b['reader'] and not b['credits']
    return name in ('close_reuse', 'sqlite_rollback', 'wakeup')


def accepted(name, mode, folder, case, label, logs, fields):
    """Join raw owner events to the exact positive search and temporal replay."""
    search = folder / f'Search_{label}'
    trace = folder / f'Trace_{label}'
    common = ROOT/'test/model_check/sqlite_executor/spec'
    cfg = (common/'Search.cfg').read_text().replace('Mode = 0', f'Mode = {mode}')
    search_log = checked_run(folder, search.name, 'Trace', cfg, 'NoMatch')
    cfg = (common/'Trace.cfg').read_text().replace('Mode = 0', f'Mode = {mode}')
    if mode == HUNTS[name][0]:
        cfg += '\nPROPERTY TriggerReached\n'
    replay = checked_run(folder, trace.name, 'Audit', cfg, None)
    for stem in (search, trace):
        recorded = [json.loads(line) for line in stem.with_suffix('.ndjson').read_text().splitlines()]
        if json.dumps(logs, sort_keys=True) != json.dumps(recorded, sort_keys=True):
            raise ValueError(f'{label}: replay differs from emitted events')
    tx = name == 'sqlite_transactions'
    states = connected(folder, search.name, 'Trace', 'Consume' if tx else 'Advance')
    # The trace module binds Advance to Witness and requires <>Complete.
    # Reconstruct that module, including sensitivity assertions, but not the
    # independent hunt expression (it can differ across archived revisions).
    spec = common.parent.parent/name/'spec' if tx else common
    counts = {}
    for lane in logs:
        for event in lane:
            op = event['op']
            if op not in fields or not (fields[op] | {'job'}) <= event.keys():
                raise ValueError(f'{label}: missing fields for {op}')
            counts[op] = counts.get(op, 0)+1
    if not counts or counts != case['actions']:
        raise ValueError(f'{label}: replay counts differ from emitted events')
    source = (spec/'Trace.tla').read_text().replace('MODULE Trace', 'MODULE Audit')
    anchor = '    /\\ Matches(t,e,j)'
    source = source.replace(anchor, anchor+'\n'+sensitivity(name, logs))
    archived = (folder/'Audit.tla').read_text()
    stats = case.get('replay')
    if (source != re.sub(r'^TriggerReached == <>\(.*\)\n', '', archived, flags=re.M)
            or not stats or stats not in replay.splitlines()
            or f', {len(states):,} distinct states found, 0 states left on queue.' not in stats
            or f'The depth of the complete state graph search is {len(states)}.' not in replay
            or 'Finished checking temporal properties' not in replay):
        raise ValueError(f'{label}: incomplete temporal replay or altered witness consumer')
    # A witness advances one owner's cursor by one on every transition.
    pc = [1] * len(logs)
    witness = [json.loads(line) for line in search.with_suffix('.witness.ndjson').read_text().splitlines()]
    printed = [list(map(int, row.split(','))) for row in re.findall(r'^/\\ pc = <<([\d, ]+)>>$', search_log, re.M)]
    if [pc, *witness] != [s['pc'] for s in states] or printed != [pc, *witness]:
        raise ValueError(f'{label}: incomplete replay witness or search mismatch')
    for after in witness:
        delta = [b-a for a, b in zip(pc, after, strict=True)]
        if any(type(x) is not int for x in after) or delta.count(1) != 1 or delta.count(0) != len(pc)-1:
            raise ValueError(f'{label}: invalid replay cursor')
        pc = after
    if pc != [len(lane)+1 for lane in logs] or not endpoints(name, mode, states[0], states[-1]):
        raise ValueError(f'{label}: incomplete replay witness')
    for stem in (search, trace):
        inputs = [stem.with_suffix('.ndjson'), stem.with_suffix('.log.run.json')]
        if stem == trace:
            inputs.append(search.with_suffix('.witness.ndjson'))
        recorded = json.loads(stem.with_suffix('.inputs.json').read_text())
        if recorded != {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in inputs}:
            raise ValueError(f'{label}: changed TLC inputs or receipt')
    return counts


def linux(name, child, dest):
    fields = inventory(name)
    paths = {op: [] for op in fields}
    readings = {op: source for ops, source in READINGS[name].items() for op in ops.split()}
    if not readings.keys() <= fields.keys():
        raise ValueError(f'{name}: stale provenance mapping')
    labels = list(enumerate(CASES[name]))
    if name in CONTENTION:
        labels.extend(contention_cases(name))
    for trial, (mode, label) in enumerate(labels):
        # Never accept arbitrary extra keys, counterfactuals, mutant traces or
        # archived rechecks supplied in the child as fresh fixture evidence.
        if label not in child['cases']:
            continue
        logs, _ = merge(dest/'traces', trial, name)
        observed = accepted(name, mode, dest, child['cases'][label], label, logs, fields)
        if name == 'sqlite_crash':
            import crash_probes
            crash_probes.audit(dest/'traces', trial)
        for op in observed:
            paths[op].append(f'Trace_{label}.ndjson')
        if name == 'sqlite_executor' and label in TRANSACTIONS:
            tx = 'sqlite_transactions'
            accepted(tx, TRANSACTIONS.index(label), dest/'transactions', child['transactions']['cases'][label], label,
                     transaction_logs(logs), inventory(tx))
            paths.setdefault('transactions.execute', []).append(f'transactions/Trace_{label}.ndjson')
    if name == 'sqlite_executor':
        paths.setdefault('transactions.execute', [])
        fields['transactions.execute'] = inventory('sqlite_transactions')['execute']
        readings['transactions.execute'] = READINGS['sqlite_transactions']['execute']
    for op, traces in paths.items():
        area = 'sqlite_transactions' if op == 'transactions.execute' else name
        row = dict(fields=sorted(fields[op]), traces=traces,
                   instrumentation=f'test/model_check/{area}/spec/instrumentation-spec.md')
        if op in LINUX_EXCLUDED:
            row.update(status='excluded', reason=LINUX_EXCLUDED[op])
        elif op in readings and traces:
            event_only = op in ('seal', 'exit')
            if event_only == bool(fields[op]):
                raise ValueError(f'{name}/{op}: review changed observation inventory')
            row.update(status='event only' if event_only else 'covered', source=readings[op])
        else:
            reason = BLOCKED[name] if traces else 'No accepted positive trace emitted this action.'
            row.update(status='not covered', reason=reason)
        yield op, row


def application_path(dest, stem, evidence, module, data):
    cfg = 'INIT Start\nNEXT Step\nINVARIANT Missing\n'
    checked_run(dest, stem, module, cfg, 'Missing')
    states = connected(dest, stem, module, 'Match' if module == 'Trace' else 'Step')
    wrapper = (dest/f'{stem}.tla').read_text()
    # Check the actual matching guard and completion property, not a data
    # substring that would also survive replacing Missing with FALSE.
    campaign = 'retained' if module == 'Trace' else module.removesuffix('Trace').lower()
    if stem in ('commit1', 'commit2'):
        campaign = 'monitor'
    source = (ROOT/f'test/run_{campaign}_model.py').read_text()
    template, = re.findall(rf"rf'''(---- MODULE {module} ----\n.*?)'''", source, re.S)
    if module == 'Trace':
        expected = template.replace('{log}', '<<'+data+'>>')
        if campaign == 'monitor':
            expected = expected.replace('{module}', 'MonitorCommit').replace('{schedule}', 'TRUE')
    else:
        expected = template.replace('{values}' if campaign in ('graph', 'cascade', 'optimistic') else '{data}', data)
    if (evidence.get('invariant') != 'Missing' or evidence.get('witness_steps') != len(states)-1
            or wrapper != expected):
        raise ValueError(f'{stem}: incomplete or different baseline projection')
    return states


def written_events(name, states, logs):
    """Bind each raw vector to the matching Obs' on its consuming Step edge."""
    guarded = name == 'guarded'
    initial = states[0]['s']
    if not logs or initial['phase'] != 0 or len(states) != sum(map(len, logs))+len(logs):
        raise ValueError(f'{name}: incomplete write witness')
    offset = 0
    for i, log in enumerate(logs, 1):
        start = states[offset]
        if start['i'] != i or start['s'] != initial or (guarded and start['j'] != 1):
            raise ValueError(f'{name}: invalid history reset at {i}')
        for j, event in enumerate(log, 1):
            before = states[offset]['s']
            offset += 1
            after = states[offset]
            s = after['s']
            if guarded:
                # First, three Contends, optional Fresh (only if still live), Replay.
                phase = before['phase']+1
                if phase == 5 and not before['rev']:
                    phase = 6
                observed = [s['kind'], s['pair'], s['winner'], s['phase'], s['ok']]
                if phase != 1 or len(event) != 5:
                    observed += [s['value'], s['history'], *(int(k in s['receipts']) for k in (1, 2, 3)),
                                 s['extra'], s['rev']]
                if after['j'] != j+1 or (phase == 6 and before['rev'] != 0):
                    raise ValueError(f'{name}: invalid action at {i}/{j}')
            else:
                phase = j
                observed = [s['mode'], s['actor'], s['ok'],
                            *(s['row'][k] for k in ('name', 'body', 'color', 'priority', 'status')), s['commits']]
            if after['i'] != i or s['phase'] != phase or observed != event:
                raise ValueError(f'{name}: wrong consuming step at {i}/{j}')
        if states[offset]['s']['phase'] != (6 if guarded else 2):
            raise ValueError(f'{name}: unfinished history {i}')
        offset += 1  # reset edge between histories


def writes(name, child, dest):
    """Only credit operations with an actual correlated response and DB read.

    Rebuild the compared vectors from the raw observations, not TLC state.
    The witness certifies consumption, never supplies a field.
    """
    from run_browser_recovery import vector
    from run_guarded_model import project as guarded
    from run_unversioned_model import project as unversioned

    stem, project = ('guarded', guarded) if name == 'guarded' else ('baseline', unversioned)
    rows = json.loads((dest/'baseline.json').read_text())
    logs = [project(r) for r in rows]
    data = ',\n'.join('<<'+','.join(map(vector, case))+'>>' for case in logs)
    states = application_path(dest, stem, child['replay'], name.title()+'Trace', data)
    if len(logs) != child['histories']:
        raise ValueError(f'{name}: incomplete or different baseline projection')
    written_events(name, states, logs)
    result = {}
    for i, (row, log) in enumerate(zip(rows, logs)):
        if name == 'guarded':
            # Skip race snapshots and lossy revision bucketing of live rows.
            # A real deletion makes the absent target directly observable.
            if row['order'] == 'race':
                continue
            for event in log:
                if event[-1] != 0:
                    continue
                action = {1: 'First', 2: 'Contend', 3: 'Contend', 4: 'Contend', 5: 'Fresh', 6: 'Replay'}[event[3]]
                result.setdefault('Guarded.'+action, dict(status='covered',
                    source='run_guarded_model.project: CLI reply and immediate SQLite read after deletion; absent row, history, receipt IDs and leaked records. Phase is schedule only.',
                    fields='ok value rev history receipts extra'.split(), traces=[f'baseline.json[{i}] phase {event[3]}']))
        elif row['mode'] == 1:
            # Full task rows, no placeholders for missing document fields.
            result.setdefault('Unversioned.Write', dict(status='covered',
                source='run_unversioned_model.project: correlated frames, SQLite middle/end task fields and history length. Mode and actor are inputs; phase is schedule only.',
                fields='ok name body color priority status commits'.split(), traces=[f'baseline.json[{i}]']))
    return result


def optimistic(child, dest):
    from run_browser_recovery import vector
    from run_optimistic_model import competition, editor, history

    rows = json.loads((dest/'baseline.json').read_text())[:8]
    if ([r.get('mode', r.get('order')) for r in rows] !=
            ['body','format','metadata','late','first','second','race','delayed'] or child['histories'] != len(rows)):
        raise ValueError('optimistic: missing schedules')
    logs = [editor(r) if 'mode' in r else competition(r) for r in rows]
    data = ',\n'.join('<<'+','.join(map(vector, log))+'>>' for log in logs)
    states = application_path(dest, 'optimistic', child['replay'], 'OptimisticTrace', data)
    if len(states) != len(rows)+sum(map(len, logs)):
        raise ValueError('optimistic: incomplete replay')
    result = {}
    offset = 0
    for i, (row, log) in enumerate(zip(rows, logs), 1):
        seed = row['seed']
        if (seed['body'] != 'Original' or seed['preview'] != {'title':'Plan','format':'markdown'} or
                seed['history'] != history(seed['id']) or seed['receipts'] or
                states[offset] != dict(i=i, j=1, s=states[0]['s']) or states[offset]['s']['phase'] != 0):
            raise ValueError('optimistic: wrong initial observation')
        for j, event in enumerate(log, 2):
            offset += 1
            step = states[offset]
            s = step['s']
            n = event[0]
            observed = [n, *{1:[s['mode']], 2:[s['sent']], 3:[s['winner']]}.get(n, []), s['ok']]
            if n == 2:
                observed.append(s['dirty'])
            if not (n == 3 and row['order'] == 'race'):
                observed.extend([s['rev'], s['body'], s['html'], *(int(k in s['receipts']) for k in (1,2,3))])
            if (step['i'] != i or step['j'] != j or s['event'] != n or s['phase'] != (1,5,2,3,4,6,5)[n-1]
                    or observed != event):
                raise ValueError(f'optimistic: wrong consuming step at {i}/{j}')
            if row.get('order') == 'race':
                continue
            op = 'Optimistic.'+('Peer','Save','First','Second','Retry','Merge','Replay')[n-1]
            fields = ['ok','rev','body','html','receipts']
            if n == 2:
                fields += ['sent','dirty']
            if n == 3:
                fields.append('winner')
            reading = result.setdefault(op, dict(status='covered', fields=fields, traces=[],
                source='optimistic.mjs: correlated browser outcome and SQLite payload, format, revision rank and receipt identities after each ordered operation. Save also checks the sent guard and editor dirty state.'))
            reading['traces'].append(f'baseline.json[{i-1}] event {n}')
        offset += 1
    return result


def retained_controls(child, dest):
    from run_browser_recovery import vector
    from run_retained_model import controls

    for run in range(1, 9):
        events = json.loads((dest/f'chat{run}.json').read_text())
        data = ','.join(map(vector, events))
        wrapper = (dest/f'chat{run}.tla').read_text()
        for kind, changed in controls(dest, run, events).items():
            stem = f'{kind}{run}'
            checked_control(dest, stem, 'Trace', 'INIT Start\nNEXT Step\nINVARIANT Missing\n',
                            wrapper.replace(data, ','.join(map(vector, changed))), child['negative'][stem])


def retained(child, dest):
    """Use decoded frames and the measured process exit, not silent WAL steps."""
    from run_browser_recovery import vector

    result = {}
    for label, evidence in child['replays'].items():
        if not re.fullmatch('chat[1-8]', label):
            continue
        events = json.loads((dest/f'{label}.json').read_text())
        data = ','.join(map(vector, events))
        states = application_path(dest, label, evidence, 'Trace', data)
        run = int(label[-1])
        if (not events or events[0] != [0, run] or states[0]['cursor'] != 0 or states[0]['s']['pc'] != 'start'
                or states[-1]['cursor'] != len(events) or states[-1]['s']['pc'] != 'done'):
            raise ValueError(f'{label}: incomplete retained replay')
        for left, right in zip(states, states[1:]):
            i = left['cursor']
            before, after = left['s'], right['s']
            event = after['event']
            if (after['run'] != run or right['cursor'] != i+bool(event)
                    or (event and (i >= len(events) or event != events[i]))):
                raise ValueError(f'{label}: wrong consuming step at {i}')
            if not event:
                continue
            if event[:2] in ([1, 11], [1, 15]):
                action = 'Primary' if event[1] == 11 else 'Follower'
                next_pc = {3: 'restart', 4: 'followerPage', 5: 'append', 6: 'hold', 7: 'peer', 8: 'hold'}
                boundary = ('ack', next_pc.get(run)) if action == 'Primary' else ('follower', 'ack')
                if ((before['pc'], after['pc']) != boundary or event[2:] != [1]
                        or (action == 'Follower' and run != 4) or set(after['acked']) != set(before['acked']) | {1}):
                    raise ValueError(f'{label}: wrong {action} edge at {i}')
                fields = ['ClientReqID', 'AssignedSeq']
                source = 'test/e2e/retained_model_test.go: decoded ACK identity and sequence; acked is the model history of these frames.'
            elif run == 5 and event[:2] == [2, 0] and before['pc'] != 'snapshot':
                # Only complete history replies. Release and Snapshot also
                # return pages but change an unobserved pin on the same edge.
                target = {'page': 'retry', 'verify': 'observer', 'observer': 'broadcasts',
                          'short': 'expand', 'long': 'done'}
                rows = before['rows']
                sequences = list(range(len(rows), before['floor'], -1))
                if (target.get(before['pc']) != after['pc'] or event[2] != before['synced']
                        or event[3::2] != sequences or event[4::2] != [rows[n-1] for n in sequences]
                        or after != dict(before, pc=after['pc'], event=event)):
                    raise ValueError(f'{label}: wrong ReadBack edge at {i}')
                action, fields = 'ReadBack', ['HighWaterSeq', 'Sequence', 'ClientMessageID']
                source = 'test/e2e/retained_model_test.go page: correlated full history, decoded high water and ordered message identities before and after retention.'
            elif event in ([4, 81], [4, 82]):
                if before['pc'] != 'exit' or after['pc'] != 'restart' or event[1] != 80+run:
                    raise ValueError(f'{label}: wrong Exit edge at {i}')
                action, fields = 'Exit', ['ExitCode']
                source = 'run_retained_model.observe injects os.exit at the WAL cut; the Go parent records ProcessState.ExitCode.'
            else:
                continue
            row = result.setdefault('Retained.'+action, dict(status='covered', fields=fields, source=source, traces=[]))
            row['traces'].append(f'{label}.json[{i}]')
    return result


def monitor_commit(child, dest):
    """The two SELECTs are observations. Neither observes the commit itself."""
    from run_browser_recovery import vector

    result = {}
    for phase in (1, 2):
        label = f'commit{phase}'
        events = json.loads((dest/f'{label}.json').read_text())
        states = application_path(dest, label, child['replays'][label], 'Trace', ','.join(map(vector, events)))
        if (len(events) != 4 or events[0] != [0, phase] or [s['cursor'] for s in states] != list(range(5))
                or [s['s']['pc'] for s in states] != ['start', 'inspect', 'retry', 'verify', 'done']
                or [s['s']['event'] for s in states[1:]] != events
                or any(s['s']['phase'] != phase for s in states[1:])
                or events[2] != [2, 1, phase-1] or states[3]['s']['replay'] != events[2][2]):
            raise ValueError(f'{label}: wrong commit replay')
        for index, action in ((1, 'Inspect'), (3, 'Verify')):
            before, after = states[index]['s'], states[index+1]['s']
            if (events[index] != [index, *before['rows']] or len(before['rows']) != 6
                    or after != dict(before, pc=after['pc'], event=events[index])):
                raise ValueError(f'{label}: wrong {action} edge')
            row = result.setdefault('MonitorCommit.'+action, dict(status='covered', traces=[],
                fields='runs instances episodes incidents deliveries snapshots'.split(),
                source='test/e2e/monitor_commit_test.go snapshot: six SQLite row counts in one read transaction after restart or after the retry reply.'))
            row['traces'].append(f'{label}.json[{index}]')
    return result


def cascade_apply(view, event):
    # The same projection is updated during staging and client dispatch.
    v = view.copy()
    if event == 1:
        if v[1]:
            v[15] = 1
    elif event == 2:
        if v[14]:
            v[16] = 1
    elif event == 3:
        v[7] = 1
    else:
        clear = {4: (3,8,9), 5: (4,10,11), 6: (16,), 7: (14,), 8: (2,13), 9: (1,12,15),
                 10: (0,3,8,9), 11: (0,6,7), 12: (1,2,3,4,8,9,10,11,12,13,14)}
        for index in clear[event]:
            v[index] = 0
    return v


def cascade_transition(before, s):
    phase, event, out = before['phase'], s['event'], before['out']
    if phase == 0:
        if before['pending']:
            head, *pending = before['pending']
            skip = head == 4 and before['who'] == 2 and not before['tx']
            expected = dict(before, pending=pending, staged=cascade_apply(before['staged'], head),
                            out=out if skip else out+[head])
            if not same_state(s, expected):
                raise ValueError('cascade: wrong stage')
            return [14, head, len(s['out'])]
        rollback = before['tx'] == 2
        db = before['db' if rollback else 'staged']
        published = [] if rollback else out[2:]+[1,2] if before['late'] else out
        if not same_state(s, dict(before, phase=1, db=db, out=published)):
            raise ValueError('cascade: wrong publication')
        return [15, len(published), db[0], db[7], sum(db[k] for k in (5,1,2,14,16)), db[3]+db[4]]
    if 1 <= event <= 10 and phase == 1 and out[:1] == [event]:
        expected = dict(before, event=event, out=out[1:], v=cascade_apply(before['v'], event))
    elif event == 11 and phase == 1 and before['who'] == 1 and not before['k']:
        expected = dict(before, event=11, phase=2, out=[], v=cascade_apply(before['v'], 11))
    elif event == 12 and phase == 2:
        expected = dict(before, event=12, phase=3, v=cascade_apply(before['v'], 12))
    elif event == 13 and phase == 3:
        view = before['db'].copy()
        view[14] = view[14] or before['v'][14]
        expected = dict(before, event=13, phase=4, v=view)
    else:
        raise ValueError('cascade: wrong delivery or reconnect phase')
    if not same_state(s, expected):
        raise ValueError('cascade: wrong delivery or reconnect phase')
    return [event, *s['v']] + (before['v'] if event <= 11 else [])


def browser_events(name, states, logs):
    """Only credit cursor advances, never incidental reads or unprobed single writes."""
    graph = name == 'graph'
    offset = 0
    for i, log in enumerate(logs, 1):
        j = 1 if graph else 2
        if offset >= len(states):
            raise ValueError(f'{name}: missing history {i}')
        start = states[offset]
        s = start['s']
        if graph:
            live = [2,1,1,1,1,1,1]
            seed = dict(op=log[0][0], a=[1,0,0,0,0,0,1], b=live, db=live, pending=[1,2,3],
                        remote=False, event=0, reply=0, dead=[], cut=0)
        else:
            tx, k, who, late = log[0]
            live = [1,1,1,1,1,1,1,0,1,1,1,1,1,1,1,0,0]
            plan = ([3] if tx else [1,2][:k])+[4,5]+([6] if k == 2 else [])+[7,8,9,10]
            seed = dict(tx=tx, k=k, who=who, late=late, pending=plan, out=[], db=live, staged=live, v=live, phase=0, event=0)
        if not same_state(start, dict(i=i, j=j, s=seed)):
            raise ValueError(f'{name}: wrong history start at {i}')
        offset += 1
        while offset < len(states) and states[offset]['i'] == i:
            step = states[offset]
            offset += 1
            before, s = s, step['s']
            event = s['event']
            if graph and event == 5 and step['j'] == j:
                a = before['a']
                r, c, e = s['a'][0], s['a'][1], s['a'][3]
                if (not same_state(step, dict(i=i, j=j, s=s)) or j >= len(log)
                        or not (j == 1 or log[j-1][1] == 4 or log[j-2][1] == 4)
                        or any(type(value) is not int for value in (r, c, e))
                        or before['dead'] or a == before['db'] or r not in (a[0], before['db'][0])
                        or c not in (a[1], 1) or e not in (a[3], 1)
                        or not same_state(s, dict(before, event=5, reply=0, a=[r,c,c,e,e,e,1]))):
                    raise ValueError(f'graph: wrong silent read at {i}/{j}')
                continue
            if not graph:
                observed = cascade_transition(before, s)
                if before['phase'] == 0 and before['tx'] == 0:
                    if not same_state(step, dict(i=i, j=j, s=s)):
                        raise ValueError(f'cascade: wrong silent cursor at {i}/{j}')
                    continue
            if not same_state(step, dict(i=i, j=j+1, s=s)):
                raise ValueError(f'{name}: wrong cursor at {i}/{j}')
            if graph:
                observed = [s['op'], event, s['reply'], *s['a']]
                if event == 4:
                    deleted = before['op'] == 2
                    db = [0,0,0,0,0,0,1] if deleted else [3,1,1,1,1,1,1]
                    expected = dict(before, remote=True, event=4, reply=0, cut=3-len(before['pending']),
                                    dead=[1,2,3] if deleted else [], b=db, db=db,
                                    a=db if deleted else [3, *before['a'][1:]])
                    if before['remote'] or not same_state(s, expected):
                        raise ValueError(f'graph: wrong remote edge at {i}/{j}')
                    observed += [*s['b'], *(int(k in s['dead']) for k in (1,2,3)),
                                 s['db'][0], s['db'][1], s['db'][3], *before['a'], *before['b']]
                elif event == 5:
                    if (before['dead'] or before['a'] == before['db'] or before['a'] == s['a'] or
                            not same_state(s, dict(before, event=5, reply=0, a=[before['a'][0], 1, 1, *before['a'][3:]]))):
                        raise ValueError(f'graph: wrong child read at {i}/{j}')
                    observed.extend(before['a'])
                else:
                    if event not in (1,2,3) or event not in before['pending']:
                        raise ValueError(f'graph: wrong pending RPCs at {i}/{j}')
                    cache = before['a'].copy()
                    if event not in before['dead']:
                        if event == 1:
                            cache[0] = max(2, cache[0])
                        elif event == 2:
                            cache[1:3] = [1,1]
                        else:
                            cache[3:6] = [1,1,1]
                    reply = 0 if event in before['dead'] else cache[0] if event == 1 else 1
                    if not same_state(s, dict(before, event=event, reply=reply, a=cache,
                                              pending=[k for k in before['pending'] if k != event])):
                        raise ValueError(f'graph: wrong ACK at {i}/{j}')
                    observed.extend(before['a'])
                    observed.extend(int(k in s['pending']) for k in (1, 2, 3))
            if j >= len(log) or not same_state(observed, log[j-1]):
                raise ValueError(f'{name}: wrong consuming step at {i}/{j}')
            yield i-1, log[j-1]
            j += 1
        if graph:
            done = s['remote'] and not s['pending']
            final = [s['cut'], *s['a'], *s['b'], *s['db']]
        else:
            done = s['phase'] == 4 or (s['phase'] == 1 and not s['out'])
            db = s['db']
            final = [*s['v'], db[0], db[7], sum(db[k] for k in (5, 1, 2, 14, 16)), db[3]+db[4]]
        if not done or j != len(log) or not same_state(final, log[-1]):
            raise ValueError(f'{name}: incomplete history at {i}')
    if offset != len(states):
        raise ValueError(f'{name}: trailing history')


def browser_controls(name, child, dest, logs, data):
    from run_browser_recovery import vector
    from run_graph_model import controls as graph_controls
    from run_cascade_model import controls as cascade_controls

    generate = graph_controls if name == 'graph' else cascade_controls
    if len(logs) != (8 if name == 'graph' else 28):
        raise ValueError(f'{name}: incomplete control schedules')
    expected = dict(generate(logs))
    if expected.keys() != child.get('negative', {}).keys():
        raise ValueError(f'{name}: missing or unexpected control results')
    # application_path already checked the entire baseline wrapper against source.
    wrapper = (dest/f'{name}.tla').read_text()
    for stem, wrong in expected.items():
        projection = '<<'+','.join(map(vector, wrong))+'>>'
        if not (dest/f'{stem}.tla').is_file():
            raise ValueError(f'{stem}: missing control projection')
        stats = child['negative'][stem]
        if (not isinstance(stats, dict) or stats.get('exhausted') is not True
                or any(type(stats.get(k)) is not int for k in ('distinct', 'depth'))):
            raise ValueError(f'{stem}: invalid control statistics')
        checked_control(dest, stem, name.title()+'Trace', 'INIT Start\nNEXT Step\nINVARIANT Missing\n',
                        wrapper.replace(data, projection), stats)


def browser_graph(name, child, dest):
    from run_browser_recovery import vector
    import run_graph_model
    import run_cascade_model

    raw = json.loads((dest/'traces.json').read_text())
    rows = json.loads((dest/'observed.json').read_text())
    graph = name == 'graph'
    # The graph race has a separate interval witness, not this baseline.
    if graph:
        raw, rows = raw[:-1], rows[:-1]
    added = ('db', 'history') if graph else ('tasks', 'assets', 'edges', 'history')
    if len(rows) != child['histories'] or any(
            row != dict(trace, **{k: row[k] for k in added}) for trace, row in zip(raw, rows, strict=True)):
        raise ValueError(f'{name}: changed browser observations')
    if graph:
        logs = list(map(run_graph_model.observations, rows))
    else:
        samples = run_cascade_model.batch_samples(dest, rows)
        logs = [log for row in rows for log in run_cascade_model.observations(row, samples)]
        if len(logs) != child['projections'] or any(r.get('atReady') != r.get('offline') for r in raw):
            raise ValueError('cascade: changed reconnect observations')
    data = (',' if graph else ',\n').join('<<'+','.join(map(vector, log))+'>>' for log in logs)
    states = application_path(dest, name, child['replay'], name.title()+'Trace', data)
    browser_controls(name, child, dest, logs, data)
    result = {}
    frame_index = {}
    for index, reading in browser_events(name, states, logs):
        event = reading[1] if graph else reading[0]
        if graph and event in (1, 2, 3):
            row = result.setdefault('Graph.Ack', dict(status='covered', traces=[],
                fields='reply pending rootRevision child commentCount edge sourceIndex targetIndex other'.split(),
                source='graph.mjs release: correlated callback, asset/edge RPC map membership, cache and both adjacency indexes immediately after dispatch.'))
            row['traces'].append(f'traces.json[{index}].steps[{event-1}]')
        elif graph:
            action, key = ('Read', 'read') if event == 5 else ('Remote', 'remoteSamples')
            row = result.setdefault('Graph.'+action, dict(status='covered', traces=[],
                fields=('child commentCount' if event == 5 else 'rootRevision child commentCount edge sourceIndex targetIndex other peer dead db').split(),
                source=('graph.mjs: full child read callback and cache around the correlated dispatch.' if event == 5 else
                        'graph.mjs: folded mutation, broadcasts and reply. Matches cache boundaries, writer deletion markers and a post-dispatch SQLite snapshot, not intermediate states or commit timing.')))
            row['traces'].append(f'traces.json[{index}].{key}')
            if event == 4:
                row['traces'].append(f'traces.json[{index}].remoteDb')
        elif event in (14, 15):
            if index % 2:  # one physical transaction, replayed once per recipient
                continue
            action = 'Stage' if event == 14 else 'Publish'
            row = result.setdefault('Cascade.'+action, dict(status='covered', traces=[],
                fields=('opcode entity audience outputCount' if event == 14 else 'broadcasts tasks changed assets edges').split(),
                source=('run_cascade_model.instrument: serialized CLI batch frames inside the transaction.' if event == 14 else
                        'run_cascade_model.instrument: subscriber queue and SQL counts after outer commit, before completion handoff.')))
            row['traces'].append(f"fixture.log:{raw[index//2]['workspace']}:{action.lower()}:{reading[-1] if event == 14 else reading[1]}")
        else:
            if event <= 10:
                position = frame_index.get(index, 0)
                frame_index[index] = position+1
                action, key = 'Deliver', ('b' if index%2 else 'a')+f'.frames[{position}]'
            else:
                action, key = {11:('Close','offline'), 12:('Ready','initial'), 13:('Reload','reloaded')}[event]
                if index % 2 or raw[index//2][key] != reading[1:18]:
                    raise ValueError('cascade: wrong reconnect client')
            row = result.setdefault('Cascade.'+action, dict(status='covered', traces=[],
                fields=('root parent child direct deep peer control changed directRoot directPeer deepPeer deepChild '
                        'rootComments parentComments document edited documentComments').split(),
                source='cascade.mjs observe: task and asset maps, edge map, endpoint memberships and comment counts at dispatch, socket close, session initialization or explicit read completion.'))
            row['traces'].append(f'traces.json[{index//2}].{key}')
    return result


def same_state(actual, expected):
    # TLC booleans and integer flags are distinct even when Python equates them.
    return json.dumps(actual, sort_keys=True) == json.dumps(expected, sort_keys=True)


def envelope(child, dest):
    from run_envelope_model import OPS, controls, measurements, vector
    rows = list(measurements(dest))
    data = ',\n'.join(map(vector, rows))
    path = application_path(dest, 'baseline', child['replay'], 'EnvelopeTrace', data)
    wrapper = (dest/'baseline.tla').read_text()
    for stem, bad in controls(rows):
        checked_control(dest, stem, 'EnvelopeTrace', 'INIT Start\nNEXT Step\nINVARIANT Missing\n',
                        wrapper.replace(data, ',\n'.join(map(vector, bad))), child['negative'][stem])
    initial = dict(rev=[2,2], files=[], receipts={str(op):0 for op in OPS}, history=2, op=0, attempt=0, reply=0)
    if not same_state(path[0], dict(i=0, s=initial)):
        raise ValueError('wrong envelope cursor or seed')
    for index, (row, node) in enumerate(zip(rows, path[1:], strict=True), 1):
        rev, receipts = row[8:10], row[12:]
        files = [d for d in (1,2) if row[9+d]]
        expected = dict(op=row[0], attempt=row[1], reply=row[2], history=row[6], rev=rev,
                        files=files, receipts=dict(zip(map(str, OPS), receipts, strict=True)))
        if (row[3:6] != [*(int(v>0) for v in rev),len(files)] or row[7] != sum(v>0 for v in receipts)
                or not same_state(node, dict(i=index, s=expected))):
            raise ValueError(f'envelope: wrong disk reading at {index}')
    return {'Envelope.Attempt': dict(status='covered', traces=['envelope.json','envelope-disk.json'],
            fields=['op','attempt','reply','rev','files','history','receipts'],
            source='test/e2e/operation_test.go TestGuardedEnvelope: correlated replies, sent guards and SQLite identities after each attempt.')}


def boundary(child, dest):
    from run_boundary_model import CUTS, ORDERS, controls, observations, vector
    rows = json.loads((dest/'baseline.json').read_text())
    if [(r['cut'],r['order']) for r in rows] != [(c,o) for c in CUTS for o in ORDERS]+[('after','middle'),('after','stale')]:
        raise ValueError('missing boundary schedules')
    logs = list(map(observations, rows))
    data = ',\n'.join('<<'+','.join(map(vector,log))+'>>' for log in logs)
    path = application_path(dest, 'boundary', child['replay'], 'BoundaryTrace', data)
    wrapper = (dest/'boundary.tla').read_text()
    mutant, = json.loads((dest/'mutant.json').read_text())
    duplicate = observations(mutant, True)
    if duplicate[:3] != logs[6][:3] or duplicate[-1] != [2,2,3,2,3,2,3,2,2,3,2]:
        raise ValueError('missing duplicate write')
    for stem, bad in [*controls(logs), ('different_key', duplicate)]:
        stats = child['client_mutant'] if stem == 'different_key' else child['negative'][stem]
        checked_control(dest, stem, 'BoundaryTrace', 'INIT Start\nNEXT Step\nINVARIANT Missing\n',
                        wrapper.replace(data, '<<'+','.join(map(vector, bad))+'>>'), stats)
    result = {}
    fields = {1: ('Cut','cut ack db receipt history'), 2: ('Complete','db receipt history broadcasts'),
              3: ('Peer','db history broadcasts peer middle'), 4: ('Retry','retry db receipt history broadcasts refresh'),
              5: ('Read','raw refresh'), 6: ('Conflict','conflict')}
    offset = 0
    initial = dict(phase=0, cut=0, db=1, receipt=0, history=[], broadcasts=[], ack=0,
                   peer=False, retry=0, raw=0, refresh=0, event=0, conflict=0, middle=False)
    for i, (row, log) in enumerate(zip(rows, logs, strict=True), 1):
        if not same_state(path[offset], dict(i=i,j=1,s=initial)):
            raise ValueError('wrong boundary reset')
        for j, event in enumerate(log[:-1], 1):
            prev = path[offset]['s']
            offset += 1
            node = path[offset]
            if event[0] == 7:
                if (prev['phase'] != 2 or prev['retry'] != 2 or prev['raw'] or event != [7, prev['db']]
                        or not same_state(node, dict(i=i,j=j+1,s=dict(prev,raw=event[1])))):
                    raise ValueError('wrong measured boundary sample')
                reading = result.setdefault('Boundary.Sample', dict(status='covered', fields=['raw'], traces=[],
                    source='sqlite_read_asset result before serialization, matched by workspace, request and asset to the held refresh.'))
                reading['traces'].append(f'baseline.json[{i-1}] step {j}')
                continue
            if node['j'] == j:  # Silent SQLite sample, not a measured callback.
                if not same_state(node, dict(i=i,j=j,s=dict(prev,raw=prev['db']))) or prev['retry'] != 2 or prev['raw']:
                    raise ValueError('wrong boundary sample')
                prev = node['s']
                offset += 1
                node = path[offset]
            s = node['s']
            k = event[0]
            expected = dict(prev, event=k)
            if k == 1:
                expected.update(phase=1, cut=event[1], ack=int(event[1]==4))
                if event[1] >= 3:
                    expected.update(db=2, receipt=1, history=[2])
            elif k == 2:
                expected.update(phase=2)
                if prev['cut'] != 1:
                    expected.update(db=2, receipt=1, history=[2], broadcasts=[2])
            elif k == 3:
                expected.update(db=3, peer=True, middle=prev['retry']==2 and not prev['refresh'],
                                history=prev['history']+[3], broadcasts=prev['broadcasts']+[3])
            elif k == 4:
                if prev['receipt']:
                    expected.update(retry=2)
                else:
                    expected.update(retry=1, db=2, receipt=1, refresh=2,
                                    history=prev['history']+[2], broadcasts=prev['broadcasts']+[2])
            elif k == 5:
                expected.update(refresh=3 if prev['peer'] else prev['raw'])
            elif k == 6:
                expected.update(phase=3, conflict=int(prev['receipt']>0))
            if not same_state(node, dict(i=i,j=j+1,s=expected)):
                raise ValueError(f'wrong boundary successor {i}/{j}')
            snap = [s['db'],s['receipt'],len(s['history'])]
            observed = {1:[s['cut'],s['ack'],*snap], 2:snap, 3:[], 4:[s['retry']],
                        5:[s['raw'],s['refresh']], 6:[s['conflict']]}[k]
            ordered = row['order']=='early'
            if ordered and k == 2:
                observed += s['broadcasts']
            if ordered and (k == 3 or (k == 4 and event[1] == 1)):
                observed += snap+s['history']+s['broadcasts']
            if (node['i'],node['j'],s['event'],observed) != (i,j+1,k,event[1:]):
                raise ValueError(f'boundary: wrong transition {i}/{j}')
            if not ordered or (k == 4 and event[1] != 1):
                continue
            if (k == 3 and (not s['peer'] or s['middle'])) or (k == 4 and s['refresh'] != row['a']['replies'][1][3]):
                raise ValueError('wrong ordered peer or fresh retry')
            action, names = fields[k]
            reading = result.setdefault('Boundary.'+action,dict(status='covered',fields=names.split(),traces=[],
                source='test/model_check/multi_client/boundary.mjs: ordered SQLite snapshots, peer frames and callbacks.'))
            reading['traces'].append(f'baseline.json[{i-1}] step {j}')
        if s['phase'] != 3 or log[-1] != [*snap,s['refresh'],len(s['broadcasts']),*s['history'],*s['broadcasts']]:
            raise ValueError('wrong boundary final state')
        offset += 1
    if offset != len(path):
        raise ValueError('extra boundary edges')
    return result


def model_actions(name):
    """Locate each obligation in its TLA source, including inline alternatives.

    Report literal write sites as review leads only. EXCEPT is not a complete
    write-set analysis (helpers and record replacements also change state).
    Never infer a reading, or an event-only exemption, from this scan.
    """
    for module, names in APPLICATION[name].items():
        area = 'Records' if module in ('Tickets', 'Assets') else module
        path = model_folder(name)+area+'.tla'
        source = (ROOT/path).read_text()
        definitions = dict(re.findall(r'^(\w+)(?:\([^\n]*?\))?\s*==([^\n]*(?:\n[ \t]+[^\n]*)*)', source, re.M))
        for action in names.split():
            op = module+'.'+action
            operator = action
            if module == 'System' and action.islower():
                operator = 'Step'
            elif module == 'Clients' and action.startswith('Mark'):
                operator = 'Mark'
            elif module == 'MonitorLease' or (module in ('GCCrashes', 'Staging') and action not in definitions):
                operator = 'Action'
            body = definitions[operator]
            if op == 'BrowserStorage.Finish' and body.strip() != r"/\ s.pc=6 /\ s.cut#1 /\ s'=[s EXCEPT !.pc=8]":
                raise ValueError('Review BrowserStorage.Finish before excluding a changed transition')
            if operator == 'Step' and module == 'System':
                body = body.split(f'x.pc="{action}" ->')[1].split('[]')[0]
            sites = set(re.findall(r'!\.(\w+)|\b(\w+)\s*\'\s*(?:=|\\in)', body))
            yield op, dict(status='excluded' if op in EXCLUDED else 'not covered',
                           reason=EXCLUDED.get(op, GAPS[name]), model=path, operator=operator,
                           direct_writes=sorted({a or b for a, b in sites} - {'s'}))


def audit_replays(dest):
    from model_hunts import replay_receipt
    for config in dest.glob('*.cfg'):
        replay = 'INVARIANT Missing' in config.read_text().splitlines()
        wrapper = config.with_suffix('.tla' if replay else '.checked.tla')
        receipt_path = config.with_suffix('.replay.json')
        if (not receipt_path.is_file() or not wrapper.is_file() or
                json.loads(receipt_path.read_text()) != replay_receipt(config.parent, config.stem, wrapper)):
            raise ValueError(f'{config.stem}: missing or inconsistent TLC replay receipt')


def monitor_readings(child, dest):
    from model_hunts import bfs_result
    import monitor_evidence
    import run_monitor_model
    audit_replays(dest)
    run_monitor_model.audit_controls(child, dest)
    # Globbing receipts alone cannot detect deletion of an entire run.
    stages = child['stages']
    runs = {'search': child['search'], **child['replays'], **child['negative']}
    runs.update({stage+'_search': result for stage, result in stages.items()})
    for group, suffix in [('hunts', '_hunt'), ('mutants', '_fault')]:
        runs.update({key+suffix if key in stages else key: result for key, result in child[group].items()})
    for stem, expected in runs.items():
        invariant = expected.get('invariant')
        if stem in child['replays'] or stem in child['negative']:
            module, cfg = 'Trace', 'INIT Start\nNEXT Step\nINVARIANT Missing\n'
        else:
            stage = stem.split('_')[0]
            module = 'Monitor' + (stage if stage in stages else 'Race' if stem == 'RunFirst' else '')
            check = 'INVARIANTS Accounting FIFO Threshold Removed Lease' if stem == 'search' else 'INVARIANT '+(invariant or 'Safety')
            cfg = 'INIT Init\nNEXT Next\n'+check+'\n'
        checked_run(dest, stem, module, cfg, invariant)
        if bfs_result(dest/(module+'.tla'), cfg, dest/(stem+'.log'), stem, invariant, 12 if invariant else 0) != expected:
            raise ValueError(f'{stem}: inconsistent monitoring search')
    readings = monitor_commit(child, dest)
    extra = monitor_evidence.readings(child, dest)
    if readings.keys() & extra.keys():
        raise ValueError('duplicate monitoring commit evidence')
    return readings | extra


def audit(name, child, dest):
    """Return a JSON ledger for an already validated child, without modifying its archive."""
    if child.get('status') != 'passed':
        raise ValueError(f'{name}: incomplete campaign')
    if name in ('cli_recovery', 'proxy_gc', 'maintenance', 'retained'):
        audit_replays(dest)
    if name in ('cli_recovery', 'proxy_gc'):
        from run_cli_recovery import audit_families
        for family in APPLICATION[name]:
            if family != 'Recovery':
                audit_replays(dest/family)
        audit_families(name, child, dest)
        if name == 'cli_recovery':
            baseline = (dest/'client-baseline.log').read_text()
            mutant = (dest/'client-omit-workspace.log').read_text()
            if (child['client_control'] != 'workspace omission detected' or
                    '--- PASS: TestRecoveryCommands' not in baseline or '--- FAIL:' in baseline or
                    '--- FAIL: TestRecoveryCommands' not in mutant or 'exposed workspace:' not in mutant):
                raise ValueError('inconsistent CLI workspace control')
        else:
            from durable_upload import observation
            first, initial, _, _, root, _ = observation(dest/'missing-directory-sync-0-0.trace')
            retry, prior, _, _, again, _ = observation(dest/'missing-directory-sync-0-0-retry.trace')
            if (not root.is_absolute() or '..' in root.parts or root != again or initial != 0 or prior != first[2]
                    or retry[3] != 0 or [[0, 0, *first, *retry[:3]]] != json.loads((dest/'missing-directory-sync.json').read_text())):
                raise ValueError('inconsistent missing-directory-sync control')
    if name in ('retained', 'maintenance'):
        from model_hunts import bfs_result
        checks = dict(child['mutants'], search=child['search'])
        if name == 'retained':
            checks.update(child['hunts'])
        else:
            common = 'SPECIFICATION Spec\nCHECK_DEADLOCK FALSE\nPROPERTY Progress\nCONSTANTS '
            admission = (ROOT/model_folder(name)/'Admission.tla').read_text()
            if 'NoRefill == ~ENABLED Refill' not in admission.splitlines():
                raise ValueError('Review changed Refill exclusion')
            for stem, constants in [('admission', 'BytePressure = FALSE FrameReserve = FALSE RetryOnRelease = TRUE'),
                                    ('bytes', 'BytePressure = TRUE RetryOnRelease = TRUE FrameReserve = FALSE')]:
                if ((dest/f'{stem}.checked.tla').read_text() != admission or
                        (dest/f'{stem}.cfg').read_text() != common+constants+'\nINVARIANT NoRefill\n'):
                    raise ValueError(f'{stem}: missing fixed-worker NoRefill check')
            for stem, constants in [('saturation', 'BytePressure = FALSE FrameReserve = FALSE RetryOnRelease = FALSE'),
                                    ('byte_saturation', 'BytePressure = TRUE RetryOnRelease = TRUE FrameReserve = TRUE')]:
                cfg = common+constants+'\n'
                run = json.loads((dest/f'{stem}.log.run.json').read_text())
                args = run['command']
                if ((dest/f'{stem}.checked.tla').read_text() != admission or
                        (dest/f'{stem}.cfg').read_text() != cfg or args[-3] != '-config' or
                        Path(args[-2]).name != stem+'.cfg' or args[-1] != 'Admission.tla' or run['exit_code'] != 13 or
                        bfs_result(dest/'Admission.tla', cfg, dest/f'{stem}.log', stem, 'Progress', 13) != {'cycle': 'Progress'}):
                    raise ValueError(f'{stem}: invalid starvation control')
            for label, stem in zip(('Pressure', 'Admission', 'Bytes', 'Blend', 'Flow'),
                                   ('pressure_search', 'admission', 'bytes', 'Blend', 'Flow')):
                checks[stem] = child['stages'][label]
        for stem, stats in checks.items():
            cfg = (dest/f'{stem}.cfg').read_text()
            model = dest/f'{stem}.checked.tla'
            module = model.read_text().split(' MODULE ')[1].split()[0]
            violation = stats.get('invariant')
            checked_run(dest, stem, module, cfg, violation)
            if bfs_result(model, cfg, dest/f'{stem}.log', stem, violation, 12 if violation else 0) != stats:
                raise ValueError(f'{stem}: inconsistent TLC results')
    readings = {}
    if name in CASES:
        actions = dict(linux(name, child, dest))
    elif name in ACTIONS:
        events = child['models'][name]['coverage']['events']
        actions = {op: dict(status='not covered', reason=GAPS[name],
                            traces=sorted({f'{name}/traces/{p}' for label in labels.split() for p in events[label]}))
                   for op, labels in ACTIONS[name].items()}
        import sim_evidence
        readings = sim_evidence.readings(name, child, dest)
    else:
        actions = dict(model_actions(name))
        if name in ('guarded', 'unversioned'):
            readings = writes(name, child, dest)
        elif name == 'envelope' and 'replay' in child:
            readings = envelope(child, dest)
        elif name == 'boundary' and 'replay' in child:
            readings = boundary(child, dest)
        elif name in ('multi_client', 'repeat'):
            import peer_evidence
            readings = peer_evidence.readings(name, child, dest)
        elif name == 'multi_tab':
            import tab_evidence
            readings = tab_evidence.readings(name, child, dest)
        elif name in ('asset_recovery', 'browser_storage'):
            import recovery_evidence
            readings = recovery_evidence.readings(name, child, dest)
        elif name in ('shared_shard', 'system'):
            import system_evidence
            readings = system_evidence.readings(name, child, dest)
        elif name == 'optimistic':
            readings = optimistic(child, dest)
        elif name == 'retained':
            import retained_evidence
            readings = retained(child, dest)
            retained_controls(child, dest)
            readings.update(retained_evidence.readings(child, dest))
        elif name in ('monitoring', 'proxy_gc'):
            from storage_evidence import proven
            readings = proven(name, child, dest)
            if name == 'monitoring':
                extra = monitor_readings(child, dest)
                if readings.keys() & extra.keys():
                    raise ValueError('duplicate monitoring storage evidence')
                readings.update(extra)
        elif name in ('browser_recovery', 'cli_recovery'):
            import client_evidence
            readings = client_evidence.readings(name, child, dest)
        elif name == 'maintenance':
            from maintenance_evidence import maintenance
            readings = maintenance(child, dest)
            actions['Admission.Refill'].update(status='excluded',
                reason='NoRefill holds before admission under both fixed budgets. Only historical starvation controls refill here.',
                traces=['admission.log', 'bytes.log', 'saturation.log.trace.json', 'byte_saturation.log.trace.json'])
        elif name in ('graph', 'cascade'):
            readings = browser_graph(name, child, dest)
    for op, reading in readings.items():
        if (actions[op]['status'] != 'not covered' or reading['status'] != 'covered'
                or not reading['fields'] or not reading['source'] or not reading['traces']):
            raise ValueError(f'{op}: missing action evidence or excluded transition')
        actions[op].pop('reason')
        actions[op].update(reading)
    missing = sorted(op for op, row in actions.items() if row['status'] == 'not covered')
    sampled = sum(row['status'] == 'covered' for row in actions.values())
    event_only = sum(row['status'] == 'event only' for row in actions.values())
    reached = sampled + event_only
    denominator = reached + len(missing)
    below = reached * 10 < denominator * 9
    headline = f'Real coverage: {reached}/{denominator} ({100*reached/denominator:.1f}%)'
    if event_only:
        headline += f'; {sampled}/{denominator} without event-only actions'
    if below:
        headline += ' - below the 90% target'
    return dict(reached=reached, denominator=denominator, missing=missing, sampled=sampled,
                event_only=event_only, below_target=below, headline=headline, actions=actions)
