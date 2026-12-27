"""Reviewed production anchors and bounded model guarantees."""
import re

from model_coverage import inventory
from model_hunts import ACTION_CHECKS, CAMPAIGNS, EXECUTOR_FAULTS, TEMPORAL_CHECKS
from property_delta import configuration


EXECUTOR = 'workspace_db/executor_linux.odin'
NBIO = 'nbio/nbio_internal_linux.odin'
OPERATIONS = 'sqlite_operations.odin'
TASK = 'sqlite_task_commands.odin'
ASSET = 'sqlite_asset_commands.odin'

# One representative source obligation per campaign. These are not claims of
# mutation coverage for every invariant or of correctness outside the fixture.
# Module, check, implementation, unique anchor, observation, bounded guarantee.
PRIMARY = {
    'lifecycle': ('Lifecycle', 'CloseBarrier', 'connection.odin', 'c.pending_io != 1 do return', 'closes, sends, receives', 'Physical close waits for both simulated I/O callbacks.'),
    'sqlite_completion': ('Completion', 'NoStaleReply', 'worker_db.odin', 'c := connection_get_by_handle(pending.handle)', 'reply destination', 'An old completion cannot reply through a reused socket.'),
    'sqlite_streams': ('Streams', 'NoSuffix', 'worker_db.odin', 'if !pending.resync_started && !job.result.delivery_failed', 'frames after cancellation', 'The simulated cancelled stream publishes no suffix.'),
    'sqlite_crash': ('MC', 'Atomic', EXECUTOR, 'commit(store, r.shard, 1)', 'rows, history, receipt', 'Recovery preserves history and the keyed receipt with the row.'),
    'sqlite_rollback': ('MC', 'NoFailedAck', EXECUTOR, 'if rollback_rc != sql.OK', 'failed job and frames', 'Job one produces no success frame on rollback.'),
    'fairness': ('MC', 'Bound', EXECUTOR, 'for &owner in e.ports {\n\t\t\tport := &owner.lanes[lane]\n\t\t\tif job, ok := spsc.try_pop(port.returns)', 'skipped scans per queue', 'A ready queue skips at most one scan in this workload.'),
    'budget': ('MC', 'Budget', 'worker_db.odin', 'WORKER_DB_COMPLETION_BUDGET :: 64', 'used completion slots', 'One drain consumes at most 64 completions.'),
    'event_loop': ('MC', 'Limits', 'worker.odin', 'err := nbio.tick(&td.io, 1 * time.Millisecond, extra_wake_fd = worker_db_wake_fd())', 'batch, drain, credits', 'The turn respects the socket and database budgets.'),
    'starvation': ('MC', 'DatabaseProgress', 'worker_db.odin', 'for _ in 0 ..< WORKER_DB_COMPLETION_BUDGET', 'ready backlog', 'Under the modeled fair schedule the ready backlog empties.'),
    'wakeup': ('MC', 'NoLostWake', EXECUTOR, 'wake_signal :: proc(', 'queue, fd, outstanding wakes', 'A waiting consumer with deliverable work has a wake in flight or signaled.'),
    'rearm': ('MC', 'NoLostWake', EXECUTOR, 'rearm_completions :: proc(', 'queue, fd, producer activity', 'Pending work at wait requires a signal or active producer.'),
    'duplex': ('MC', 'Ownership', NBIO, 'recv_provided_release :: proc(', 'free, queued and held buffers', 'Each of the two buffers has a single owner.'),
    'recovery': ('MC', 'CallbackCount', NBIO, 'recv_provided_callback :: proc(', 'calls per receive', 'Each completed or invoking receive has exactly one callback.'),
    'close_reuse': ('MC', 'Isolation', 'connection.odin', 'conn.pending_io != 0 do return', 'descriptor and active generation', 'A reused descriptor belongs to the replacement.'),
    'asset_recovery': ('MC', 'Atomic', OPERATIONS, 'sqlite_execute_operation :: proc(', 'rows, history, receipts', 'A keyed write commits its receipt and history with the asset.'),
    'backup': ('RestoreGate', 'Pair', 'docker/restore.py', 'def validate_references(', 'restore readiness', 'The two mismatched pairs never become ready.'),
    'browser_recovery': ('MC', 'Pending', 'client/files.js', 'await recovery.save(key, pending, saved, current)', 'journal and creates', 'An unfinished create retains its retry record.'),
    'browser_storage': ('BrowserStorage', 'Confirmed', 'client/files.js', '"X-NRC-Confirm-Upload": "1"', 'HEAD confirmations and sends', 'Every send has a matching upload confirmation.'),
    'cli_recovery': ('Recovery', 'Isolation', 'cli/cmd/nrc/recovery.go', 'func recoveryDir(', 'recovery scope', 'The retry stays in its original scope.'),
    'proxy_gc': ('ProxyGC', 'Exclusion', 'attachment_gc.odin', 'attachment_gc_storage_lock :: proc(', 'lock outcomes', 'Both competing operations observe the storage lock in the late cuts.'),
    'multi_tab': ('Contest', 'Single', 'client/db-retry.js', 'if (prior !== (replaces ? JSON.stringify(replaces) : null))', 'distinct sends', 'Only one contestant may publish from the shared slot.'),
    'multi_client': ('Clients', 'FreshRead', 'client/tasks.js', 'function mergeTaskRead(', 'task revision at read', 'The delayed read leaves the current revision visible.'),
    'graph': ('Graph', 'Deleted', 'client/assets.js', 'function mergeAssetRead(', 'remote deletion and cache', 'A late read does not restore a remotely deleted asset.'),
    'cascade': ('Cascade', 'Atomic', 'sqlite_asset_delete.odin', 'sqlite_delete_record :: proc(', 'graph after delete or rollback', 'The cascade leaves the original or the complete surviving graph.'),
    'repeat': ('Repeat', 'Peer', 'client/assets.js', 'function mergeAssetRead(', 'peer graph after reconnect', 'The peer converges to the database after the final reload.'),
    'boundary': ('Boundary', 'Once', OPERATIONS, 'db.lookup_operation(store, &key, buffer[:])', 'receipt count', 'A completed retry has exactly one receipt.'),
    'optimistic': ('Optimistic', 'Single', ASSET, 'old.updated_at != request.if_updated_at', 'body, version, receipts', 'Only the winning edit advances the document revision.'),
    'guarded': ('Guarded', 'Single', TASK, 'old.updated_at != request.if_updated_at', 'history and winner receipt', 'Only the winning guarded write has a receipt.'),
    'envelope': ('Envelope', 'Stale', OPERATIONS, 'r.body, offset, r.if_updated_at', 'saved operation keys', 'Stale envelope attempts leave no saved operation.'),
    'unversioned': ('Unversioned', 'Color', TASK, 'sqlite_update_or_move_task :: proc(', 'title and color', 'The title update retains the concurrent color in modes one and two.'),
    'monitoring': ('Monitor', 'Accounting', 'sqlite_monitoring.odin', 'sqlite_apply_monitor_run :: proc(', 'queue, settlements, episodes', 'Queued and settled notifications account for the modeled episodes.'),
    'retained': ('Retained', 'Durable', 'retained_message_handlers.odin', 'finish_retained_send :: proc(', 'acked, synced, rows', 'Acknowledged sequence numbers never exceed the synced rows.'),
    'system': ('System', 'Durable', TASK, 'worker_db_complete_command :: proc(', 'shard acknowledgments and rows', 'Each shard acknowledges at most its committed rows.'),
    'shared_shard': ('Shared', 'Isolation', OPERATIONS, 'db.operation_key(r.workspace, r.subject, r.actor, r.operation_id, r.opcode, r.body', 'workspace row identities', 'The two nonempty workspaces retain distinct identities on one shard.'),
}


