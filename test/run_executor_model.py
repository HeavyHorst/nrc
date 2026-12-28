"""Replay Linux executor timeboxes before exploring the same bounded workloads."""
import argparse
from collections import Counter
from copy import deepcopy
import hashlib
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys

from campaign_report import campaign_report, pinned_hegel
import crash_probes
import cyclic_simulation
import deep_simulation
import group_replay
import io_intervals
import executor_replay
import progress_checks
from executor_probes import instrument_executor, instrument_handoffs
from group_probes import instrument_groups
from model_coverage import audit, sensitivity, write_results
from model_hunts import CAMPAIGNS, HUNTS, bfs, controls, hunt
from property_sources import contracts
from run_mutation_audit import mutate

ROOT = Path(__file__).resolve().parents[1]
TRANSACTIONS = ['long_reader', 'long_writer', 'visible_first']
TX_REPLAYS = [*TRANSACTIONS, 'windows', 'pairs']
# Extra schedules share the original model bounds and BFS, not its witness.
CONTENTION = {'group_commit': (0, 1, 2, 6), 'admission': range(6), 'fairness': range(4),
              'budget': (0, 1, 2, 3, 3, 3), 'starvation': (0, 1),
              'wakeup': (0, 1) * 8, 'rearm': (0, 0),
              'stream_return': (0, 1, 3, 0, 0), 'event_loop': (0, 1, 2, 3, 4, 4, 4)}
EXECUTOR_CONTROLS = {f'Search_{case}_{change}': case for case, changes in {
    'merge': ('generation', 'frontier', 'lane_order'), 'visible_first': ('credits',),
    **dict.fromkeys(('long_reader', 'long_writer'), ('changed_snapshot', 'future_write', 'uncommitted')),
}.items() for change in changes}
SWEEPS = ('four_queues', 'asymmetric', 'full_ports', 'loaded_shutdown')
SERIAL = {'duplex', 'recovery', 'close_reuse', 'sqlite_crash'}
CASES = {
    'sqlite_crash': ['before_commit', 'partial_frame', 'after_sync', 'after_commit', 'after_publish', 'after_receive', 'legacy_commit', 'after_receive_retry'],
    'sqlite_rollback': ['commit_fk', 'check_abort', 'trigger_rollback', 'before_rollback',
                        *(f'race_commit_{i}' for i in range(4)), 'wal_write', 'wal_sync', 'rollback_denied'],
    'sqlite_executor': ['merge', 'reader', 'writer', 'read_failure', *TRANSACTIONS],
    'group_commit': ['constraint', 'deferred_fk', 'too_big', 'auto_rollback', 'projection', 'spool_seal', 'success'],
    'concurrent_groups': ['mixed', 'local_rejection', 'held_stream', 'rollback_stream'],
    'admission': ['slots', 'bytes', 'connection_count', 'connection_bytes', 'stream_pressure', 'borrowing'],
    'fairness': ['group_first', 'group_last', 'spool_first', 'spool_last', 'rolling', *SWEEPS],
    'stream_return': ['live', 'gone', 'mid_disconnect', 'stop_live', 'shutdown_mid', 'detach_first'],
    'wakeup': ['coalesced', 'late', 'delayed_write', 'merge_ready', 'merge_blocked',
               'close_during_drain', 'request_before_poll', 'request_during_scan'],
    'rearm': ['refill', 'carry_write'],
    'budget': ['below', 'exact', 'queue_tail', 'two_waves'],
    'event_loop': ['db_poll', 'all_ready', 'ring_first', 'pre_tail', 'io_backlog'],
    'starvation': ['alternating', 'both_drains'],
    'duplex': ['single', 'odd', 'worker'],
    'recovery': ['retry', 'cancel_error', 'cancel_data', 'pending', 'twice'],
    'close_reuse': ['late_data', 'pending', 'extra_pin', 'shutdown'],
}


