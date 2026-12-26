"""Bounded noisy-neighbor stage of the shared-shard campaign."""
import json

from model_hunts import bfs
from run_browser_recovery import CFG
from run_mutation_audit import mutate


def instrument_load(work):
    # Runs after the shared group instrumentation imports fmt. No changes
    # to queue sizes, group collection, credit accounting or admission policy.
    # The periodic monitor sweep would inject unrelated writer jobs between
    # measured admissions, consuming a slot or splitting the group.
    worker = work / 'worker_db.odin'
    tick = 'worker_db_monitor_maintenance :: proc() {'
    worker.write_text(mutate(worker.read_text(), dict(name='load_monitor_tick', old=tick,
        new=tick + '\n    if os.exists("load-on") || os.exists("bundle-on") do return')))
    path = work / 'workspace_db/executor_linux.odin'
    source = path.read_text()

    def replace(name, old, new):
        nonlocal source
        source = mutate(source, dict(name='load_' + name, old=old, new=new))

    anchor = '// Nonblocking queue admission. Capacity rejection copies nothing. Allocation'
    replace('marker', anchor, '''shared_load_active :: proc(r: Request) -> bool {
    return r.operation == .Create_Task && r.operation_id[15] == 200 && os.exists("load-on")
}
shared_load_mark :: proc(label: string, r: Request, value: int) {
    buf: [64]byte
    if r.shard != 40 || os.write_entire_file(fmt.bprintf(buf[:], "load-%s-%d-%d", label, int(r.operation_id[14]), value), nil) != nil do panic("load marker")
}

''' + anchor)
    anchor = 'budget_reason := "connection_slots"\n\tdefer {'
    replace('refusal', anchor, anchor + '''
        if rejection != nil && rejection^ == .Worker_Limit && budget_reason == "writer_slots" && shared_load_active(request) {
            shared_load_mark("full", request, port.writer_in_flight)
        }''')
    anchor = 'published = true\n\tif rejection != nil do rejection^ = .None'
    replace('admit', anchor, anchor + '''
    if shared_load_active(request) do shared_load_mark("admit", request, port.writer_in_flight)''')
    anchor = 'port.writer_in_flight -= 1'
    replace('release', anchor, anchor + '''
            if shared_load_active(job.request) && port.writer_in_flight == 0 do shared_load_mark("released", job.request, port.writer_in_flight)''')
    # Pause *before* collecting followers. Each gate is keyed by the first
    # request actually picked by the executor, not a guessed dispatch time.
    anchor = 'jobs: [GROUP_COMMIT_MAX_JOBS]^Completion'
    replace('hold', anchor, anchor + '''
    if shared_load_active(first.request) {
        load_buf: [64]byte
        load_hold := fmt.bprintf(load_buf[:], "load-hold-%d", int(first.request.operation_id[14]))
        for _ in 0..<30000 {
            if !os.exists(load_hold) do break
            time.sleep(time.Millisecond)
        }
        if os.exists(load_hold) do panic("load gate timeout")
    }''')
    anchor = 'sync.atomic_add(&port.owner.metrics.counters[.Group_Jobs], u64(count))'
    replace('dispatch', anchor, anchor + '''
    if shared_load_active(first.request) {
        for load_job, load_i in jobs[:count] {
            if !shared_load_active(load_job.request) || int(load_job.request.operation_id[14]) != int(first.request.operation_id[14])+load_i || load_job.result.replayed do panic("load FIFO")
        }
        shared_load_mark("group", first.request, count)
    }''')
    path.write_text(source)


def check_load(runner, spec, output, report, replay):
    model = spec / 'Load.tla'
    report['stages']['Load'] = bfs(runner, model, CFG + 'INVARIANTS Capacity Overload PeerBound DrainExact\n', output, 'load_search')

    rows = json.loads((output / 'load.json').read_text())
    replay('load', rows, 'replays')
    i = rows.index([2, 57, 1, 48])
    replay('load_early_refusal', rows[:i] + [[2, 57, 1, 47]] + rows[i+1:])
    i = rows.index([1, 73, 2, 41])
    replay('load_missing_retry', rows[:i] + rows[i+1:])
    i = rows.index([4, 73, 2, 0])
    j = rows.index([3, 97, 16])
    replay('load_late_peer', rows[:i] + rows[i+1:j+1] + [rows[i]] + rows[j+1:])
    replay('load_foreign_ack', rows[:i] + [[4, 73, 1, 0]] + rows[i+1:])
    replay('load_suffix', rows + [rows[i]])

    original = model.read_text()
    try:
        for name, inv, old, new in [
            ('load_leak', 'Capacity', '!.credits=@-1', '!.credits=@'),
            ('load_premature', 'Overload', 'Full == s.credits=48', 'Full == s.credits=47'),
            ('load_starve', 'PeerBound', 'n == slot',
             'n == CASE slot=s.peers[2] -> 97 [] slot=97 -> s.peers[2] [] OTHER -> slot'),
            ('load_duplicate', 'DrainExact', '!.rows[w+1]=@+1', '!.rows[w+1]=@+(IF w=0 THEN 2 ELSE 1)'),
        ]:
            model.write_text(mutate(original, dict(name=name, old=old, new=new)))
            report['mutants'][name] = bfs(runner, model, CFG + f'INVARIANT {inv}\n', output, name, inv)
    finally:
        model.write_text(original)