def model_folder(campaign):
    module = PRIMARY.get(campaign, ('',))[0]
    if module in ('Lifecycle', 'Streams', 'Completion'):
        return f'test/model_check/{campaign}/'
    area = {'BrowserStorage': 'browser_recovery', 'ProxyGC': 'cli_recovery'}.get(module, campaign)
    if module in ('Clients', 'Graph', 'Cascade', 'Repeat', 'Boundary', 'Optimistic', 'Guarded', 'Envelope', 'Unversioned'):
        area = 'multi_client'
    return f'test/model_check/{area}/spec/'

# Guarantee, production anchor, model action, observed field(s). The mode and
# fault come from the actual controls, so the index cannot name a stale mutant.
ORDER = {
    'ExecutionFIFO': ('A dependent job starts after its predecessor finishes execution.',
                      'return job.sequence == finished + 1', 'Take', 'take.sequence, store.key'),
    'ResponseFIFO': ('Job 2 cannot be delivered before job 1 on the same connection.',
                     'if job.sequence == job.order.received + 1 && !(job.lane == 0 && writer_blocked) {',
                     'Receive', 'receive.job, receive.sequence'),
    'WriterOrder': ('A skipped writer blocks later writer deliveries in that scan.',
                    'if job.lane == 0 do writer_blocked = true\n\t\tprevious = job', 'Receive', 'take.job, receive.job'),
    'WriterHold': ('A held writer spool excludes the next writer.',
                   'if lane == 0 && port.streaming != 0 do continue\n\t\t\tjob := take_lane_job(port)',
                   'Take', 'release.more, finish.job, take.job'),
    'CreditBalance': ('Intermediate chunks retain their job credit.',
                      'port.in_flight -= 1', 'Release', 'release.credits, release.more'),
    'Terminal': ('A failed second spool read terminates delivery with a failure.',
                 'job.result.delivery_failed = true', 'Publish', 'publish.failed, publish.more'),
    'CanRetry': ('An empty, blocked scan still permits a lane step in this fixture.',
                 'job := take_lane_job(port)\n\t\t\tif job == nil do continue', 'Miss', 'empty.job, miss, take.job'),
}

