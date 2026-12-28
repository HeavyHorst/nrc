"""Add result and rollback observations to the disposable workspace_db group fixtures."""


def instrument_groups(work, model):
    db = work / 'workspace_db'

    def replace(anchor, replacement):
        nonlocal source
        if source.count(anchor) != 1:
            raise RuntimeError(f'{model.name} probe needs review: {anchor}')
        source = source.replace(anchor, replacement)

    path = work / 'sqlite/sqlite.odin'
    source = path.read_text()
    replace('get_autocommit :: proc', 'txn_state :: proc(db: ^Database, schema: cstring) -> c.int ---\n\tget_autocommit :: proc')
    path.write_text(source)

    path = db / 'probe_test.odin'
    source = path.read_text()
    replace('Probe_Event :: struct {', '''Probe_Event :: struct {
        scope, task_id: u64,
        audience, size, payload: int,''')
    replace('-> Probe_Event {\n\treturn {', '-> Probe_Event {\n\tevent := Probe_Event {')
    replace('\n}\n\nprobe_end :: proc', '''
    if job.request.operation == .Get_Task && event.status == sql.OK && event.found {
        event.task_id = job.result.task.id
    }
    event.write = job.result.command.spool.open
    group_sample(&event, &job.result.command)
    return event
}

probe_end :: proc''')
    path.write_text(source)

    path = db / 'executor_linux.odin'
    source = path.read_text()
    # A writer owns the new member only once execute_group has appended it.
    replace('if job != nil {take := probe_begin("take", job); take.start = scan_start; probe_end(lane, take)}',
            '''if job != nil && lane == 1 {
                take := probe_begin("take", job)
                take.start = scan_start
                take.counter = sync.atomic_load(&job.order.finished)
                take.own_slots = sync.atomic_load(&port.requests.tail.value)
                for item := port.head; item != nil; item = item.next do take.own_slots -= 1
                probe_end(lane, take)
            }''')
    replace('execute_group(store, port, job)', 'execute_group(store, port, job, scan_start)')
    replace('execute_group :: proc(store: ^Store, port: ^Worker_Lane, first: ^Completion) {',
            '''execute_group :: proc(store: ^Store, port: ^Worker_Lane, first: ^Completion, first_scan: i64) {
            take_start := first_scan''')
    replace('take := probe_begin("take", next); take.start = scan; probe_end(0, take)', 'take_start = scan')
    replace('jobs[count] = job; count += 1; bytes += job.charge', '''jobs[count] = job; count += 1; bytes += job.charge
            take := probe_begin("take", job)
            take.start = take_start
            take.counter = sync.atomic_load(&job.order.finished)
            take.own_slots = group_members(jobs[:count])
            probe_end(0, take)''')
    replace('probe_stage_start = probe_now()', '''probe_stage_job = job
            probe_stage_start = probe_now()''')
    replace('executed.counter = probe_mask(store)', '''probe_stage_job = nil
            executed.writers = int(sql.txn_state(store.db, "main"))
            executed.own_slots = group_members(jobs[:count])
            executed.counter = probe_mask(store)''')
    # Both completion tails start at zero and cannot wrap in these fixtures.
    replace('selected.counter = job.order.received;', '''selected.counter = job.order.received
            for lane in port.lanes do selected.own_slots += sync.atomic_load(&lane.completions.tail.value)
            for item := port.head; item != nil; item = item.next {
                selected.own_slots -= 1
                if item == job do selected.accepted = true
            }
            ''')
    replace('''if rollback(store) != sql.OK {close_rc := close(store); assert(close_rc == sql.OK)}
probe_end(0, {op = "rollback", job = probe_first, start = rollback_start})''', '''if rollback(store) != sql.OK {
        close_rc := close(store); assert(close_rc == sql.OK)
    } else {
        auto := sql.get_autocommit(store.db) != 0
        probe_end(0, {op = "rollback", job = probe_first, start = rollback_start,
                      counter = probe_mask(store), autocommit = auto})
    }''')
    replace('counter = u64(count), status = rc, autocommit = sql.get_autocommit(store.db) != 0',
            'counter = u64(count), status = rc, autocommit = store.db != nil && sql.get_autocommit(store.db) != 0')
    path.write_text(source)

    path = db / 'executor_linux_test.odin'
    source = path.read_text()
    replace('''_, rc := command_frame(output, 2, .Subscribers)
probe_end(0, {
             op = "stage", job = request.request_id, start = probe_stage_start, status = rc,
             frames = output.count, counter = probe_mask(store), autocommit = sql.get_autocommit(store.db) != 0})
\tif rc != sql.OK do return rc''', '''if rc := group_frame(output, 2, request.request_id); rc != sql.OK do return rc
    group_stage(store, output, request.request_id)''')
    path.write_text(source)