def instrument(work, model):
    db = work / 'workspace_db'
    common = model.parent / 'sqlite_executor'

    def replace(anchor, replacement, count=1):
        nonlocal source
        if source.count(anchor) != count:
            raise RuntimeError(f'Executor probe needs review: {anchor}')
        source = source.replace(anchor, replacement)

    def wrap(anchor, before, after, count=1):
        replace(anchor, f'{before}\n{anchor}\n{after}', count)

    if model != common:
        for filename in ('Trace.tla', 'Trace.cfg', 'Search.cfg'):
            shutil.copyfile(common / 'spec' / filename, model / 'spec' / filename)
    if model.name == 'sqlite_crash':
        return crash_probes.instrument_crash(db, model)
    if model.name in io_intervals.MODELS:
        shutil.copyfile(model.parent / 'duplex/harness/peer.odin', work / 'nbio/peer_test.odin')
    if model.name == 'recovery':
        path = work / 'nbio/nbio_internal_linux.odin'
        source = path.read_text()
        shutil.copyfile(model.parent / 'duplex/harness/duplex.odin', work / 'nbio/duplex_test.odin')
        shutil.copyfile(model / 'harness/recovery.odin', work / 'nbio/recovery_test.odin')
        for queue in ('buffered_recvs', 'completed'):
            wrap(f'queue.push_back(&io.{queue}, completion)', 'at := duplex_now()',
                 'recovery_cqe(io, completion, at)')
        wrap('context = completed.ctx', 'recovery_picked = recovery_id(completed)', '')
        wrap('recv_op.cancel_pending = false', '', 'recovery_pending = recv_op.cancel_pending')
        wrap('case Op_Recv_Cancel:   recv_cancel_callback   (io, completed, &op)', '',
             'duplex_event(io, 2, "retire", recovery_picked, duplex_now())')
        # Only the ENOBUFS branch records a retry. Verify the SQE still
        # names the original Completion before reading its user data.
        wrap('sqe.buf_group = io.pbuf_ring.bgid\n\n\tio.ios_queued += 1', '', '''if completion.result == -i32(linux.Errno.ENOBUFS) {
            assert(sqe.user_data == u64(uintptr(completion)))
            recovery_sqe = recovery_id(completion)
            duplex_event(io, 2, "retry", recovery_picked, duplex_now())
        }''')
        path.write_text(source)
        # Read the target while the cancel path still owns it. The public
        # handle must not be dereferenced once cancellation returns.
        path = work / 'nbio/nbio_linux.odin'
        source = path.read_text()
        wrap('op.cancelled = true', '', 'recovery_cancelled = op.cancelled')
        path.write_text(source)
        path = work / 'nbio/duplex_test.odin'
        source = path.read_text()
        wrap('Duplex_Event :: struct {', '', 'cancelled, pending: bool,\npicked, sqe: int,')
        wrap('e.stop = duplex_now()', '''if op == "cancel" do e.cancelled = recovery_cancelled
            if op == "retire" do e.pending = recovery_pending
            if op == "retry" do e.sqe = recovery_sqe
            if op == "callback" do e.picked = recovery_picked''', '')
        path.write_text(source)
        return
    if model.name == 'duplex':
        if 'WORKER_CALLBACK_BUDGET :: 1024' not in (work / 'worker.odin').read_text().splitlines():
            raise RuntimeError('Review duplex workload against the current worker callback budget')
        path = work / 'nbio/nbio_internal_linux.odin'
        source = path.read_text()
        shutil.copyfile(model / 'harness/duplex.odin', work / 'nbio/duplex_test.odin')
        wrap('queue.push_back(&io.buffered_recvs, completion)', 'at := duplex_now()',
             'duplex_selected(io, completion, int(cqe.flags >> u32(io_uring.IORING_CQE.BUFFER_SHIFT)), at)')
        wrap('queue.push_back(&io.completed, completion)', '', 'duplex_queued(completion)')
        wrap('n := min(queue.len(io.completed) + queue.len(io.buffered_recvs), callback_limit)', '',
             'duplex_begin(io, n)')
        replace('for _ in 0 ..< n {\n\t\tbuffered_recv :=',
                'for index in 0 ..< n {\n\t\tduplex_left = n - index - 1\n\t\tbuffered_recv :=')
        wrap('run_completed_callbacks(io, callback_limit)', '',
             'duplex_event(io, 2, "end", duplex_wave, duplex_now())')
        wrap('op.callback(completion.user_data, op.received, op.buf, {}, nil)', '',
             'duplex_event(io, 2, "returned", int(op.bid), duplex_now())')
        wrap('_buf_ring_advance(io.pbuf_ring.br, 1)', 'published_at := duplex_now()', '')
        wrap('io.pbuf_ring.produced += 1', '', 'duplex_event(io, 2, "recycle", int(buf_desc.bid), published_at)')
        path.write_text(source)
        return
    shutil.copyfile(common / 'harness/probe.odin', db / 'probe_test.odin')
    if model.name == 'close_reuse':
        shutil.copyfile(model / 'harness/close.odin', work / 'reuse_probe_test.odin')
        path = work / 'connection_close_barrier_linux_test.odin'
        source = path.read_text()
        wrap('partial := kind == .Partial_Send || kind == .Partial_Writev', '''if reuse_enabled {
            reuse_case(t, conn, peer_sock, replacement_source, replacement_peer)
            counted = false
            return
        }''', '')
        path.write_text(source)
        path = work / 'callbacks.odin'
        source = path.read_text()
        wrap('c.recv_completion = nil', 'reuse_received(ctx, received, buf, err)', '')
        wrap('receive_websocket_input(c, buf[:received])', 'reuse_parsed += 1', '')
        path.write_text(source)
        path = work / 'nbio/nbio_internal_linux.odin'
        source = path.read_text()
        wrap('target := op.target\n\tassert(target != nil, "recv cancel missing target Completion")',
             'reuse_callback = "ack"', '')
        wrap('op.callback(completion.user_data, errno == .NONE || errno == .EINTR)',
             'assert(errno == .NONE); reuse_callback = "reclaim"', '')
        path.write_text(source)
        # Export only the two test gates from a separate package file.
        (work / 'nbio/reuse_gate_test.odin').write_text('''package nbio
import "core:sys/linux"
reuse_callback: string
reuse_harvest :: proc(io: ^IO) -> linux.Errno {return flush_completions(io, 0)}
reuse_dispatch :: proc(io: ^IO) {run_completed_callbacks(io, 1)}
''')
        return
    path = db / 'executor_linux.odin'
    source = path.read_text()
    # Snapshot worker-owned scalars before handing the job to another thread.
    # The fixture consumes them only after submit succeeds.
    if model.name in ('admission', 'rearm'):
        sample = ('admission_charge = job.charge' if model.name == 'admission' else
                  'cycle_lane, cycle_id = job.lane, job.request.request_id')
        wrap('pushed := spsc.try_push(port.lanes[job.lane].requests, job)', sample, '')
    if model.name == 'sqlite_rollback':
        subprocess.run(['cc', '-std=c11', '-Wall', '-Werror', '-fPIC', '-c', model/'harness/fault.c',
                        '-o', db/'fault.o'], check=True)
        shutil.copyfile(model/'harness/rollback.odin', db/'rollback_probe_test.odin')
        wrap('execute_job(store, job, e.max_result_bytes, e.command_handler)',
             '''executor_tx = probe_begin("result", job)
             if executor_tx.job == 1 do assert(execute(store, "CREATE TEMP TABLE writer_marker(id INTEGER)") == sql.OK)''',
             '''resolved := probe_begin("result", job)
             assert(sync.atomic_load(&job.order.finished) + 1 == job.sequence)
             resolved.found = store.db != nil
             resolved.autocommit = store.db != nil && sql.get_autocommit(store.db) != 0
             failure_output(&resolved, &job.result.command)
             failure_record(lane, resolved)
             executor_tx = {}''')
        replace('if rollback_rc != sql.OK {close_rc := close(store); assert(close_rc == sql.OK)}',
                '''if rollback_rc != sql.OK {
                    start := probe_now()
                    close_rc := close(store)
                    failure_record(0, {op="discard", job=executor_tx.job, start=start, status=close_rc, found=store.db != nil})
                    assert(close_rc == sql.OK)
                }''')
        wrap('if job.result.command.spool.open {port.streaming += 1} else {finish_lane_job(port, job, lane)}',
             '', 'assert(sync.atomic_load(&job.order.finished) == job.sequence)')
        path.write_text(source)
        path = db/'store.odin'
        source = path.read_text()
        replace('return sql.exec(store.db, c_query, nil, nil, nil)', '''if !store.read_only && executor_tx.job != 0 && (query == "COMMIT" || query == "ROLLBACK") {
            return failure_boundary(store, query, c_query)
        }
        return sql.exec(store.db, c_query, nil, nil, nil)''')
        path.write_text(source)
        path = db/'probe_test.odin'
        source = path.read_text()
        wrap('Probe_Event :: struct {', '', '''scope: u64,
            audience, size, payload, children: int,
            txn_state: c.int,''')
        path.write_text(source)
        return
    if model.name in ('budget', 'event_loop', 'starvation'):
        budget = model.parent / 'budget'
        shutil.copyfile(budget / 'harness/worker.odin', work / 'budget_worker_test.odin')
        shutil.copyfile(budget / 'harness/lane.odin', db / 'budget_lane_test.odin')
        wrap('cleanup_shard := 0', '_, _ = chan.recv(budget_gate)', '')
        wrap('pushed := spsc.try_push(port.completions, job)',
             'publication := budget_publish(port, job)', '', 2)
        wrap('wake_signal(&owner.wake)', '', 'publication.stop = probe_now(); budget_signal(port, lane, publication, 1)', 2)
        wrap('for completed in jobs[:count] {', 'publication := budget_publish(port, first)', '')
        wrap('wake_signal(&port.owner.wake)', '', 'publication.stop = probe_now(); budget_signal(port, 0, publication, count)')
        path.write_text(source)
        path = db / 'probe_test.odin'
        source = path.read_text()
        wrap('Probe_Event :: struct {', '', '''writer_depth, reader_depth, batch, rx, tx: int,
             db_ready, pending_ready: bool,''')
        path.write_text(source)
        path = work / 'worker_db.odin'
        source = path.read_text()
        replace('for _ in 0 ..< WORKER_DB_COMPLETION_BUDGET {',
                'budget_used = 0\n\tfor slot in 0 ..< WORKER_DB_COMPLETION_BUDGET {')
        wrap('worker_db_release(job, pending)', 'released := db.probe_begin("release", job)',
             '''budget_used = slot + 1
             released.own_slots = budget_used
             released.counter = u64(len(state.pending))
             db.probe_end(2, released, port.in_flight)''')
        wrap('db.rearm_completions(port)', 'rearm_start := db.probe_now()', 'budget_rearm(rearm_start)')
        path.write_text(source)
        path = work / 'worker_db_test.odin'
        source = path.read_text()
        startup = (work / 'sqlite_startup.odin').read_text()
        reserves = '\n'.join(line for line in startup.splitlines() if 'read_reserved_' in line)
        replace('capacity := budget_case ? WORKER_DB_COMPLETION_BUDGET + 1 : 2', 'capacity := SQLITE_QUEUE_CAPACITY')
        replace('mem.Megabyte,\n\t\t4096,', 'SQLITE_PORT_BYTES,\n\t\tSQLITE_RESULT_BYTES,')
        wrap('create_databases = true,\n\t\tcommand_handler = fault != .None ? worker_db_test_spool_command : sqlite_execute_command,', '', reserves)
        drive = {'budget': 'budget_waves', 'event_loop': 'loop_drive', 'starvation': 'load_drive'}[model.name]
        wrap('if fault != .None {', f'if budget_target > 0 {{budget_run({drive}); return}}', '')
        path.write_text(source)
        if model.name in ('event_loop', 'starvation'):
            hooks = 'loop'
            if model.name == 'starvation':
                hooks = 'load'
                shutil.copyfile(model / 'harness/load.odin', work / 'load_probe_test.odin')
            shutil.copyfile(model.parent / 'event_loop/harness/loop.odin', work / 'loop_probe_test.odin')
            shutil.copyfile(budget / 'spec/base.tla', model / 'spec/base.tla')
            match = (budget / 'spec/Match.tla').read_text()
            (model / 'spec/Budget.tla').write_text(match.replace('MODULE Match', 'MODULE Budget'))
            # Use the production turn without starting listeners, timers or persistence.
            path = work / 'worker.odin'
            source = path.read_text()
            start = source.index('\t\tbegin_input_turn()', source.index('worker_thread :: proc('))
            stop = source.index('\n\t}\n\n\twhen ODIN_DEBUG', start)
            source = 'loop_turn :: proc() {\n' + source[start:stop] + '\n}\n'
            wrap('did_work := worker_run_pre_tick()', '', f'{hooks}_after_pre()')
            tick = 'errno2 := worker_wait_io(worker_tick_timeout())'
            if hooks == 'load':
                replace(tick, '''timeout := worker_tick_timeout()
                tick_at := load_before_tick()
                errno2 := worker_wait_io(timeout)
                load_after_tick(tick_at)
                assert(errno2 == .NONE)''')
            else:
                wrap(tick, '', 'assert(errno2 == .NONE); loop_after_tick()')
            wrap('callback_work, _ := worker_finish_callback_wave()', '', 'loop_boundary("post")')
            path.write_text(path.read_text() + '\n' + source)
            path = work / 'nbio/nbio_internal_linux.odin'
            source = path.read_text()
            wrap('n := min(queue.len(io.completed) + queue.len(io.buffered_recvs), callback_limit)', '',
                 'loop_batch += n')
            path.write_text(source)
            path = work / 'nbio/nbio_linux.odin'
            source = path.read_text()
            wrap('assert(callback_limit > 0)', '', 'loop_batch = 0')
            wrap('n, err := linux.ppoll(poll_fds[:poll_count], &timeout_spec, nil)',
                 'if loop_before_poll != nil do loop_before_poll()', '')
            wrap('externally_woken^ = true\n\t\t\t}', '',
                 'if loop_polled != nil do loop_polled(poll_fds[:poll_count])')
            path.write_text(source + '\nloop_batch: int\nloop_before_poll: proc()\nloop_polled: proc([]linux.Poll_Fd)\n'
                            'loop_retire_cqes :: proc(io: ^IO) -> linux.Errno {return flush_completions(io, 0)}\n')
        return
    if model.name in ('wakeup', 'rearm'):
        wake = model.parent / 'wakeup'
        shutil.copyfile(wake / 'harness/wakeup.odin', db / 'probe_wakeup_test.odin')
        if model.name == 'rearm':
            shutil.copyfile(model / 'harness/rearm.odin', db / 'probe_rearm_test.odin')
            replace('job, ok := spsc.try_pop(lane.completions); if !ok do break\n\t\t\tappend_job(&port.head, &port.tail, job)', '''ring := lane.completions
                tail := sync.atomic_load(&ring.tail.value)
                pop_at := probe_now()
                job, ok := spsc.try_pop(lane.completions)
                if ok do append_job(&port.head, &port.tail, job)
                advance := (sync.atomic_load(&ring.tail.value) - tail + len(ring.data)) % len(ring.data)
                wake_event("pop", pop_at, ring == port.lanes[0].completions ? 1 : 2,
                           ok, ok ? job.request.request_id : 0, advance, cycle_pending(port))
                if !ok do break''')
            gate = 'wake_actor = lane+1; cycle_pair(published_id)'
            wrap('wake_signal(&owner.wake)', '', 'cycle_signalled(lane)', 2)
        else:
            gate = 'if wake_mode < 5 do wake_publisher(lane)'
            wrap('wake_signal(&owner.wake)', '', 'if wake_mode < 5 do chan.send(wake_ack[lane], true)', 2)
        wrap('pushed := spsc.try_push(port.completions, job)',
             f'''published_id := job.request.request_id
                 {gate}
                 head := sync.atomic_load(&port.completions.head.value)
                 pushed_at := probe_now()''',
             'if wake_mode < 5 do wake_pushed(pushed_at, port.completions, head, pushed, published_id)', 2)
        wrap('e.threads[0] = thread.create_and_start_with_poly_data(e, writer_run)',
             'wake_target = wake_mode < 5 ? &e.ports[0].wake : &e.wakes[0]', '')
        replace('if sync.atomic_exchange(&wake.pending, true) do return', '''claim_start := probe_now()
            previous := sync.atomic_exchange(&wake.pending, true)
            if wake == wake_target do wake_claim(claim_start, previous)
            if previous do return''')
        replace('_, err := linux.write(wake.fd, ([^]byte)(&value)[:size_of(value)])', '''written := probe_now()
            n, err := linux.write(wake.fd, ([^]byte)(&value)[:size_of(value)])
            if wake == wake_target && err == .NONE {
                wake_event("write", written, wake_actor, n == size_of(value), value)
                wake_fd_sample()
            }''')
        wrap('_, err := linux.read(wake.fd, ([^]byte)(&value)[:size_of(value)])', 'read_at := probe_now()',
             'if wake == wake_target && wake_tracking && err != .EINTR do wake_drained(read_at, value)')
        for target in ('port.wake', 'e.wakes[lane]'):
            replace(f'_ = sync.atomic_exchange(&{target}.pending, false)', f'''clear_at := probe_now()
                was_pending := sync.atomic_exchange(&{target}.pending, false)
                if &{target} == wake_target && wake_tracking do wake_event("clear", clear_at, 0, was_pending)''')
        if model.name == 'rearm':
            wrap('if wake == wake_target do wake_claim(claim_start, previous)', '',
                 'if wake == wake_target do cycle_claimed()')
        wrap('wake_drain(&port.wake)', 'assert(port.head == nil || port.head.next == nil)',
             'wake_worker_cut()')
        wrap('rearm_completions :: proc(port: ^Worker_Port) {', '', 'if wake_mode < 5 {wake_actor = 3; wake_tracking = true}')
        replace('if job.sequence == job.order.received + 1 && !(job.lane == 0 && writer_blocked) do wake_signal(&port.wake)',
                '''scan_at := probe_now()
                ready := job.sequence == job.order.received + 1 && !(job.lane == 0 && writer_blocked)
                wake_event("scan", scan_at, 0, ready)
                if ready do wake_signal(&port.wake)''')
        replace('if spsc.can_pop(lane.completions) do wake_signal(&port.wake)', '''scan_at := probe_now()
            ready := spsc.can_pop(lane.completions)
            if wake_mode < 5 do wake_event("scan", scan_at, lane.completions == port.lanes[0].completions ? 1 : 2, ready)
            if ready do wake_signal(&port.wake)''')
        if model.name == 'rearm':
            path.write_text(source)
            return
        wrap('pushed := spsc.try_push(port.lanes[job.lane].requests, job)', '''ring := port.lanes[job.lane].requests
             head := sync.atomic_load(&ring.head.value)
             published_id := job.request.request_id
             published_at := probe_now()''',
             'if wake_mode >= 5 {wake_actor = 1; wake_pushed(published_at, ring, head, pushed, published_id)}')
        wrap('sync.atomic_store(&port.closed, true)', 'closed_at := probe_now()',
             'if wake_mode >= 5 {wake_actor = 2; wake_event("publish", closed_at, 2, sync.atomic_load(&port.closed))}')
        wrap('wake_drain(&e.wakes[lane])', 'if lane == 0 && wake_mode >= 5 do wake_idle_begin()', '')
        wrap('if !sync.atomic_load(&owner.closed) || port.streaming != 0 || port.head != nil do all_closed = false',
             'closed_at := probe_now()', 'if wake_tracking do wake_closed(closed_at, all_closed); scan_at = probe_now()')
        wrap('pending, all_closed := false, true', 'scan_at: i64', '')
        wrap('if pending do continue', 'if wake_tracking do wake_decision(scan_at, pending)', '')
        replace('_, err := linux.poll(poll_fd[:], lane == 0 && e.chronicle_maintenance ? 1000 : -1)', '''wait_at := probe_now()
            n, err := linux.poll(poll_fd[:], lane == 0 && e.chronicle_maintenance ? 1000 : -1)
            if wake_tracking && err == .NONE do wake_event("poll", wait_at, 0, .IN in poll_fd[0].revents, u64(n))''')
        wrap('job := take_lane_job(port)', 'take_at := probe_now()',
             '''if job != nil && wake_mode >= 5 {
                 wake_event("take", take_at, 1, port.head == nil && port.tail == nil && !spsc.can_pop(port.requests),
                            job.request.request_id, sync.atomic_load(&port.requests.tail.value))
                 wake_tracking = false
             }''')
        wrap('if all_closed do return', 'if all_closed && wake_mode >= 5 do probe_end(lane, {op="exit", start=probe_now(), job=u64(lane+1)})', '')
        path.write_text(source)
        return
    if model.name == 'fairness':
        shutil.copyfile(model / 'harness/fairness.odin', db / 'probe_fairness_test.odin')
        wrap('cleanup_shard := 0', '_, _ = chan.recv(fair_gate)', '')
        wrap('if job, ok := spsc.try_pop(port.returns); ok {',
             'fair_begin(port, lane); defer fair_end(port, lane)',
             'fair_event.frames = job.result.command.more ? 2 : 4')
        path.write_text(source)
        path = db / 'probe_test.odin'
        source = path.read_text()
        replace('probe_logs: [3]', 'probe_logs: [4]')
        path.write_text(source)
        path = db / 'executor_linux_test.odin'
        source = path.read_text()
        replace('if job, ok := receive(port); ok do return job', '''recv_start := fair_rolling ? probe_now() : 0
            if job, ok := receive(port); ok {
                if !fair_rolling do return job
                fair_received = {op = "receive", start = recv_start, stop = probe_now()}
                return job
            }''')
        path.write_text(source)
        return
    wrap('pushed := spsc.try_push(port.completions, job)', 'send_event := probe_begin("publish", job)',
         'probe_end(lane, send_event)', 2)
    if model.name == 'stream_return':
        shutil.copyfile(model / 'harness/worker.odin', work / 'stream_probe_test.odin')
        shutil.copyfile(model / 'harness/lane.odin', db / 'stream_lane_test.odin')
        replace('send_event := probe_begin("publish", job)', 'send_event := stream_publish(job)', 2)
        replace('probe_end(lane, send_event)', 'if !probe_contended do probe_end(lane, send_event)', 2)
        wrap('wake_signal(&owner.wake)', '', '''if probe_contended do probe_end(lane, send_event)
             stream_pause(send_event)''', 2)
        wrap('job := take_lane_job(port)', 'scan := probe_now()',
             'if job != nil {ev := probe_begin("take", job); ev.start = scan; probe_end(lane, ev)}')
        wrap('if job, ok := spsc.try_pop(port.returns); ok {', 'pop := probe_now()',
             'ret := probe_begin("consume", job); ret.start = pop; probe_end(lane, ret)')
        wrap('free_completion(job, e.allocator)\n\t\t\t\t\tport.streaming -= 1',
             'ret.op = "dispose"; ret.start = probe_now()', 'probe_end(lane, ret, port.streaming)')
        wrap('if all_closed do return', 'if all_closed do probe_end(lane, {op = "exit", job = u64(lane+1), start = probe_now()})', '')
        path.write_text(source)
        path = work / 'worker_db.odin'
        source = path.read_text()
        replace('db.rearm_completions(port)', 'db.stream_rearm(port)')
        wrap('job, ok := nrc_db_receive(port)', 'receive_start := db.probe_now()',
             'if ok {received := db.probe_begin("receive", job); received.start = receive_start; db.probe_end(2, received, port.in_flight)}')
        wrap('worker_db_release(job, pending)', 'ev := db.probe_begin("release", job)',
             'ev.counter = u64(len(state.pending)); db.probe_end(2, ev, port.in_flight)')
        wrap('db.finish_submissions(td.database.port)', 'stop := db.probe_now()',
             'db.probe_end(2, {op = "stop", start = stop}, td.database.port.in_flight)')
        wrap('td.database = {}', 'detach := db.probe_now(); detached_port := td.database.port',
             'db.probe_end(2, {op = "detach", start = detach}, detached_port.in_flight)')
        path.write_text(source)
        path = work / 'worker_db_test.odin'
        source = path.read_text()
        wrap('if fault != .None {', 'if stream_testing {stream_run(t, &c); return}', '')
        wrap('db.join_executor(executor)\n\t\tworker_db_detach()', '',
             'if stream_testing do stream_join(executor, path)')
        wrap('worker_db_test_spool_command :: proc(store: ^db.Store, request: ^db.Request, output: ^db.Command_Output) -> c.int {',
             '', 'if stream_testing do return stream_command(store, request, output)')
        path.write_text(source)
        return
    if model.name == 'admission':
        shutil.copyfile(model / 'harness/admission.odin', db / 'probe_admission_test.odin')
        path.write_text(source)
        path = db / 'probe_test.odin'
        source = path.read_text()
        wrap('Probe_Event :: struct {', '', 'charge: int,')
        path.write_text(source)
        return
    if model == common:
        wrap('job, ok := spsc.try_pop(lane.completions); if !ok do break', 'pop_start := probe_now()',
             'pop := probe_begin("pop", job); pop.start = pop_start; probe_end(2, pop, port.in_flight)')
    wrap('if !job.result.command.more do job.order.received += 1', 'selected := probe_begin("receive", job)',
         'selected.counter = job.order.received; probe_end(2, selected, port.in_flight)')
    wrap('sync.atomic_store(&job.order.finished, job.sequence)', 'store_event := probe_begin("finish", job)',
         'probe_end(lane, store_event)')
    wrap('job := take_lane_job(port)', 'scan_start := probe_now()',
         'if job != nil {take := probe_begin("take", job); take.start = scan_start; probe_end(lane, take)}')
    if model != common:
        shutil.copyfile(model.parent / 'group_commit/harness/group.odin', db / 'probe_group_test.odin')
        if model.name == 'concurrent_groups':
            shutil.copyfile(model / 'harness/concurrent.odin', db / 'probe_concurrent_test.odin')
        wrap('execute_job(store, job, e.max_result_bytes, e.command_handler, grouped = true, execution_started = count == 1 ? started : 0)',
             'probe_stage_start = probe_now()', '''executed := probe_begin("execute", job)
             executed.counter = probe_mask(store)
             executed.autocommit = sql.get_autocommit(store.db) != 0
             probe_end(0, executed)''')
        wrap('next := take_lane_job(port, jobs[:count], GROUP_COMMIT_MAX_BYTES - bytes)',
             'scan := probe_now()', '''if next == nil {
                 probe_end(0, {op = "seal", job = job.request.request_id, start = scan})
             } else {
                 take := probe_begin("take", next); take.start = scan; probe_end(0, take)
             }''')
        wrap('if rc == sql.OK do rc = commit(store, first.request.shard, count)',
             'probe_first = first.request.request_id', '')
        wrap('if rollback(store) != sql.OK {close_rc := close(store); assert(close_rc == sql.OK)}',
             'rollback_start := probe_now()', 'probe_end(0, {op = "rollback", job = probe_first, start = rollback_start})')
        wrap('for completed in jobs[:count] {', '''probe_end(0, {op = "resolve", job = probe_first, start = probe_now(),
             counter = u64(count), status = rc, autocommit = sql.get_autocommit(store.db) != 0})''', '')
        wrap('pushed := spsc.try_push(port.completions, completed); assert(pushed)',
             'event := probe_begin("publish", completed)', 'probe_end(0, event)')
        path.write_text(source)
        path = db / 'executor_linux_test.odin'
        source = path.read_text()
        wrap('_, rc := command_frame(output, 2, .Subscribers)', '', '''probe_end(0, {
             op = "stage", job = request.request_id, start = probe_stage_start, status = rc,
             frames = output.count, counter = probe_mask(store), autocommit = sql.get_autocommit(store.db) != 0})''')
        path.write_text(source)
        path = db / 'store.odin'
        source = path.read_text()
        for op, anchor in [('finalize', 'rc := finalize_slices(store)'), ('commit', 'rc = execute(store, "COMMIT")')]:
            wrap(anchor, f'{op}_start := probe_now()',
                 f'if jobs > 0 do probe_end(0, {{op = "{op}", job = probe_first, start = {op}_start, status = rc}})')
        if model.name == 'group_commit':
            wrap('commit_start := probe_now()', 'if probe_contended && jobs > 0 do probe_rendezvous()', '')
    path.write_text(source)
    if model == common:
        instrument_executor(work, model)
    else:
        instrument_groups(work, model)