PAGES = {
    'Atomic': ('The first page and both graphs share a commit.', EXECUTOR,
               'commit(store, first.request.shard, count)', 'Commit', 'graphs and stale rows after restart', 'lost'),
    'Budget': ('Each timer tick permits eight admissions.', 'worker_db.odin',
               'MONITOR_MAINTENANCE_JOBS_PER_TICK :: 8', 'Scan', 'tick, budget and jobs', 'extra'),
    'RotationBound': ('Three busy shards get one turn each per round.', 'worker_db.odin',
                      'state.monitor_shard = (shard + 1)', 'Scan', 'page shard across tick boundary', 'tick_reset'),
    'Reset': ('Restart does not inherit a callback cursor.', 'worker_db.odin',
              'state.monitor_cursors[job.request.shard] =', 'Kill', 'first input cursor after restart', 'resume'),
    'Exact': ('Retries preserve both graphs and drain the last page.', 'sqlite_operations.odin',
              'db.lookup_operation(store, &key, buffer[:])', 'Reply', 'receipt, graph and stale totals', 'repeat'),
}


def contracts(root, campaign, cases):
    def locate(file, anchor):
        text = (root/file).read_text()
        if text.count(anchor) != 1:
            raise ValueError(f'property source needs review: {file}: {anchor}')
        line = text.count('\n', 0, text.index(anchor) + int(anchor.startswith('\n'))) + 1
        return f'{file}:{line}'

    if campaign in PRIMARY:
        module, check, file, anchor, fields, guarantee = PRIMARY[campaign]
        spec = model_folder(campaign)
        cfg = root/spec/(module+'.cfg')
        if cases or module in ('Lifecycle', 'Streams', 'Completion'):
            operators, _, declared = configuration(cfg)
            if check not in declared | set(operators.get('PROPERTIES', [])):
                raise ValueError(f'{campaign}: missing configured property {check}')
        return {check: dict(guarantee=guarantee, implementation=locate(file, anchor), observation=fields,
                            property=locate(spec+module+'.tla', '\n'+check+' =='),
                            limit=f'Representative obligation only: {campaign}/{module}, configured bounds.')}
    base = f'test/model_check/{campaign}/'
    brief = base+'modeling-brief.md'
    if not (root/brief).is_file():
        raise ValueError(f'missing source: {brief}')
    spec = base+'spec/'
    module, rules = ('Maintenance', PAGES) if campaign == 'maintenance' else ('MC', ORDER)
    operators, _, declared = configuration(root/spec/(module+'.cfg'))
    if campaign in CAMPAIGNS:
        rules = CAMPAIGNS[campaign].RULES
        faults = CAMPAIGNS[campaign].FAULTS
        properties = set(operators.get('PROPERTIES', []))
        if (declared | properties != rules.keys() or properties != rules.keys() & (ACTION_CHECKS | TEMPORAL_CHECKS)
                or len(faults) != len(rules) or {f[-1] for f in faults} != rules.keys()):
            raise ValueError(f'{campaign} checks, sources and controls disagree')
        result = {}
        observed = inventory(campaign)
        for mode, target, old, new, name in faults:
            rule, file, anchor, action, fields = rules[name]
            if target != 'base' or old == new or not 0 <= mode < len(cases):
                raise ValueError(f'{campaign}/{name}: expected a transition control in a known case')
            # Job identity is checked by dispatch, not by field sensitivity.
            for op, field in re.findall(r'\b(\w+)\.(\w+)', fields):
                if op not in observed or (field != 'job' and field not in observed[op]):
                    raise ValueError(f'{campaign}/{name}: untracked observation {op}.{field}')
            result[name] = dict(guarantee=rule, implementation=locate(file, anchor),
                                property=locate(spec+'MC.tla', '\n'+name+' =='),
                                action=locate(spec+'base.tla', action), source=brief, observation=fields,
                                case=cases[mode], control=dict(site=locate(spec+target+'.tla', old),
                                                              replace=old, with_value=new),
                                limit=CAMPAIGNS[campaign].__doc__)
        return result
    if declared != rules.keys():
        raise ValueError(f'{module} invariant and source inventories disagree')
    if campaign == 'maintenance':
        pages = spec+'Maintenance.tla'
        result = {name: dict(guarantee=rule, implementation=locate(file, anchor),
                             property=locate(pages, name+' =='), action=locate(pages, action+' =='),
                             source=brief, observation=fields, control=control,
                             limit='Four finite scenarios with process kills, not power loss.')
                  for name, (rule, file, anchor, action, fields, control) in PAGES.items()}
        spec = base+'spec/Admission.tla'
        return result | {name: dict(guarantee='Admit a refused timer on the first final writer release before refill.',
                           implementation=locate(file, anchor), property=locate(spec, 'Progress =='),
                           action=locate(spec, action+' =='), observation='worker occupancy and pending maintenance',
                           source=brief, control=name,
                           limit='Completing writers, due timer, available tick budget. Byte pressure uses a reduced budget.')
                for name, file, anchor, action in [
                    ('saturation', 'worker_db.odin', 'if retry do worker_db_submit_monitor_maintenance()', 'Drain'),
                    ('byte_saturation', EXECUTOR, 'request.operation == .Command) && !take_credit', 'Tick')]}
    if {f[-1] for f in EXECUTOR_FAULTS} != ORDER.keys():
        raise ValueError('executor invariant, source and control inventories disagree')
    result = {}
    for mode, _, old, new, name in EXECUTOR_FAULTS:
        rule, anchor, action, fields = ORDER[name]
        result[name] = dict(guarantee=rule, implementation=locate(EXECUTOR, anchor),
                            property=locate(spec+'MC.tla', name+' =='),
                            action=locate(spec+'base.tla', action+(' ==' if action == 'Miss' else '(j) ==')),
                            source=brief, observation=fields, case=cases[mode],
                            control=dict(replace=old, with_value=new),
                            limit='One port, four jobs. Enabledness does not imply eventual scheduling.')
    return result
