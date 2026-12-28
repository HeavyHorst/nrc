"""Additional snapshot-only probes for the single-port executor campaign."""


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
    replace('job, ok := spsc.try_pop(lane.completions); if !ok do break', '''job, ok := spsc.try_pop(lane.completions)
            if !ok {
                id := lane.completions == port.lanes[0].completions ? 1 : 2
                probe_end(2, {op = "empty", start = pop_start, job = u64(id)}, port.in_flight)
                break
            }''')
    replace('previous: ^Completion\n\twriter_blocked := false', '''scan_start := probe_now()
        previous: ^Completion
        writer_blocked := false''')
    replace('selected.counter = job.order.received;', 'selected.start = scan_start; selected.counter = job.order.received;')
    replace('previous = job\n\t}\n\treturn nil, false', '''previous = job
        }
        probe_end(2, {op = "miss", start = scan_start}, port.in_flight)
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
        assert(sql.txn_state(store.db, "main") == 2)
        executor_tx.point_start = probe_now()
        rc := sql.exec(store.db, c_query, nil, nil, nil)
        executor_tx.point_stop = probe_now()
        assert(sql.txn_state(store.db, "main") == 0)
        return rc
    }
    return sql.exec(store.db, c_query, nil, nil, nil)''')
    path.write_text(source)