def duplex_runs(events):
    # Send(n) consumes the last callback sample. Check all intermediate
    # dispatches before folding them, including the first in each run.
    runs = []
    for event in events:
        if event['op'] == 'tx':
            if not runs or runs[-1]['op'] not in ('begin', 'recycle', 'tx'):
                raise ValueError('Duplex send outside callback dispatch')
            prev = runs[-1]
            if (event['job'] != 1 or event['last_rx'] is not False
                    or event['left'] != prev['left'] - 1 or event['tx'] != prev['tx'] - 1
                    or event['credits'] != event['rx'] + event['tx'] + 1
                    or any(event[k] != prev[k] for k in ('rx', 'kernel', 'tail', 'produced', 'consumed'))):
                raise ValueError('Invalid individual duplex send dispatch')
            if prev['op'] == 'tx':
                runs.pop()
                event = dict(event, job=prev['job'] + 1)
        runs.append(event)
    return runs


def merge(folder, mode, model):
    owners = 4 if model == 'fairness' and mode >= CASES[model].index('rolling') else 3
    logs = [[json.loads(line) for line in (folder / f'{mode}-{tid}.ndjson').read_text().splitlines()]
            for tid in range(owners)]
    for log in logs:
        if not log or any(e['start'] > e['stop'] or (i and log[i-1]['stop'] > e['start'])
                          for i, e in enumerate(log)):
            raise RuntimeError('Missing events or non-monotonic owner clock')
        if model in ('wakeup', 'rearm'):
            # The kernel read is a separate interval: a drain can race it.
            pending = None
            for event in log:
                sample = event['op'] == 'sample' and event['job'] != 0
                if sample != (pending is not None) or (sample and event['job'] != pending):
                    raise RuntimeError('Unpaired post-write eventfd sample')
                pending = event['job'] if event['op'] == 'write' else None
            if pending is not None:
                raise RuntimeError('Missing post-write eventfd sample')
    events = [e for log in logs for e in log]
    serial = model in SERIAL
    if serial:
        # Serial roles use observed event order, not overlapping timeboxes.
        if len({e['stop'] for e in events}) != len(events):
            raise RuntimeError('Ambiguous serial observation order')
        for event in events:
            event['start'] = event['stop']
    if model == 'duplex':
        logs[2] = duplex_runs(logs[2])
    times = ('start', 'stop')
    if model == 'admission' and mode >= len(CASES[model]):
        for event in logs[2]:
            if event['op'] == 'attempt':
                if not event['start'] < event['point_stop'] <= event['stop']:
                    raise RuntimeError('Invalid submit interval')
                event['stop'] = event.pop('point_stop')
    if model == 'sqlite_rollback':
        for lane in logs:
            for event in lane:
                event['fault_code'] = event.pop('trial')
    if model == 'sqlite_executor' and mode >= 4:
        times += ('sql_start', 'sql_stop', 'point_start', 'point_stop')
    if model in ('stream_return', 'starvation') and mode >= len(CASES[model]):
        times += ('point_start', 'point_stop')
    coverage = trace_metrics(logs, serial)
    if model == 'fairness' and mode < len(CASES[model]) and CASES[model][mode] in SWEEPS:
        coverage['sweeps'] = sweep_evidence(CASES[model][mode], logs)
    rank_times(logs, times)
    return logs, coverage


def rank_times(logs, times):
    events = [e for log in logs for e in log]
    ranks = {n: i for i, n in enumerate(sorted({e[k] for e in events for k in times}))}
    for e in events:
        # TLC integers cannot hold a generation in the upper 32 bits.
        if 'key' in e:
            e['key'] = str(e['key'])
        for k in times:
            e[k] = ranks[e[k]]


def trace_metrics(logs, serial=False):
    overlaps = sum(a['start'] <= b['stop'] and b['start'] <= a['stop']
                   for i, log in enumerate(logs) for other in logs[:i] for a in log for b in other)
    pairs = 0 if serial else sum(len(log)*len(other) for i, log in enumerate(logs) for other in logs[:i])
    return dict(owners=1 if serial else len(logs), overlaps=overlaps, cross_thread_pairs=pairs,
                overlap_ratio=overlaps/pairs if pairs else None,
                actions=Counter(e['op'] for log in logs for e in log))


def sql_overlap(logs, name):
    writers, readers = [[e for e in log if e['op'] == 'execute'] for log in logs[:2]]
    for e in writers + readers:
        if not e['start'] <= e['sql_start'] < e['sql_stop'] <= e['stop']:
            raise RuntimeError('Invalid SQLite work interval')
    pairs = [(w, r) for w in writers for r in readers
             if max(w['sql_start'], r['sql_start']) < min(w['sql_stop'], r['sql_stop'])]
    # Require opposite completion orders, without gating the measured calls.
    if name == 'long_reader':
        covered = any(w['stop'] < r['sql_stop'] for w, r in pairs)
    else:
        covered = any(r['stop'] < w['sql_stop'] for w, r in pairs)
    if not covered:
        raise RuntimeError(f'{name}: insufficient schedule coverage for opposite SQL completion orders')
    return pairs


def check(runner, spec, output, mode, logs, negative=False, witness=None, label=None):
    config = 'Search' if witness is None else 'Trace'
    cases = TX_REPLAYS if spec.parent.name == 'sqlite_transactions' else CASES[spec.parent.name]
    name = config + '_' + (label or cases[mode])
    if negative:
        name += '_' + (negative if isinstance(negative, str) else 'negative')
    cfg = output / (name + '.cfg')
    cfg.write_text((spec / (config + '.cfg')).read_text().replace('Mode = 0', f'Mode = {mode}'))
    env = os.environ.copy()
    module = spec / 'Trace.tla'
    if witness is not None:
        env['WITNESS'] = str(witness)
        replay = module.read_text().replace('MODULE Trace', 'MODULE Audit')
        anchor = '    /\\ Matches(t,e,j)'
        replay = mutate(replay, dict(name='field audit', old=anchor,
                                    new=anchor+'\n'+sensitivity(spec.parent.name, logs)))
        selected, trigger, _, _ = HUNTS[spec.parent.name]
        replay = replay.replace('====', f'TriggerReached == <>({trigger})\n====')
        if mode == selected:
            cfg.write_text(cfg.read_text()+'\nPROPERTY TriggerReached\n')
        module = spec / 'Audit.tla'
        module.write_text(replay)
        (output / module.name).write_text(replay)
    path = output / (name + '.ndjson')
    path.write_text(''.join(json.dumps(log) + '\n' for log in logs))
    env['JSON'] = str(path)
    inputs = [path] if witness is None else [path, witness]
    digests = {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in inputs}
    log = output / (name + '.log')
    with (output / (name + '.runner')).open('w') as stream:
        result = subprocess.run([sys.executable, '-B', runner, 'check', str(module),
                                 '--config', str(cfg), '--heap', '256m', '--log', str(log)],
                                cwd=spec, env=env, stdout=stream, stderr=subprocess.STDOUT, timeout=120)
    text = log.read_text()
    if config == 'Search' and not negative:
        ok = result.returncode == 12 and 'Invariant NoMatch is violated' in text
    else:
        ok = result.returncode == 0 and 'Model checking completed. No error has been found.' in text
    if not ok:
        raise RuntimeError(f'Unexpected TLC result for {name}: {log}')
    if not negative:
        if any(hashlib.sha256(p.read_bytes()).hexdigest() != digests[p.name] for p in inputs):
            raise ValueError(f'{name}: TLC inputs changed during execution')
        receipt = output / (name + '.log.run.json')
        digests[receipt.name] = hashlib.sha256(receipt.read_bytes()).hexdigest()
        (output / (name + '.inputs.json')).write_text(json.dumps(digests)+'\n')
    stats = next(line for line in reversed(text.splitlines()) if 'states generated,' in line)
    print(name, stats, flush=True)
    if config == 'Search' and not negative:
        states = json.loads(Path(str(log) + '.trace.json').read_text())['counterexample']['state']
        path = output / (name + '.witness.ndjson')
        path.write_text(''.join(json.dumps(s['pc']) + '\n' for _, s in states[1:]))
        return check(runner, spec, output, mode, logs, witness=path, label=label)
    return stats


