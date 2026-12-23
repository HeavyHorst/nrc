"""Add result and rollback observations to the disposable workspace_db group fixtures."""


def instrument_groups(work, model):
    db = work / 'workspace_db'

    def replace(anchor, replacement):
        nonlocal source
        if source.count(anchor) != 1:
            raise RuntimeError(f'{model.name} probe needs review: {anchor}')
        source = source.replace(anchor, replacement)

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
    group_sample(&event, &job.result.command)
    return event
}

probe_end :: proc''')
    path.write_text(source)

    path = db / 'executor_linux.odin'
    source = path.read_text()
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
