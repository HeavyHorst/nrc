"""Additional snapshot-only probes for the single-port executor campaigns."""


def instrument_handoffs(work, model):
    """Run after the campaign's existing probes in the disposable checkout."""
    if model.name not in ('sqlite_executor', 'group_commit', 'concurrent_groups', 'admission', 'stream_return'):
        return
    path = work / 'workspace_db/executor_linux.odin'
    source = path.read_text()

    def replace(anchor, replacement, count=1):
        nonlocal source
        if source.count(anchor) != count:
            raise RuntimeError(f'{model.name} handoff probe needs review: {anchor}')
        source = source.replace(anchor, replacement)

    if model.name in ('sqlite_executor', 'group_commit', 'concurrent_groups'):
        # A successor can finish on the other lane before even the first
        # readback. Capture the value fed to the store, its predecessor and
        # whether readback has reached it, not a guessed exact post-load.
        replace('sync.atomic_store(&job.order.finished, job.sequence)', '''store_event.own_writes = int(sync.atomic_load(&job.order.finished))
        store_event.counter = job.sequence
        sync.atomic_store(&job.order.finished, store_event.counter)
        store_event.accepted = sync.atomic_load(&job.order.finished) >= store_event.counter''')

    # Only the producer advances head. Do not inspect a transferred job, or
    # assume the consumer hasn't already released the slot when we sample it.
    for job, event, count in [('job', 'send_event', 2), ('completed', 'event', 1)]:
        if job == 'completed' and model.name not in ('group_commit', 'concurrent_groups'):
            continue
        push = f'pushed := spsc.try_push(port.completions, {job})'
        replace(push, f'''ring := port.completions
            head := sync.atomic_load(&ring.head.value)
            {push}
            {event}.own_slots = (sync.atomic_load(&ring.head.value) - head + len(ring.data)) % len(ring.data)''', count)
    if model.name in ('group_commit', 'concurrent_groups'):
        replace('op = "resolve", job = probe_first,', '''op = "resolve", job = probe_first,
             own_slots = group_members(jobs[:count]),''')
        path.write_text(source)
        path = work / 'workspace_db/store.odin'
        source = path.read_text()
        # Don't artificially extend the COMMIT overlap window with the reads.
        replace('if jobs > 0 do probe_end(0, {op = "commit", job = probe_first, start = commit_start, status = rc})',
                '''if jobs > 0 {
            stop := probe_now()
            append(&probe_logs[0], Probe_Event{op = "commit", job = probe_first,
                start = commit_start, stop = stop, status = rc,
                counter = probe_mask(store), autocommit = sql.get_autocommit(store.db) != 0})
        }''')
    if model.name == 'stream_return':
        replace('probe_end(lane, ret, port.streaming)', '''ret.found = spsc.can_pop(port.returns)
            probe_end(lane, ret, port.streaming)''')
        replace('ret.start = pop; probe_end(lane, ret)', '''ret.start = pop
            ret.own_slots = sync.atomic_load(&port.returns.tail.value)
            ret.found = job.result.command.spool.open
            probe_end(lane, ret)''')
        replace('ev.start = scan; probe_end(lane, ev)', '''ev.start = scan
            ev.own_slots = sync.atomic_load(&port.requests.tail.value)
            for item := port.head; item != nil; item = item.next do ev.own_slots -= 1
            probe_end(lane, ev)''')
        path.write_text(source)
        path = work / 'worker_db.odin'
        source = path.read_text()
        replace('received.start = receive_start;', '''received.start = receive_start
            received.own_slots = sync.atomic_load(&port.lanes[0].completions.tail.value)
            received.found = received.job in state.pending
            ''')
        replace('import "core:strings"', 'import "core:strings"\nimport "core:sync"')
        replace('ev.counter = u64(len(state.pending));', '''ev.counter = u64(len(state.pending))
            ev.own_slots = sync.atomic_load(&port.lanes[0].returns.head.value)
            ev.accepted = ev.job in state.pending
            ''')
        replace('op = "stop", start = stop', '''op = "stop", start = stop, found = td.database.stopping,
            accepted = sync.atomic_load(&td.database.port.closed)''')
        replace('op = "detach", start = detach', '''op = "detach", start = detach,
            found = td.database.port != nil, counter = u64(len(td.database.pending))''')
    path.write_text(source)