def transaction_logs(full):
    logs = [[e for e in log if e['op'] == 'execute'] for log in full[:2]]
    if [len(log) for log in logs] != [2, 2] or any(e['op'] == 'execute' for e in full[2]):
        raise RuntimeError('Expected two transactions on each database lane')
    validate_windows(logs)
    return logs


def validate_windows(logs):
    for lane, log in enumerate(logs):
        for i, e in enumerate(log):
            start, stop = e['point_start'], e['point_stop']
            if not (0 < e['start'] <= start < stop <= e['stop'] and
                    (not i or log[i-1]['stop'] <= e['start']) and
                    e['start'] <= e['sql_start'] <= e['sql_stop'] <= e['stop'] and
                    (stop <= e['sql_start'] if lane else e['sql_stop'] <= start)):
                raise RuntimeError(f"Invalid SQLite boundary in trial {e['trial']}, job {e['job']}")


def window_histories(folder, name, width, trials):
    states = json.loads((folder/f'Search_{name}.log.trace.json').read_text())['counterexample']['state']
    histories = [s['history'] for _, s in states if len(s['history']) == 2*width]
    if len(histories) != trials:
        raise RuntimeError('Expected one complete serialization per SQLite trial')
    return histories


def competing_windows(w, r):
    return max(w['point_start'], r['point_start']) < min(w['point_stop'], r['point_stop'])


def window_target(batch, targets):
    # Never pool evidence across waves: both visibility orders must occur
    # on positive-duration intersections for each scheduled job pair.
    for key in targets:
        outcomes = batch['pair_outcomes'][key]
        if not all(outcomes.get(order, 0) > 0 for order in ('commit_first', 'snapshot_first')):
            return False
        if sum(outcomes.values()) * 5 < batch['trials']:
            return False
    return len(targets) == 1 or batch['within_round_ratio'] >= .2


def window_logs(traces, source, trials, width):
    logs = [[json.loads(line) for line in (traces/f'{source}-{lane}.ndjson').read_text().splitlines()]
            for lane in range(2)]
    validate_windows(logs)
    if any(len(log) != trials*width for log in logs):
        raise RuntimeError('Incomplete SQLite window trials')
    for i in range(width, trials*width, width):
        if max(log[i-1]['stop'] for log in logs) > min(log[i]['start'] for log in logs):
            raise RuntimeError('SQLite trials overlap across fixture reset')
    rank_times(logs, ('start', 'stop', 'sql_start', 'sql_stop', 'point_start', 'point_stop'))
    return logs


def window_evidence(logs, source, histories, replay):
    pair = source == 8
    waves = source == 10
    trials = len(histories)
    width, reader = (1, 1) if pair else (2, 4)
    orders, outcomes = Counter(), Counter()
    by_pair = {f'{w}-{r}': Counter() for w in ([3] if pair else [2, 3]) for r in ([1] if pair else [1, 4])}
    races = []
    alternate = None
    for trial, history in enumerate(histories):
        writers, readers = [log[width*trial:width*(trial+1)] for log in logs]
        orders[''.join(str(e['job']) for e in writers)] += 1
        for w in writers:
            for r in readers:
                wi, ri = history.index(w['job']), history.index(r['job'])
                visible = bool(r['ids_before'] & (1 << (w['job']-2)))
                if visible != (wi < ri) or (visible and r['point_stop'] < w['point_start']) or (
                        not visible and w['point_stop'] < r['point_start']):
                    raise ValueError(f'SQLite visibility disagrees with witness or clocks at trial {trial}')
                if not competing_windows(w, r):
                    continue
                outcome = 'commit_first' if wi < ri else 'snapshot_first'
                outcomes[outcome] += 1
                by_pair[f"{w['job']}-{r['job']}"][outcome] += 1
                races.append(dict(trial=trial, writer=w['job'], reader=r['job'], history=history))
                # Swapping adjacent, independent events leaves every other
                # snapshot unchanged. Test both outcomes on identical clocks.
                if alternate is None and r['job'] == reader and abs(wi-ri) == 1:
                    alternate = (trial, w['job'])
    # In the two-wave schedule reader 1 cannot finish (and thus release
    # writer 2) before writer 3 reaches COMMIT. Only 32 is possible.
    expected_orders = {'32'} if waves else {'3'} if pair else {'23', '32'}
    if set(orders) != expected_orders or alternate is None:
        raise ValueError(f'Insufficient SQLite mode {source} coverage: {orders}, {len(races)} overlapping pairs')
    trial, writer = alternate
    h = histories[trial].copy()
    wi, ri = h.index(writer), h.index(reader)
    h[wi], h[ri] = h[ri], h[wi]
    batch = dict(replay=replay, trials=trials, writer_orders=orders, outcomes=outcomes,
                 schedule='free' if source == 7 else 'controlled', pair_outcomes=by_pair,
                 within_round_ratio=len(races)/(width*width*trials),
                 cross_thread_pairs=width*width*trials, races=races, alternate_trial=trial,
                 overlapping_trials=len({r['trial'] for r in races}), alternate_history=h,
                 full_trace=trace_metrics(logs))
    if waves:
        batch['target_met'] = window_target(batch, ('3-1', '2-4'))
    else:
        focused = by_pair[f'3-{reader}']
        batch.update(focused_outcomes=focused, focused_ratio=sum(focused.values())/trials)
        if source != 7:
            batch['target_met'] = window_target(batch, (f'3-{reader}',))
    return batch, writer


def check_window_trials(runner, spec, folder, traces, source):
    pair = source == 8
    name, trials, width = ('pairs', 128, 1) if pair else ('windows', 256, 2)
    mode = TX_REPLAYS.index(name)
    logs = window_logs(traces, source, trials, width)
    replay = check(runner, spec, folder, mode, logs)
    histories = window_histories(folder, name, width, trials)
    batch, writer = window_evidence(logs, source, histories, replay)
    trial = batch['alternate_trial']
    control = deepcopy(logs)
    read = control[1][width*(trial+1)-1]
    mask = read['ids_before'] ^ (1 << (writer-2))
    read['ids_after'], read['rows_after'] = mask, mask.bit_count()
    check(runner, spec, folder, mode, control, negative='torn_snapshot')
    read['ids_before'], read['rows_before'] = mask, mask.bit_count()
    other = folder/f'alternate_{name}'
    other.mkdir()
    check(runner, spec, other, mode, control)
    expected = histories.copy()
    expected[trial] = batch['alternate_history']
    if window_histories(other, name, width, trials) != expected:
        raise RuntimeError('Alternate witness must reverse only the selected commit and snapshot')
    if pair:
        # Keep the real clocks. An empty view is stable but impossible if
        # COMMIT returned before the first step began.
        control = deepcopy(logs)
        late = next((r for w, r in zip(*control) if w['point_stop'] < r['point_start']), None)
        if late is None:
            raise RuntimeError('No disjoint commit-first pair for the stale snapshot control')
        late['ids_before'] = late['ids_after'] = late['rows_before'] = late['rows_after'] = 0
        check(runner, spec, folder, mode, control, negative='disjoint')
        control = deepcopy(logs)
        early = next((r for w, r in zip(*control) if r['point_stop'] < w['point_start']), None)
        if early is None:
            raise RuntimeError('No disjoint snapshot-first pair for the future insert control')
        early['ids_before'] = early['ids_after'] = 2
        early['rows_before'] = early['rows_after'] = 1
        check(runner, spec, folder, mode, control, negative='future_insert')
    return batch


def recheck_wave_replay(folder, logs):
    # real_coverage also imports the executor's merging helpers.
    from real_coverage import checked_run, connected

    model = 'sqlite_transactions'
    source = (ROOT/f'test/model_check/{model}/spec/Trace.tla').read_text().replace('MODULE Trace', 'MODULE Audit')
    anchor = '    /\\ Matches(t,e,j)'
    source = source.replace(anchor, anchor+'\n'+sensitivity(model, logs))
    source = source.replace('====', f'TriggerReached == <>({HUNTS[model][1]})\n====')
    if (folder/'Audit.tla').read_text() != source:
        raise ValueError(f'{folder.name}: altered witness consumer')
    witness = folder/'Search_windows.witness.ndjson'
    runs = {}
    for stage, module, invariant in [('Search', 'Trace', 'NoMatch'), ('Trace', 'Audit', None)]:
        stem = stage+'_windows'
        cfg = (ROOT/f'test/model_check/sqlite_executor/spec/{stage}.cfg').read_text().replace('Mode = 0', 'Mode = 3')
        runs[stage] = checked_run(folder, stem, module, cfg, invariant)
        path = folder/(stem+'.ndjson')
        inputs = [path, folder/(stem+'.log.run.json')]
        if stage == 'Trace':
            inputs.append(witness)
        recorded = [json.loads(line) for line in path.read_text().splitlines()]
        if (json.dumps(recorded, sort_keys=True) != json.dumps(logs, sort_keys=True) or
                json.loads((folder/(stem+'.inputs.json')).read_text()) !=
                {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in inputs}):
            raise ValueError(f'{folder.name}: inconsistent {stage} inputs')
    replay = runs['Trace']
    stats = next((s for s in reversed(replay.splitlines()) if 'states generated,' in s), '')

    # Reconstruct lane cursors and visible IDs in witness order. Reset consumes
    # no event: its cursor repeats the preceding trial's final position.
    states = connected(folder, 'Search_windows', 'Trace', lambda i: 'Reset' if i % 5 == 4 else 'Consume')
    if (len(states) != len(logs[0])//2*5 or f', {len(states)} distinct states found, 0 states left on queue.' not in stats
            or f'The depth of the complete state graph search is {len(states)}.' not in replay
            or 'Finished checking temporal properties' not in replay):
        raise ValueError(f'{folder.name}: incomplete temporal replay')
    histories = [s['history'] for s in states[4::5]]
    pc = [1, 1]
    cursors = []
    for trial, history in enumerate(histories):
        if len(history) != 4 or set(history[:2]) != {3, 1} or set(history[2:]) != {2, 4}:
            raise ValueError(f'two_waves: invalid job order in trial {trial}')
        committed = []
        views = [[], [], [], []]
        for index in range(5):
            state = states[5*trial+index]
            if state != dict(pc=pc, trial=trial, history=history[:index], committed=committed, views=views):
                raise ValueError(f'{folder.name}: inconsistent witness state at trial {trial}, step {index}')
            cursors.append(pc.copy())
            if index == 4:
                break
            job = history[index]
            lane = 0 if job in (2, 3) else 1
            event = logs[lane][pc[lane]-1]
            if lane == 0:
                committed = sorted([*committed, job])
            views[job-1] = committed
            mask = sum(1 << (j-2) for j in committed)
            if (event['op'] != 'execute' or event['status'] != 0 or event['trial'] != trial or event['job'] != job or
                    event['ids_before'] != mask or event['ids_after'] != mask or
                    event['rows_before'] != mask.bit_count() or event['rows_after'] != mask.bit_count()):
                raise ValueError(f'two_waves: invalid SQL observation in trial {trial}')
            pc[lane] += 1
    printed = [line for line in runs['Search'].splitlines() if line.startswith('/\\ pc = ')]
    if (printed != [f'/\\ pc = <<{w}, {r}>>' for w, r in cursors] or
            cursors[1:] != [json.loads(line) for line in witness.read_text().splitlines()]):
        raise ValueError(f'{folder.name}: serialization disagrees with replay cursors')
    return histories, stats


def recheck_waves(dest, batch):
    """Join the real and counterfactual replays to the same raw SQL lanes."""
    folder = dest/'transactions/two_waves'
    logs = window_logs(dest/'traces', 10, 256, 2)
    histories, stats = recheck_wave_replay(folder, logs)
    expected, writer = window_evidence(logs, 10, histories, stats)
    if not expected['target_met'] or json.dumps(expected, sort_keys=True) != json.dumps(batch, sort_keys=True):
        raise ValueError('two_waves: insufficient or inconsistent SQL window evidence')
    # Only reader 4's visibility of its adjacent, overlapping writer may change.
    trial = expected['alternate_trial']
    read = logs[1][trial*2+1]
    mask = read['ids_before'] ^ (1 << (writer-2))
    read['ids_before'] = read['ids_after'] = mask
    read['rows_before'] = read['rows_after'] = mask.bit_count()
    alternate, _ = recheck_wave_replay(folder/'alternate_windows', logs)
    histories[trial] = expected['alternate_history']
    if alternate != histories:
        raise ValueError('two_waves: alternate replay must reverse only the selected adjacent pair')


def check_transactions(runner, executor, output, tree):
    model = executor.parent / 'sqlite_transactions'
    spec = model / 'spec'
    folder = output / 'transactions'
    folder.mkdir()
    for cfg in ('Search.cfg', 'Trace.cfg'):
        shutil.copyfile(executor / 'spec' / cfg, spec / cfg)
    # Counterfactual only: could the identical dirty-read observation pass
    # if the search knew the call boundaries but not the internal SQL bounds?
    relaxed = folder / 'outer_only' / model.name / 'spec'
    shutil.copytree(spec, relaxed)
    trace = relaxed / 'Trace.tla'
    source = trace.read_text()
    for old, new in [('Event(t).point_start', 'Event(t).start'), ('Event(t).point_stop', 'Event(t).stop')]:
        source = mutate(source, dict(name='outer_only', old=old, new=new))
    trace.write_text(source)
    report = dict(tree=tree, cases={})
    write_results(spec, folder, report)
    for mode, name in enumerate(TRANSACTIONS):
        # Project the accepted baseline, never a mutated or resampled run.
        full = [json.loads(line) for line in (output / f'Trace_{name}.ndjson').read_text().splitlines()]
        logs = transaction_logs(full)
        case = report['cases'][name] = trace_metrics(logs)
        case['writer_order'] = [e['job'] for e in logs[0]]
        case['first_read_nonempty'] = logs[1][0]['rows_before'] > 0
        # Trace.tla can rule out some orders even when the calls overlap.
        case['linearization_overlaps'] = sum(competing_windows(w, r) for w in logs[0] for r in logs[1])
        case['replay'] = check(runner, spec, folder, mode, logs)
        # Swap the only visible task without changing either count.
        wrong = deepcopy(logs)
        first = wrong[0][0]
        first['ids_before'] = first['ids_after'] = 3 - first['ids_before']
        check(runner, spec, folder, mode, wrong, negative='wrong_id')
        if name == 'visible_first':
            wrong = deepcopy(logs)
            reader = wrong[1][0]
            reader['ids_before'] = reader['ids_after'] = 1
            check(runner, spec, folder, mode, wrong, negative='reader_id')
            later = logs[1][1]
            later['ids_before'] = later['ids_after'] = later['ids_before'] - 2
            later['rows_before'] = later['rows_after'] = later['rows_before'] - 1
            check(runner, spec, folder, mode, logs, negative='lost_insert')
            continue
        w, r = sql_overlap(logs, name)[-1]
        r['rows_before'] = r['rows_after'] = w['rows_after']
        r['ids_before'] = r['ids_after'] = w['ids_after']
        check(runner, spec, folder, mode, logs, negative='uncommitted')
        case['outer_only_control'] = check(runner, relaxed, folder/'outer_only', mode, logs)
    batches = ('windows', 'pairs', 'contended', 'two_waves')
    for source, name in enumerate(batches, 7):
        # Four-job cohorts reuse the free model but never its witnesses.
        dest = folder/name if source >= 9 else folder
        dest.mkdir(exist_ok=True)
        report[name] = check_window_trials(runner, spec, dest, output/'traces', source)
    report['coverage'] = audit(model, folder, report['cases'])
    pairs = report['pairs']
    pairs['overlap_ratio'] = pairs['focused_ratio']
    ratios = {name: c['linearization_overlaps']/c['cross_thread_pairs'] for name, c in report['cases'].items()}
    for name in batches:
        batch = report[name]
        ratios[name] = len(batch['races'])/batch['full_trace']['cross_thread_pairs']
    report['coverage']['boundary_ratios'] = ratios
    report['coverage']['below_boundary_target'] = [name for name, ratio in ratios.items() if ratio < .2]
    report['coverage']['no_window_overlap'] = [name for name, case in report['cases'].items()
                                               if not case['linearization_overlaps']]
    if set(report['coverage']['low_overlap']) - {'visible_first'}:
        raise RuntimeError('Insufficient transaction overlap')
    report['trace_negatives'] = sorted(str(p.relative_to(folder).with_suffix(''))
                                       for dest in (folder, folder/'contended', folder/'two_waves') for p in dest.glob('Search_*.log')
                                       if p.stem[7:] not in TX_REPLAYS)
    report['exploration'] = bfs(runner, spec/'MC.tla', (spec/'MC.cfg').read_text(), folder, 'MC')
    pair_cfg = (spec/'Pair.cfg').read_text()
    pairs['premises'] = {}
    for invariant in ('NoSnapshotFirst', 'NoCommitFirst'):
        cfg = pair_cfg.split('INVARIANTS')[0] + f'INVARIANT {invariant}\n'
        pairs['premises'][invariant] = bfs(runner, spec/'MC.tla', cfg, folder, 'MC_pairs_'+invariant, invariant)
    pairs['exploration'] = bfs(runner, spec/'MC.tla', pair_cfg, folder, 'MC_pairs')
    report['hunt'] = hunt(runner, spec, folder, TRANSACTIONS)
    report['model_mutations'] = controls(runner, spec, folder)
    return report


def implementation_control(work, spec, output, runner, command, env):
    model = spec.parent.name
    if model == 'sqlite_crash':
        path = work/'workspace_db/task_create.odin'
        fault = 'omit_history'
        folder = output/fault
        folder.mkdir()
        path.write_text(mutate(path.read_text(), dict(name=fault,
            old='return append_task_created_history(store, workspace, task, subject), .None', new='return sql.OK, .None')))
        crash_probes.capture(work, env, folder, [3])
        logs, _ = merge(folder, 3, model)
        check(runner, spec, folder, 3, logs, negative=fault)
        for lane in logs:
            for event in lane:
                if event['op'] not in ('sync', 'recover', 'reopen', 'check'):
                    continue
                if event['history'] or event['history_floor']:
                    raise RuntimeError('History mutation did not take effect')
                event['history'] = event['value']
                if event['op'] != 'reopen':
                    event['history_floor'] = event['value']
        check(runner, spec, folder, 3, logs)
        return {fault: ['after_commit']}
    if model == 'sqlite_transactions':
        path = work / 'workspace_db/probe_test.odin'
        old, new = 'id     = request.request_id,', 'id     = probe_pair ? request.request_id : 5 - request.request_id,'
        fault = 'swap_inserts'
    elif model == 'sqlite_rollback':
        path = work / 'workspace_db/executor_linux.odin'
        old, new = 'if rc != sql.OK do destroy_command_output(&job.result.command)', ''
        fault = 'retain_failed_frame'
    elif model in ('group_commit', 'concurrent_groups'):
        path = work / 'workspace_db/commands.odin'
        old, new = 'frame^ = {audience, scope,', 'frame^ = {audience, scope + 1,'
        if model == 'concurrent_groups':
            new = 'frame^ = {audience, scope == 2 ? scope + 1 : scope,'
        fault = 'shift_scope'
    elif model == 'admission':
        path = work / 'workspace_db/executor_linux.odin'
        old = 'remaining = repeat_remaining\n\t\t\t\tif rejection != nil do rejection^ = .Connection_Limit'
        new = old.replace('.Connection_Limit', '.Worker_Limit')
        fault = 'wrong_budget_owner'
    elif model == 'stream_return':
        path = work / 'sqlite_task_commands.odin'
        old, new = 'if frame.audience == .Requester {', 'if frame.audience != .Requester {'
        fault = 'swap_audiences'
    elif model == 'starvation':
        path = work / 'nbio/nbio_internal_linux.odin'
        old, new = 'queue.pop_front(&io.completed)', 'queue.pop_back(&io.completed)'
        fault = 'fresh_first'
    else:
        return {}
    folder = output / fault
    folder.mkdir()
    path.write_text(mutate(path.read_text(), dict(name=fault, old=old, new=new)))
    subprocess.run(command, cwd=work, env=dict(env, NRC_EXECUTOR_TRACES=str(folder)), timeout=300, check=True)
    if model == 'admission':
        mode = CASES[model].index('bytes')
        logs, _ = merge(folder, mode, model)
        refused, = [e for e in logs[2] if e['op'] == 'attempt' and e['job'] == 2]
        if refused['accepted'] or refused['status'] != 3:
            raise RuntimeError('Missing repeat-writer byte refusal attributed to the worker')
        check(runner, spec, folder, mode, logs, negative=fault)
        refused['status'] = 2
        check(runner, spec, folder, mode, logs)
        return {fault: ['bytes']}
    if model == 'sqlite_transactions':
        for mode, name in enumerate(TRANSACTIONS):
            original = CASES['sqlite_executor'].index(name)
            full, _ = merge(folder, original, 'sqlite_executor')
            # The original queue and row-count contract still accepts this exact run.
            check(runner, spec.parent.parent/'sqlite_executor/spec', folder, original, full)
            logs = transaction_logs(full)
            first = logs[0][0]
            if not (first['rows_before'] == first['rows_after'] == 1 and
                    first['ids_before'] == first['ids_after'] == 4 - first['job']):
                raise RuntimeError('Expected the other task in the first writer snapshot')
            check(runner, spec, folder, mode, logs, negative=fault)
        return {fault: TRANSACTIONS}
    for mode in range(len(CASES[model])):
        logs, _ = merge(folder, mode, model)
        if model == 'sqlite_rollback':
            received = next(e for e in logs[2] if e['op'] == 'receive' and e['job'] == 1)
            detected = received['status'] == {8: 778, 9: 10}.get(mode, 19) and received['frames'] == 1
        elif model in ('group_commit', 'concurrent_groups'):
            observed = next(e for e in logs[0] if e['op'] == 'stage' and e['job'] == 2)
            detected = observed['scope'] == observed['job'] + 1
        elif model == 'stream_return':
            peer = next(e for e in logs[2] if e['op'] == 'disconnect' and e['job'] == 2)
            n = peer['counter']
            detected = (n in (1, 3) and peer['failed'] and peer['bytes'] == 18*n
                        and peer['sequence'] == (0x11 if n == 1 else 0x111213))
        else:
            detected = [e['own_writes'] for e in logs[2] if e['op'] == 'tick' and 2 <= e['job'] <= 16] == [1]*15
        if not detected:
            raise RuntimeError(f'{fault}: expected implementation effect missing')
        check(runner, spec, folder, mode, logs, negative=fault)
        if model == 'sqlite_rollback':
            # Keep the mutant's schedule. Repair just the failed output on
            # both sides of the queue to isolate the reason for rejection.
            repaired = deepcopy(logs)
            for lane, op in [(0, 'result'), (2, 'receive')]:
                event = next(e for e in repaired[lane] if e['op'] == op and e['job'] == 1)
                if event['frames'] != 1:
                    raise RuntimeError('Missing retained frame at '+op)
                event['frames'] = 0
            check(runner, spec, folder, mode, repaired)
    return {fault: CASES[model]}


def rolling_evidence(logs):
    workers = logs[2:]
    releases = [[e for e in owner if e['op'] == 'release'] for owner in workers]
    pairs = list(zip(*releases, strict=True))[8:20]
    hits = sum(max(a['start'], b['start']) < min(a['stop'], b['stop']) for a, b in pairs)
    refills = []
    for owner in workers:
        replacements = []
        for i, e in enumerate(owner):
            if e['op'] != 'release' or e['sequence'] % 100 > 21:
                continue
            nxt = owner[i+1]
            if (nxt['op'], nxt['job'], nxt['sequence']) != ('enqueue', e['job'], e['sequence']+3):
                raise ValueError('missing immediate same-queue replacement')
            replacements.append(nxt)
        if len(replacements) != 42:
            raise ValueError('incomplete rolling window')
        refills.append(replacements)
    # Exclude the startup and tail, even if one worker runs far ahead.
    start = max(batch[0]['stop'] for batch in refills)
    stop = min(batch[-1]['start'] for batch in refills)
    offered = {e['sequence']: e['stop'] for batch in refills for e in batch if start < e['start'] and e['stop'] < stop}
    served = Counter()
    for lane in logs[:2]:
        for visit, peer in zip(lane, lane[1:]):
            # The next visit on this lane must take a replacement already
            # waiting on the other port before this visit began.
            if (visit['counter'] == peer['counter'] == 1 and visit['job'] != peer['job']
                    and visit['sequence'] in offered and peer['sequence'] in offered
                    and max(offered[visit['sequence']], offered[peer['sequence']]) < visit['start']
                    and visit['stop'] < stop):
                served[visit['job']] += 1
    return dict(paired_releases=len(pairs), overlapping_releases=hits,
                shared_service=[served[q] for q in range(1, 5)])