def instrument_executor(work, model):
    path = work / 'workspace_db/executor_linux.odin'
    source = path.read_text()

    def replace(anchor, replacement):
        nonlocal source
        if source.count(anchor) != 1:
            raise RuntimeError(f'{model.name} probe needs review: {anchor}')
        source = source.replace(anchor, replacement)

    execute = 'execute_job(store, job, e.max_result_bytes, e.command_handler)'
    replace(execute, f'''measure := job.request.body[0] >= 4
        if job.request.body[0] == 6 && job.request.request_id == 1 do probe_wait_for_insert()
        if measure do executor_tx = probe_begin("execute", job)
        {execute}
        if measure {{
            executor_tx.stop = probe_now()
            executor_tx.status = job.result.status
            append(&probe_logs[lane], executor_tx)
        }}''')

    # A dependent job on the other lane can advance finished between store and load.
    replace('probe_end(lane, store_event)', '''store_event.op = "store"
        probe_end(lane, store_event)
        frontier := probe_begin("finish", job)
        frontier.counter = sync.atomic_load(&job.order.finished)
        probe_end(lane, frontier)''')
    replace('job, ok := spsc.try_pop(lane.completions); if !ok do break', '''ring := lane.completions
            tail := sync.atomic_load(&ring.tail.value)
            job, ok := spsc.try_pop(lane.completions)
            if !ok {
                id := lane.completions == port.lanes[0].completions ? 1 : 2
                probe_end(2, {op = "empty", start = pop_start, job = u64(id),
                    found = ring.head_cached.value != sync.atomic_load(&ring.tail.value)}, port.in_flight)
                break
            }''')
    replace('probe_end(2, pop, port.in_flight)\n\t\t\tappend_job(&port.head, &port.tail, job)', '''
            append_job(&port.head, &port.tail, job)
            pop.own_slots = (sync.atomic_load(&ring.tail.value) - tail + len(ring.data)) % len(ring.data)
            pop.own_bytes = probe_pending(port)
            probe_end(2, pop, port.in_flight)''')
    replace('previous: ^Completion\n\twriter_blocked := false', '''scan_start := probe_now()
        previous: ^Completion
        writer_blocked := false''')
    replace('selected.counter = job.order.received;', '''selected.start = scan_start
        selected.own_bytes = probe_pending(port)
        selected.counter = job.order.received;''')
    replace('previous = job\n\t}\n\treturn nil, false', '''previous = job
        }
        probe_end(2, {op = "miss", start = scan_start, own_bytes = probe_pending(port), found = writer_blocked}, port.in_flight)
        return nil, false''')
    path.write_text(source)

    path = work / 'sqlite/sqlite.odin'
    source = path.read_text()
    replace('get_autocommit :: proc', 'txn_state :: proc(db: ^Database, schema: cstring) -> c.int ---\n\tget_autocommit :: proc')
    path.write_text(source)
    path = work / 'workspace_db/probe_test.odin'
    source = path.read_text()
    replace('executor_tx.point_start = probe_now()', '''assert(sql.txn_state(store.db, "main") == 0)
        executor_tx.point_start = probe_now()''')
    replace('executor_tx.point_stop = probe_now()', '''executor_tx.point_stop = probe_now()
        assert(sql.txn_state(store.db, "main") == 1)''')
    path.write_text(source)
    path = work / 'workspace_db/store.odin'
    source = path.read_text()
    replace('return sql.exec(store.db, c_query, nil, nil, nil)', '''if query == "COMMIT" && !store.read_only && executor_tx.op == "execute" {
        if probe_two_waves || probe_pair || (probe_contended && executor_tx.job == 3) {
            probe_rendezvous()
            if !probe_two_waves && executor_tx.trial % 16 == 14 do probe_sql_work(store, 1500)
        }
        probe_pair_control(false, true)
        assert(sql.txn_state(store.db, "main") == 2)
        executor_tx.point_start = probe_now()
        rc := sql.exec(store.db, c_query, nil, nil, nil)
        executor_tx.point_stop = probe_now()
        probe_pair_control(false, false)
        assert(sql.txn_state(store.db, "main") == 0)
        return rc
    }
    return sql.exec(store.db, c_query, nil, nil, nil)''')
    path.write_text(source)