def sweep_evidence(name, logs):
    # Use the original clock: ranks preserve order but not durations.
    workers = logs[2:]
    offers = {e['sequence']: e for owner in workers for e in owner if e['op'] == 'enqueue'}
    visits = {e['sequence']: e for lane in logs[:2] for e in lane if e['counter'] == 1}
    overlaps = slower = 0
    previous_stop = -1
    for turn in range(1, 7):
        sweep = [visits[100*q + turn] for q in range(1, 5)]
        start = min(e['start'] for e in sweep)
        if start <= previous_stop:
            raise ValueError(f'{name}: interleaved sweeps at turn {turn}')
        previous_stop = max(e['stop'] for e in sweep)
        # At least two jobs on each queue before either lane enters; even
        # after the four pops every queue therefore still has work.
        for q in range(1, 5):
            window = 2 if name == 'asymmetric' and q % 2 == 0 else 3
            if offers[100*q + turn + window-1]['stop'] >= start:
                raise ValueError(f'{name}: missing backlog on queue {q} in sweep {turn}')
        a, b, r, s = sweep
        overlaps += any(max(w['start'], read['start']) < min(w['stop'], read['stop'])
                        for w in (a, b) for read in (r, s))
        if turn > 1:  # Exclude opening SQLite handles.
            slower += a['stop'] - a['start'] >= 2 * max(e['stop'] - e['start'] for e in (b, r, s))
    evidence = dict(overlaps=overlaps)
    if name == 'asymmetric':
        evidence['slower_writer'] = slower
    if name == 'full_ports':
        retries = 0
        for owner in workers:
            for i, e in enumerate(owner):
                if e['op'] != 'refuse':
                    continue
                release, retry = owner[i+1:i+3]
                if (release['op'], release['job'], retry['op'], retry['sequence']) != (
                        'release', e['job'], 'enqueue', e['sequence']):
                    raise ValueError('wrong retry after port saturation')
                retries += 1
        evidence['retries'] = retries
    if name == 'loaded_shutdown':
        stops = []
        for owner in workers:
            close, = [e for e in owner if e['op'] == 'close']
            rejected, = [e for e in owner if e['op'] == 'refuse']
            if rejected['start'] <= close['stop']:
                raise ValueError('missing post-close submission')
            stops.append(rejected['stop'])
        evidence['after_close'] = sum(e['start'] > max(stops) for e in visits.values())
        evidence['persisted'] = workers[0][-1]['counter']
    return evidence


def validate_rolling(report):
    rolling = report['cases']['rolling']
    hits = rolling['overlapping_releases']
    service = rolling['shared_service']
    if (rolling['paired_releases'] != 12 or type(hits) is not int or not 3 <= hits <= 12
            or len(service) != 4 or any(type(n) is not int or not 2 <= n <= 21 for n in service)
            or report['model_mutations']['Progress'] != {'cycle': 'Progress'}
            or any(f'Search_rolling_{op}' not in report['trace_negatives']
                   for op in ('receive', 'release', 'enqueue', 'credits'))):
        raise ValueError(f'insufficient rolling service evidence: {hits}/12, {service}')
    for name in SWEEPS:
        evidence = report['cases'][name]['sweeps']
        if (any(type(n) is not int for n in evidence.values()) or not 2 <= evidence['overlaps'] <= 6
                or f'Search_{name}_altered' not in report['trace_negatives']
                or name == 'asymmetric' and not 3 <= evidence['slower_writer'] <= 5
                or name == 'full_ports' and evidence['retries'] != 24
                or name == 'loaded_shutdown' and (evidence['after_close'], evidence['persisted']) != (12, 18)):
            raise ValueError(f'insufficient sweep evidence: {name}: {evidence}')
    if ('Search_loaded_shutdown_credits' not in report['trace_negatives']
            or 'Search_loaded_shutdown_wrong_lane' not in report['trace_negatives']
            or report['model_mutations']['Restored'] != {'action': 'Restored'}
            or report['model_mutations']['Drain'] != {'cycle': 'Drain'}
            or report['model_mutations']['Capacity']['invariant'] != 'Capacity'):
        raise ValueError('missing pressure or shutdown control')


def wake_pairs(model, mode, logs, case):
    writer, reader, worker = logs
    if model == 'stream_return':
        # The release carries the *following* rearm separately. Never widen
        # the release across the rendezvous or count that wait as work.
        publications = [e for e in writer if e['op'] == 'publish' and e['job'] == 1][1:]
        consumes = [e for e in writer if e['op'] == 'consume' and e['more']]
        returns = [(e, worker[i+1]) for i, e in enumerate(worker) if e['op'] == 'release' and e['more']]
        pairs = []
        for pub, pop, (release, receive) in zip(publications, consumes, returns, strict=True):
            start, stop = release['point_start'], release['point_stop']
            if release['found'] is not True:
                raise ValueError('Missing stream wake after publication and rearm')
            if not (max(release['stop'], pop['stop']) <= min(start, pub['start']) and
                    start < stop and max(stop, pub['stop']) <= receive['start'] and
                    receive['op'] == 'receive' and receive['job'] == 1):
                raise ValueError('Invalid spool return, rearm or next receive order')
            pairs.append((pub, dict(start=start, stop=stop)))
        case['replies'] = next(e['counter'] for e in worker if e['op'] == 'disconnect' and e['job'] == 1)
    else:
        # Both lanes publish to one wake before the fixture lets the worker
        # proceed. Which worker boundary surrounds the batch depends on mode.
        begin, end = ('fill', 'take') if model == 'budget' else (
            ('pre', 'pre', 'tick', 'fill', 'pre')[mode], ('poll', 'poll', 'take', 'take', 'tick')[mode])
        before = next(e for e in worker if e['op'] == begin)
        after = next(e for e in worker if e['op'] == end)
        pairs = list(zip(writer[:2], reader[:2], strict=True))
        if ([(a['job'], b['job']) for a, b in pairs] != [(1, 49), (33, 50)] or
                any(e['op'] != 'publish' or not before['stop'] <= e['start'] < e['stop'] <= after['start']
                    for pair in pairs for e in pair)):
            raise ValueError('Missing paired publications in the worker turn')
        if model == 'budget':
            case['waves'] = [[e['counter'], e['found']] for e in worker if e['op'] == 'wave']
        else:
            case['poll_db'] = next((e['found'] for e in worker if e['op'] == 'poll'), None)
    if (len(pairs) != 2 or any(e['start'] >= e['stop'] for pair in pairs for e in pair) or
            max(e['stop'] for e in pairs[0]) > min(e['start'] for e in pairs[1])):
        raise ValueError('Invalid or interleaved wake rounds')
    return pairs


def load_pairs(mode, logs, case):
    writer, _, worker = logs
    pairs = []
    for index, turn in enumerate(range(2, 17) if mode else range(3, 17, 2)):
        job = 65 + 2 * index
        pub, = [e for e in writer if e['op'] == 'publish' and e['job'] == job]
        submit, = [e for e in worker if e['op'] == 'submit' and e['job'] == job]
        tick, = [e for e in worker if e['op'] == 'tick' and e['job'] == turn]
        post, = [e for e in worker if e['op'] == 'post' and e['job'] == turn]
        # The tick observation follows a join. Count only worker_wait_io itself.
        start, stop = tick['point_start'], tick['point_stop']
        if not (submit['stop'] <= start < stop <= tick['start'] and
                submit['stop'] <= pub['start'] < pub['stop'] <= tick['start'] and
                tick['counter'] == turn * 1024 - 1 and tick['own_slots'] == 1 and
                not tick['own_writes'] and tick['found'] and post['counter'] == 1 and not post['credits']):
            raise ValueError('Missing publication, FIFO callback service or post-tick drain')
        pairs.append((pub, dict(start=start, stop=stop)))
    case['served'] = sum(e['counter'] for e in worker if e['op'] == 'post')
    tick['own_writes'] = 1  # A send from an earlier turn survived the full wave.
    return pairs


def descriptor_pairs(model, mode, logs, case):
    writer, reader, worker = logs
    if model == 'wakeup':
        write, = [e for e in writer if e['op'] == 'write']
        drain, = [e for e in worker if e['op'] == 'drain']
        poll, = [e for e in worker if e['op'] == 'poll']
        claim, = [e for e in reader if e['op'] == 'claim']
        if not (claim['found'] and poll['found'] and worker[-1]['counter'] == 3):
            raise ValueError('Missing coalesced reader, readable poll or final delivery')
        case['ready_scans'] = sum(e['found'] for e in worker if e['op'] == 'scan')
        poll['found'] = False
        return [(write, poll if mode else drain)]

    # No waits between push and pending exchange or between drain and scan.
    # Exclude the following poll, which could hide non-overlapping operations.
    pairs = []
    case['lane_hits'] = [0, 0]
    for i, refill in enumerate(worker):
        if refill['op'] != 'refill':
            continue
        lane = refill['job'] - 1
        log = logs[lane]
        k, = [k for k, e in enumerate(log) if e['op'] == 'publish' and e['counter'] == refill['counter']]
        pub, claim = log[k:k+2]
        drain = worker[i+1]
        scan = next(e for e in worker[i+2:] if e['op'] == 'scan' and e['job'] == 2)
        if not (claim['op'] == 'claim' and drain['op'] == 'drain' and pub['found'] and
                refill['stop'] <= min(pub['start'], drain['start'])):
            raise ValueError('Invalid refill race')
        pairs.append((dict(start=pub['start'], stop=claim['stop']), dict(start=drain['start'], stop=scan['stop'])))
        case['lane_hits'][lane] += max(pub['start'], drain['start']) < min(claim['stop'], scan['stop'])
    delivered = [e for e in worker if e['op'] == 'deliver' and e['counter']]
    if sorted(e['counter'] for e in delivered) != list(range(1, 13)) or worker[-2]['op'] != 'sample' or worker[-2]['found']:
        raise ValueError('Missing refill delivery or quiet final sample')
    delivered[-1]['counter'] -= 2  # Replay the previous generation of this lane.
    return pairs


def contention_cases(model):
    counts = Counter()
    for mode in CONTENTION[model]:
        counts[mode] += 1
        suffix = '' if counts[mode] == 1 else f'_{counts[mode]}'
        yield mode, 'contended_' + CASES[model][mode] + suffix


def contention_control(model, mode, logs, case):
    """Measure the original intervals and change one observation for the negative replay."""
    if model == 'group_commit':
        commit, = [e for e in logs[0] if e['op'] == 'commit']
        snapshot, after = [e for e in logs[2] if e['op'] == 'snapshot']
        if after['start'] <= commit['stop']:
            raise RuntimeError('Missing post-commit group visibility control')
        pairs = [(commit, snapshot)]
        case['visible_mask'] = snapshot['counter']
        case['final_mask'] = after['counter']
        snapshot['counter'] = 1  # Never a complete group in these schedules.
    elif model == 'admission':
        write, = [e for e in logs[0] if e['op'] == 'write']
        attempt, = [e for e in logs[2] if e['op'] == 'attempt' and e['job'] == 2]
        pairs = [(write, attempt)]
        case['accepted'] = attempt['accepted']
        attempt['credits'] += 1
    elif model == 'starvation':
        pairs = load_pairs(mode, logs, case)
    elif model in ('wakeup', 'rearm'):
        pairs = descriptor_pairs(model, mode, logs, case)
    elif model in ('stream_return', 'event_loop', 'budget'):
        pairs = wake_pairs(model, mode, logs, case)
        if model == 'stream_return':
            pairs[0][0]['more'] = False  # Premature end on chunk two.
        else:
            pairs[0][0]['counter'] -= 1  # Lost one completion from the first batch.
    else:
        producers = [[e for e in lane if e['op'] == 'enqueue'] for lane in logs[2:]]
        pairs = list(zip(*producers))
        if len(pairs) != 5:
            raise RuntimeError('Expected five paired submissions per port')
        # Require dispatch on different ports, not just overlap during queue fill.
        case['peer_visits'] = sum(a['counter'] > 0 and b['counter'] > 0 and a['job'] + 2 != b['job']
                                  and max(a['start'], b['start']) < min(a['stop'], b['stop'])
                                  for a in logs[0] for b in logs[1])
        producers[1][0]['sequence'] += 1
    case['focused_pairs'] = len(pairs)
    case['focused_overlaps'] = sum(max(a['start'], b['start']) < min(a['stop'], b['stop']) for a, b in pairs)


def contention_summary(model, cases):
    width = {'fairness': 5, 'stream_return': 2, 'event_loop': 2, 'budget': 2, 'rearm': 10}.get(model, 1)
    attempts = overlaps = 0
    outcomes = set()
    for mode, label in contention_cases(model):
        if model == 'starvation':
            width = (7, 15)[mode]
        case = cases[label]
        hits = case['focused_overlaps']
        if not case['replay'] or case['focused_pairs'] != width or type(hits) is not int or not 0 <= hits <= width:
            raise ValueError(f'incomplete contention evidence: {label}')
        attempts += width
        overlaps += hits
        if model == 'fairness':
            visits = case['peer_visits']
            if type(visits) is not int or visits < 0:
                raise ValueError(f'invalid peer service count: {label}')
            if visits and hits:
                outcomes.add('peer_service')
        elif model == 'group_commit':
            if case['final_mask'] != {0: 5, 1: 0, 2: 5, 6: 7}[mode]:
                raise ValueError(f'wrong post-commit visibility: {label}')
            if hits and case['final_mask']:
                outcomes.add('committed')
        elif model == 'stream_return':
            if case['replies'] != (3 if mode == 0 else 0):
                raise ValueError(f'wrong stream delivery: {label}')
            if hits:
                outcomes.add('delivered' if case['replies'] else 'suppressed')
        elif model == 'event_loop':
            if case['poll_db'] is not (True, True, False, True, None)[mode]:
                raise ValueError(f'wrong DB poll result: {label}')
            if hits:
                outcomes.add('poll' if case['poll_db'] is not None else 'backlog')
        elif model == 'budget':
            waves = ([63], [64], [64, 1], [64, 64, 1])[mode]
            if case['waves'] != [[n, i < len(waves)-1] for i, n in enumerate(waves)]:
                raise ValueError(f'wrong callback count or wake: {label}')
            if hits:
                outcomes.add('rearmed' if len(waves) > 1 else 'quiet')
        elif model == 'starvation':
            if case['served'] != 63 + width:
                raise ValueError(f'wrong post-tick service: {label}')
            if hits:
                outcomes.add(CASES[model][mode])
        elif model == 'wakeup':
            if case['ready_scans'] != (0 if mode else 2):
                raise ValueError(f'wrong worker scan: {label}')
            if hits:
                outcomes.add('late_poll' if mode else 'resignal')
        elif model == 'rearm':
            lanes = case['lane_hits']
            if len(lanes) != 2 or any(type(n) is not int or not 0 <= n <= 5 for n in lanes) or sum(lanes) != hits:
                raise ValueError(f'invalid overlapping refill count: {label}')
            outcomes.update(lane for lane, n in zip(('writer', 'reader'), lanes) if n)
        else:
            if case['accepted'] is not (mode not in (1, 3)):
                raise ValueError(f'wrong admission outcome: {label}')
            if hits:
                outcomes.add('accepted' if case['accepted'] else 'refused')
    required = {'group_commit': {'committed'}, 'fairness': {'peer_service'}, 'admission': {'accepted', 'refused'},
                'budget': {'rearmed', 'quiet'}, 'starvation': {'alternating', 'both_drains'},
                'wakeup': {'late_poll', 'resignal'}, 'rearm': {'writer', 'reader'},
                'stream_return': {'delivered', 'suppressed'}, 'event_loop': {'poll', 'backlog'}}
    return dict(attempts=attempts, overlapping=overlaps, outcomes=sorted(outcomes),
                target_met=overlaps * 5 >= attempts and outcomes == required[model])


def archive_inputs(name):
    cases = CASES.get(name, [])
    inputs = {f'Search_{case}.ndjson': (mode, case, False) for mode, case in enumerate(cases)}
    if name == 'sqlite_executor':
        for stem, case in EXECUTOR_CONTROLS.items():
            inputs[stem+'.ndjson'] = (cases.index(case), case, stem[len('Search_'+case+'_'):])
    if name in CONTENTION:
        for mode, label in contention_cases(name):
            inputs[f'Search_{label}.ndjson'] = (mode, label, False)
            inputs[f'Search_{label}_contention.ndjson'] = (mode, label, 'contention')
    if name in group_replay.PLANS:
        inputs.update(group_replay.archive_inputs(name))
    return inputs


def replay_archive(runner, model, prior, archive, accepts, recorded=None):
    archive.mkdir()
    checked = {}
    inputs = archive_inputs(model.name)
    for filename in inputs if recorded is None else recorded:
        mode, case, negative = inputs[filename]
        path = prior / filename
        if recorded is None and not path.exists():
            continue
        logs = [json.loads(line) for line in path.read_text().splitlines()]
        check(runner, model/'spec', archive, mode, logs, label=case, negative=negative)
        evidence = checked[str(path)] = {'tlc': not negative}
        if accepts:
            evidence['reference'] = accepts(case, logs)
            if evidence['reference'] is not (not negative):
                raise RuntimeError(f'Archived reference disagreement: {path}')
            if case in TRANSACTIONS and not negative:
                tx = model.parent/'sqlite_transactions/spec'
                for cfg in ('Search.cfg', 'Trace.cfg'):
                    shutil.copyfile(model/'spec'/cfg, tx/cfg)
                dest = archive/'transactions'
                dest.mkdir(exist_ok=True)
                check(runner, tx, dest, TRANSACTIONS.index(case), transaction_logs(logs))
                evidence['transaction'] = True
    return checked


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--model', choices=CASES, default='sqlite_executor')
    parser.add_argument('--recheck-from', nargs='+', action='append', default=[], metavar='DIR_OR_TRACE')
    parser.add_argument('--replay-order', metavar='INPUTS_JSON', help='only replay this admission order and its subsequences')
    args = parser.parse_args()
    if args.replay_order is not None and (args.model != 'admission' or args.recheck_from):
        parser.error('--replay-order requires --model admission without --recheck-from')
    cases = CASES[args.model]
    test = {'sqlite_executor': 'test_executor_timeboxes', 'group_commit': 'test_group_timeboxes',
            'sqlite_crash': 'test_crash_recovery',
            'sqlite_rollback': 'test_failure_timeboxes',
            'concurrent_groups': 'test_concurrent_timeboxes', 'admission': 'test_admission_timeboxes',
            'fairness': 'test_fairness_timeboxes', 'stream_return': 'test_stream_timeboxes',
            'wakeup': 'test_wakeup_timeboxes', 'rearm': 'test_rearm_timeboxes',
            'budget': 'test_budget_timeboxes', 'event_loop': 'test_loop_timeboxes',
            'starvation': 'test_load_timeboxes', 'duplex': 'test_duplex_timeboxes',
            'recovery': 'test_recovery_timeboxes', 'close_reuse': 'test_reuse_timeboxes'}[args.model]
    with campaign_report(ROOT, args.model.replace('_', '-'), args) as (work, output, report):
        model = work / 'test/model_check' / args.model
        spec = model / 'spec'
        if args.model == 'sqlite_executor' or args.model in CAMPAIGNS:
            report['contracts'] = contracts(work, args.model, cases)
        write_results(spec, output, report)
        instrument(work, model)
        instrument_handoffs(work, model)
        traces = output / 'traces'
        traces.mkdir()
        env = dict(os.environ, HEGEL_LIBHEGEL_PATH=pinned_hegel(ROOT, work), NRC_EXECUTOR_TRACES=str(traces))
        if args.replay_order is not None:
            runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'], cwd=work, text=True).strip()
            report['release_orders'] = executor_replay.explore_orders(work, output, runner, env, args.replay_order)
            report['status'] = 'passed'
            return
        package, prefix = ('.', 'main') if args.model in ('stream_return', 'budget', 'event_loop', 'starvation', 'close_reuse') else ('workspace_db', 'workspace_db')
        if args.model in ('duplex', 'recovery'):
            package = prefix = 'nbio'
        command = ['./test/run_odin_tests.sh', package, f'-define:ODIN_TEST_NAMES={prefix}.{test}']
        if args.model == 'sqlite_crash':
            crash_probes.capture(work, env, traces, range(len(cases)))
        else:
            subprocess.run(command, cwd=work, env=env, timeout=300, check=True)
        runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'], cwd=work, text=True).strip()
        accepts = None
        if args.model == 'sqlite_executor':
            accepts = runpy.run_path(str(work/'test/executor_reference.py'))['accepts']
        if args.recheck_from:
            report['rechecked'] = {}
            for index, (prior, *recorded) in enumerate(args.recheck_from):
                report['rechecked'].update(replay_archive(runner, model, Path(prior), output/f'archive_{index}',
                                                          accepts, recorded or None))
        report['cases'] = {}
        for mode, name in enumerate(cases):
            logs, coverage = merge(traces, mode, args.model)
            report['cases'][name] = coverage
            coverage['replay'] = check(runner, spec, output, mode, logs)
            if args.model in io_intervals.MODELS:
                io_intervals.check(runner, spec, output, report, traces, args.model, mode, name)
            baseline = deepcopy(logs)
            # Corrupt only the implementation reading, leaving the request,
            # aggregate balances and subsequent delivery intact.
            reading = {('admission', 'bytes'): ('attempt', 'charge'),
                       ('admission', 'stream_pressure'): ('close', 'autocommit'),
                       ('admission', 'connection_bytes'): ('publish', 'own_slots'),
                       ('fairness', 'full_ports'): ('visit', 'own_slots'),
                       ('fairness', 'spool_first'): ('return', 'own_slots'),
                       ('fairness', 'loaded_shutdown'): ('close', 'found'),
                       ('group_commit', 'deferred_fk'): ('commit', 'counter'),
                       ('group_commit', 'constraint'): ('resolve', 'own_slots'),
                       ('concurrent_groups', 'held_stream'): ('release', 'own_slots'),
                       ('concurrent_groups', 'rollback_stream'): ('resolve', 'own_slots'),
                       ('close_reuse', 'late_data'): ('ready', 'rows_before'),
                       ('stream_return', 'live'): ('submit', 'found'),
                       ('rearm', 'refill'): ('refill', 'counter'),
                       ('recovery', 'cancel_error'): ('cancel', 'cancelled'),
                       ('sqlite_crash', 'after_receive'): ('receive', 'queue_empty')}.get((args.model, name))
            if reading:
                op, field = reading
                control = deepcopy(logs)
                event = next(e for lane in control for e in lane if e['op'] == op)
                value = event[field]
                event[field] = not value if isinstance(value, bool) else value + 1
                check(runner, spec, output, mode, control, negative=op+'_'+field)
            if args.model == 'sqlite_crash':
                coverage['recovered'] = logs[1][-2]['value']
                coverage['final'] = logs[1][-1]['value']
                for op, field in [('recover', 'value'), ('check', 'history'), ('reopen', 'value'), ('recover', 'receipts')]:
                    control = deepcopy(logs)
                    event = next(e for lane in control for e in lane if e['op'] == op)
                    event[field] ^= 1
                    check(runner, spec, output, mode, control, negative=op+'_'+field)
            if name.startswith('race_commit_'):
                commit = next(e for e in logs[0] if e['op'] == 'commit' and e['job'] == 1)
                snapshot = next(e for e in logs[1] if e['op'] == 'snapshot')
                coverage['competing'] = max(commit['start'], snapshot['start']) < min(commit['stop'], snapshot['stop'])
            if args.model == 'sqlite_rollback' and mode >= 8:
                site = {8: 'flush', 9: 'commit', 10: 'rollback'}[mode]
                for op, job, field, wrong in [(site, 1, 'fault_code', 0), ('restart', 2, 'status', 4),
                                               ('stage', 2, 'found', mode == 10),
                                               ('receive', 1, 'status', 23 if mode == 10 else 0)]:
                    control = deepcopy(logs)
                    event = next(e for lane in control for e in lane if e['op'] == op and e['job'] == job)
                    event[field] = wrong
                    check(runner, spec, output, mode, control, negative=op+'_'+field)
            if args.model == 'sqlite_rollback' and mode <= 4:
                for op, job, field, wrong in [('snapshot', 3, 'counter', 1), ('reread', 3, 'counter', 2),
                                               ('observe', 1, 'counter', 1), ('stage', 2, 'found', False),
                                               ('receive', 1, 'status', 0), ('release', 1, 'counter', 1)]:
                    control = deepcopy(logs)
                    event = next(e for lane in control for e in lane if e['op'] == op and e['job'] == job)
                    event[field] = wrong
                    check(runner, spec, output, mode, control, negative=op+'_'+field)
            if name in ('long_reader', 'long_writer'):
                pairs = sql_overlap(logs, name)
                coverage['sql_overlap_pairs'] = [[w['job'], r['job']] for w, r in pairs]
                # Change the last overlapping read so a later read cannot
                # independently reject the mutation through monotonicity.
                w, r = pairs[-1]
                r['rows_before'] = r['rows_after'] = w['rows_after']
                r['ids_before'] = r['ids_after'] = w['ids_after']
                check(runner, spec, output, mode, logs, negative='uncommitted')
                logs = deepcopy(baseline)
                first = next(e for e in logs[1] if e['op'] == 'execute' and e['job'] == 1)
                first['rows_after'] += 1
                check(runner, spec, output, mode, logs, negative='changed_snapshot')
                first['rows_before'] = first['rows_after'] = 2
                first['ids_before'] = first['ids_after'] = 3
                check(runner, spec, output, mode, logs, negative='future_write')
            if name == 'merge':
                received = next(e for e in logs[2] if e['op'] == 'receive' and e['job'] == 1)
                received['key'] = str(int(received['key']) + (1 << 32))
                check(runner, spec, output, mode, logs, negative='generation')
                logs = deepcopy(baseline)
                next(e for log in logs for e in log if e['op'] == 'finish')['counter'] += 1
                check(runner, spec, output, mode, logs, negative='frontier')
                logs = deepcopy(baseline)
                next(e for e in logs[2] if e['op'] == 'empty')['job'] = 2
                check(runner, spec, output, mode, logs, negative='lane_order')
            if name == 'cancel_data':
                i = next(i for i, e in enumerate(logs[2]) if e['op'] == 'callback' and e['job'] == 3)
                logs[2].insert(i, logs[2][i])
                check(runner, spec, output, mode, logs, negative='duplicate')
                logs = deepcopy(baseline)
            if name == 'constraint':
                logs[2].remove(next(e for e in logs[2] if e['op'] == 'observe'))
                check(runner, spec, output, mode, logs, negative='missing_observation')
                for field in ('scope', 'audience', 'payload'):
                    logs = deepcopy(baseline)
                    next(e for e in logs[2] if e['op'] == 'receive' and e['frames'])[field] ^= 1
                    check(runner, spec, output, mode, logs, negative=field)
                logs = deepcopy(baseline)
            if name == 'mixed':
                next(e for e in logs[1] if e['op'] == 'reread')['counter'] += 1
                check(runner, spec, output, mode, logs, negative='snapshot')
            if name in ('success', 'mixed'):
                for job, expected, wrong in ([(4, 1, 2)] if name == 'success' else [(6, 2, 3), (7, 3, 2)]):
                    logs = deepcopy(baseline)
                    hit = next(e for e in logs[2] if e['op'] == 'receive' and e['job'] == job)
                    assert hit['found'] and hit['task_id'] == expected
                    hit['task_id'] = wrong
                    check(runner, spec, output, mode, logs, negative=f'wrong_task_{job}')
            if name in ('deferred_fk', 'rollback_stream'):
                for field in ('counter', 'autocommit'):
                    logs = deepcopy(baseline)
                    rollback = next(e for e in logs[0] if e['op'] == 'rollback')
                    assert rollback['autocommit']
                    rollback[field] = False if field == 'autocommit' else rollback[field] ^ 1
                    check(runner, spec, output, mode, logs, negative=f'rollback_{field}')
            if args.model == 'close_reuse':
                op, field = [('data', 'bytes'), ('detach', 'accepted'), ('data', 'job'), ('reclaim', 'write')][mode]
                event = next(e for log in logs for e in log if e['op'] == op)
                original = event[field]
                event[field] = not original if isinstance(original, bool) else original ^ 1
                check(runner, spec, output, mode, logs, negative=True)
                event[field] = original
            if args.model == 'recovery':
                op, field = {'retry': ('retry', 'queued'), 'cancel_error': ('error', 'credits'),
                             'cancel_data': ('success', 'op'), 'pending': ('retire', 'credits'),
                             'twice': ('retry', 'retries')}[name]
                event = next(e for e in reversed(logs[2]) if e['op'] == op and e['job'] in (3, 6))
                original = event[field]
                event[field] = 'error' if field == 'op' else original ^ 1
                check(runner, spec, output, mode, logs, negative=True)
                event[field] = original
            if args.model == 'duplex':
                op, field = [('recycle', 'job'), ('end', 'last_rx'), ('returned', 'tail')][mode]
                event = next(e for e in logs[2] if e['op'] == op)
                original = event[field]
                event[field] = not original if isinstance(original, bool) else original ^ 1
                check(runner, spec, output, mode, logs, negative=True)
                event[field] = original
            if args.model == 'starvation':
                tick = next(e for e in logs[2] if e['op'] == 'tick' and e['job'] == 16)
                field = 'own_writes' if mode == 0 else 'found'
                original = tick[field]
                tick[field] = 1 if mode == 0 else False
                check(runner, spec, output, mode, logs, negative=True)
                tick[field] = original
            if args.model == 'event_loop':
                op, field, wrong = {
                    'db_poll': ('tick', 'found', True),
                    'all_ready': ('poll', 'more', False),
                    'ring_first': ('tick', 'frames', 0),
                    'pre_tail': ('pre', 'found', False),
                    'io_backlog': ('tick', 'own_slots', 0),
                }[name]
                event = next(e for e in logs[2] if e['op'] == op)
                original = event[field]
                event[field] = wrong
                check(runner, spec, output, mode, logs, negative=True)
                event[field] = original
            if args.model == 'budget':
                waves = [e for e in logs[2] if e['op'] == 'wave']
                field = ('counter', 'found', 'write', 'frames')[mode]
                wave = waves[1 if name == 'two_waves' else 0]
                original = wave[field]
                wave[field] = not original if isinstance(original, bool) else original ^ 1
                check(runner, spec, output, mode, logs, negative=True)
                wave[field] = original
            if name == 'refill':
                # Replay a previous generation on the same lane.
                stale = next(e for e in logs[2] if e['op'] == 'deliver' and e['counter'] == 9)
                stale['counter'] = 7
                check(runner, spec, output, mode, logs, negative=True)
            if name == 'carry_write':
                drains = [e for e in logs[2] if e['op'] == 'drain']
                if [e['counter'] for e in drains[:3]] != [0, 1, 2]:
                    raise RuntimeError('Delayed writer did not cross two rearms')
                drains[2]['counter'] = 1
                check(runner, spec, output, mode, logs, negative=True)
                drains[2]['counter'] = 2
            if args.model == 'wakeup' and name in ('coalesced', 'delayed_write', 'close_during_drain'):
                tid, op = {'coalesced': (1, 'claim'), 'delayed_write': (2, 'sample'),
                           'close_during_drain': (0, 'decision')}[name]
                event = next(e for e in logs[tid] if e['op'] == op)
                event['found'] = not event['found']
                check(runner, spec, output, mode, logs, negative=True)
            if name == 'mid_disconnect':
                second = next(e for e in logs[2] if e['op'] == 'callback' and e['counter'] == 34)
                second['writers'] = 0
                check(runner, spec, output, mode, logs, negative=True)
            if name == 'shutdown_mid':
                logs[0].remove(next(e for e in logs[0] if e['op'] == 'consume' and not e['more']))
                check(runner, spec, output, mode, logs, negative=True)
            if name == 'group_first':
                logs[0][0]['counter'] += 1
                check(runner, spec, output, mode, logs, negative=True)
            if name == 'rolling':
                coverage.update(rolling_evidence(logs))
                residual = deepcopy(logs)
                residual[2][-1]['credits'] += 1
                check(runner, spec, output, mode, residual, negative='credits')
                for op, field in [('receive', 'sequence'), ('release', 'credits'), ('enqueue', 'sequence')]:
                    control = deepcopy(logs)
                    event = [e for e in control[3] if e['op'] == op][12]
                    event[field] -= 1
                    check(runner, spec, output, mode, control, negative=op)
            if name in SWEEPS:
                if name == 'four_queues':
                    logs[1][7]['sequence'] += 1
                elif name == 'asymmetric':
                    logs[3][3]['credits'] += 1
                elif name == 'full_ports':
                    next(e for e in logs[3] if e['op'] == 'refuse')['status'] = 1
                else:
                    wrong_lane = deepcopy(logs)
                    refusal = next(e for e in wrong_lane[2] if e['op'] == 'refuse')
                    refusal['job'] += 2
                    refusal['sequence'] += 200
                    check(runner, spec, output, mode, wrong_lane, negative='wrong_lane')
                    logs[2][-1]['counter'] -= 1
                check(runner, spec, output, mode, logs, negative='altered')
            if name == 'spool_first':
                blocked = next(e for e in logs[0] if e['frames'] == 2)
                blocked['more'] = False
                check(runner, spec, output, mode, logs, negative=True)
            if name == 'bytes':
                refused = next(e for e in logs[2] if e['op'] == 'attempt' and e['job'] == 2)
                refused['status'] = 3
                check(runner, spec, output, mode, logs, negative=True)
            if name == 'held_stream':
                for field in ('scope', 'audience', 'payload'):
                    logs = deepcopy(baseline)
                    next(e for e in logs[2] if e['op'] == 'release' and e['scope'] == 33)[field] ^= 1
                    check(runner, spec, output, mode, logs, negative=field)
                logs = deepcopy(baseline)
                fresh = next(e for e in logs[1] if e['op'] == 'take' and e['job'] == 6)
                fresh['key'] = '3'
                check(runner, spec, output, mode, logs, negative=True)
            if name == 'constraint':
                # A rejected savepoint must remove its own row, not the earlier member.
                rejected = next(e for e in logs[0] if e['op'] == 'execute' and e['job'] == 2)
                rejected['counter'] = 2
                check(runner, spec, output, mode, logs, negative=True)
        if args.model != 'sqlite_crash':
            baseline[2][-1]['credits'] += 1
            check(runner, spec, output, mode, baseline, negative='credits')
        if args.model in CONTENTION:
            for trial, (mode, name) in enumerate(contention_cases(args.model), len(cases)):
                logs, case = merge(traces, trial, args.model)
                report['cases'][name] = case
                case['replay'] = check(runner, spec, output, mode, logs, label=name)
                contention_control(args.model, mode, logs, case)
                check(runner, spec, output, mode, logs, negative='contention', label=name)
            report['contention'] = contention_summary(args.model, report['cases'])
        report['coverage'] = audit(model, output, report['cases'])
        if args.model == 'sqlite_rollback':
            attempts = [case['competing'] for case in report['cases'].values() if 'competing' in case]
            report['rollback_concurrency'] = dict(attempts=len(attempts), overlapping=sum(attempts),
                                                   full_trace_target_met=not report['coverage']['low_overlap'])
        report['trace_negatives'] = sorted(p.stem for p in output.glob('Search_*.log')
                                           if p.stem[7:] not in report['cases'])
        if args.model == 'sqlite_executor':
            comparison = report['comparison'] = {}
            for stem, case in {**{'Search_'+c: c for c in cases}, **EXECUTOR_CONTROLS}.items():
                logs = [json.loads(line) for line in (output/(stem+'.ndjson')).read_text().splitlines()]
                comparison[stem] = accepts(case, logs)
                if comparison[stem] is not (stem not in EXECUTOR_CONTROLS):
                    raise RuntimeError(f'Independent executor disagreement: {stem}')
            report['transactions'] = check_transactions(runner, model, output, report['tree'])
            report['transaction_concurrency'] = 'insufficient' if report['transactions']['coverage']['below_boundary_target'] else 'met'
        for mode, name in enumerate(cases):
            cfg = (spec / 'MC.cfg').read_text().replace('Mode = 0', f'Mode = {mode}')
            report['cases'][name]['exploration'] = bfs(runner, spec / 'MC.tla', cfg, output, 'MC_'+name)
            if args.model == 'sqlite_crash':
                violation = 'AtMostOnce' if name == 'legacy_commit' else None
                report['cases'][name]['at_most_once'] = bfs(runner, spec/'MC.tla',
                    cfg+'\nINVARIANT AtMostOnce\n', output, 'Once_'+name, violation)
        if args.model == 'rearm':
            report['ordinary'] = bfs(runner, spec/'MC.tla', (spec/'Ordinary.cfg').read_text(), output, 'Ordinary')
        report['hunt'] = hunt(runner, spec, output, cases)
        report['model_mutations'] = controls(runner, spec, output)
        if args.model in ('admission', 'group_commit'):
            report['progress'] = progress_checks.run(runner, spec, output)
        if args.model == 'admission':
            report['executor_replay'] = executor_replay.replay(work, output)
            report['release_orders'] = executor_replay.explore_orders(work, output, runner, env)
        if args.model == 'fairness':
            report['deep_simulation'] = deep_simulation.run(runner, spec, output)
        if args.model in cyclic_simulation.MODELS:
            report['cyclic'] = cyclic_simulation.run(runner, spec, output)
        if args.model in group_replay.PLANS:
            report['worker_plan'] = group_replay.replay(work, spec, output, runner, command, env, merge, check)
        if args.model == 'sqlite_executor':
            tx = report['transactions']
            tx_spec = model.parent/'sqlite_transactions/spec'
            tx['odin_mutations'] = implementation_control(work, tx_spec, output/'transactions', runner, command, env)
            write_results(tx_spec, output/'transactions', tx)
        report['odin_mutations'] = implementation_control(work, spec, output, runner, command, env)
        write_results(spec, output, report)
        if args.model in CONTENTION and not report['contention']['target_met']:
            raise RuntimeError(f"Insufficient contention coverage: {report['contention']}")
        if args.model == 'fairness':
            validate_rolling(report)
        if args.model == 'sqlite_rollback' and not report['rollback_concurrency']['overlapping']:
            raise RuntimeError('Insufficient coverage: no failed COMMIT overlapped the first reader step')
        if args.model == 'sqlite_executor':
            for batch in ('pairs', 'contended', 'two_waves'):
                if not report['transactions'][batch]['target_met']:
                    raise RuntimeError(f'Insufficient {batch} coverage: require 20% overlap and both orders per targeted pair; two_waves also requires 20% within-round overlap')
        report['status'] = 'passed'


if __name__ == '__main__':
    main()
