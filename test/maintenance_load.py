"""Observe real timer admission and FIFO service under bounded writer pressure."""
import json

from model_hunts import bfs
from run_browser_recovery import CFG
from run_mutation_audit import mutate


def instrument_ledger(work):
    """One worker-ordered ledger; read executor-only stream state on its lane."""
    def after(file, anchor, code):
        path = work/file
        path.write_text(mutate(path.read_text(), dict(name='ledger', old=anchor, new=anchor+code)))

    executor = 'workspace_db/executor_linux.odin'
    after(executor, 'import "core:time"', '''
@(thread_local) ledger_seq, returned_chunk_seq, released_chunk_seq: int
ledger :: proc(port: ^Worker_Port, r: Request, kind, lane, charge: int) {
    if !os.exists("ledger") do return
    e := port.executor
    ledger_seq += 1
    op := r.operation == .Monitor_Maintenance ? 1 : r.operation == .Create_Task ? 2 : r.opcode == .C_ApplyTransaction ? 3 : 4
    if op == 4 && r.opcode != .C_GetTasks do panic("unknown ledger request")
    buf: [240]byte
    pressure_mark(fmt.bprintf(buf[:], "ledgerrow-%d-%d-%d-%d-%d-%d-%d-%d-%d-%d-%d-%d-%d-%d-%d-%d-%d-%d",
        ledger_seq, kind, r.request_id, op, r.operation_id[14], r.operation_id[15], lane, charge,
        port.in_flight, port.writer_in_flight, port.charged_bytes, port.writer_charged_bytes,
        e.capacity, e.read_reserved_requests, e.byte_budget, e.read_reserved_bytes, e.max_result_bytes,
        size_of(Completion)+size_of(Order_Stream)))
}''')
    after(executor, 'budget_reason := "connection_slots"\n\tdefer {', '''
        if rejection^ == .Worker_Limit && os.exists("ledger") {
            need := size_of(Completion)+size_of(Order_Stream)+len(request.workspace)+len(request.actor)+len(request.subject)+len(request.body)
            if request.operation == .Command do need += port.executor.max_result_bytes
            if budget_reason != "writer_slots" && budget_reason != "writer_bytes" do panic("unexpected worker limit")
            ledger(port, request, budget_reason == "writer_slots" ? 3 : 4, 0, need)
        }''')
    after(executor, 'published = true\n\tif rejection != nil do rejection^ = .None', '''
    ledger(port, request, 1, lane, charge)''')
    after(executor, 'job.order.writes_outstanding -= 1\n\t\t}', '''
        ledger(port, job.request, 2, job.lane, job.charge)''')
    after(executor, 'lane := job.lane', '''
        if os.exists("flow") {
            released_chunk_seq += 1
            buf: [96]byte
            pressure_mark(fmt.bprintf(buf[:], "releasedchunk-%d-%d-%d-%d", released_chunk_seq,
                job.request.request_id, int(job.result.command.more), job.result.command.bytes))
        }''')
    after(executor, 'if job, ok := spsc.try_pop(port.returns); ok {', '''
                if os.exists("flow") {
                    returned_chunk_seq += 1
                    buf: [96]byte
                    pressure_mark(fmt.bprintf(buf[:], "chunk-%d-%d-%d-%d-%d", returned_chunk_seq,
                        job.request.request_id, port.streaming, int(job.result.command.more), job.result.command.bytes))
                }''')
    after(executor, 'port.streaming -= 1', '''
                    if os.exists("flow") {
                        buf: [64]byte
                        pressure_mark(fmt.bprintf(buf[:], "returned-%d", port.streaming))
                    }''')
    after(executor, 'count, bytes := 0, 0\n\tjob := first', '''
    if os.exists("flow") && first.request.operation == .Create_Task {
        buf: [64]byte
        pressure_mark(fmt.bprintf(buf[:], "started-%d-%d", first.request.request_id, port.streaming))
    }''')
    after(executor, 'sync.atomic_add(&port.owner.metrics.counters[.Group_Jobs], u64(count))', '''
    if os.exists("blend") {
        position := 0
        for member, i in jobs[:count] {
            if member.request.operation == .Monitor_Maintenance do position = i+1
        }
        buf: [96]byte
        pressure_mark(fmt.bprintf(buf[:], "dispatch-%d-%d-%d-%d-%d", first.request.operation_id[14],
            first.request.request_id, count, position, bytes))
    }''')
    after(executor, 'if rc == sql.OK do rc = commit(store, first.request.shard, count)', '''
    if os.exists("ledger") {
        stale, sr := scalar(store, "SELECT count(*) FROM monitor_instances WHERE freshness=3")
        tasks, tr := scalar(store, "SELECT count(*) FROM tasks")
        if sr != sql.OK || tr != sql.OK || rc != sql.OK || sql.get_autocommit(store.db) == 0 do panic("ledger commit")
        for item, i in jobs[:count] {
            buf: [128]byte
            pressure_mark(fmt.bprintf(buf[:], "batch-%d-%d-%d-%d-%d-%d-%d-%d", first.request.request_id,
                i, item.request.request_id, count, bytes, stale, tasks, item.result.status))
        }
    }''')
    after('worker_db.odin', 'db.release_completion(td.database.port, job)', '''
    if os.exists("flow-group") && td.database.port.in_flight == 0 {
        buf: [96]byte
        p := td.database.port
        maintenance_mark(fmt.bprintf(buf[:], "empty-%d-%d-%d-%d-%d-%d", p.in_flight, p.writer_in_flight,
            p.charged_bytes, p.writer_charged_bytes, int(td.database.monitor_pending), len(td.database.pending)))
    }''')
    after('worker_db.odin', 'td.database.stopping = true', '''
    if os.exists("flow-hold") {
        buf: [96]byte
        maintenance_mark(fmt.bprintf(buf[:], "stopping-%d-%d-%d", int(td.database.stopping),
            td.database.port.writer_in_flight, int(td.database.monitor_pending)))
    }''')


def instrument_load(work):
    worker = work / 'worker_db.odin'
    anchor = 'state.monitor_budget -= 1'
    worker.write_text(mutate(worker.read_text(), dict(name='pressure_timer', old=anchor, new=anchor + '''
    if os.exists("pressure") {
        buf: [64]byte
        if shard != 0 || maintenance_tick != 1 || os.exists("active") || state.monitor_budget != 7 ||
           !os.exists("released-1-47") || os.exists("released-2") {panic("unexpected timer admission")}
        maintenance_mark(fmt.bprintf(buf[:], "timer-%d", state.port.writer_in_flight))
    }''')))
    path = work / 'workspace_db/executor_linux.odin'
    source = path.read_text()

    def insert(name, anchor, extra):
        nonlocal source
        source = mutate(source, dict(name='pressure_' + name, old=anchor, new=anchor + extra))

    insert('marker', 'import "core:time"', '''

@(thread_local) pressure_last_writer, pressure_released, pressure_sequence: int
pressure_credit :: proc(kind: int, request: Request, used: int) {
    pressure_sequence += 1
    buf: [96]byte
    pressure_mark(fmt.bprintf(buf[:], "credit-%d-%d-%d-%d-%d", pressure_sequence, kind,
        request.request_id, request.operation_id[14], used))
}
pressure_writer :: proc(r: Request) -> bool {
    return r.operation == .Create_Task && r.operation_id[15] == 201 && os.exists("pressure")
}
pressure_mark :: proc(name: string) {
    if os.write_entire_file(name, nil) != nil do panic("pressure marker")
}''')
    # No second tick: admission must come from the first credit release.
    insert('full', 'budget_reason := "connection_slots"\n\tdefer {', '''
        if request.operation == .Monitor_Maintenance && os.exists("pressure") && rejection^ != .None {
            if request.shard != 0 || rejection^ != .Worker_Limit || budget_reason != "writer_slots" do panic("unexpected timer refusal")
            pressure_credit(2, request, port.writer_in_flight)
            if os.remove("active") != nil do panic("disarm timer")
            buf: [64]byte
            pressure_mark(fmt.bprintf(buf[:], "full-%d-%d", pressure_last_writer, port.writer_in_flight))
        }''')
    insert('writer', 'published = true\n\tif rejection != nil do rejection^ = .None', '''
    if request.operation == .Monitor_Maintenance && charge != size_of(Completion) + size_of(Order_Stream) {
        panic("maintenance must fit the smallest writer credit")
    }
    if request.operation == .Monitor_Maintenance && os.exists("pressure") do pressure_credit(3, request, port.writer_in_flight)
    if pressure_writer(request) {
        pressure_credit(1, request, port.writer_in_flight)
        if request.shard != 0 do panic("unexpected writer shard")
        pressure_last_writer = int(request.operation_id[14])
        buf: [64]byte
        pressure_mark(fmt.bprintf(buf[:], "writer-%d-%d", pressure_last_writer, port.writer_in_flight))
    }''')
    insert('release', 'port.writer_in_flight -= 1', '''
            if os.exists("pressure") && (pressure_writer(job.request) || job.request.operation == .Monitor_Maintenance) {
                pressure_credit(job.request.operation == .Monitor_Maintenance ? 6 : 5, job.request, port.writer_in_flight)
                pressure_released += 1
                n := job.request.operation == .Monitor_Maintenance ? 49 : int(job.request.operation_id[14])
                if n != pressure_released do panic("writer release out of order")
                buf: [64]byte
                if n == 1 do pressure_mark(fmt.bprintf(buf[:], "released-1-%d", port.writer_in_flight))
                if n == 2 {
                    if !os.exists("timer-48") || port.writer_in_flight != 47 do panic("second release before maintenance retry")
                    pressure_mark("released-2")
                }
                if port.writer_in_flight == 0 do pressure_mark(fmt.bprintf(buf[:], "drained-%d", n))
            }''')
    insert('gate', 'jobs: [GROUP_COMMIT_MAX_JOBS]^Completion', '''
    if pressure_writer(first.request) {
        buf: [64]byte
        maintenance_hold(fmt.bprintf(buf[:], "hold-%d", int(first.request.operation_id[14])))
    }''')
    insert('group', 'sync.atomic_add(&port.owner.metrics.counters[.Group_Jobs], u64(count))', '''
    if pressure_writer(first.request) {
        start := int(first.request.operation_id[14])
        position := 0
        for item, i in jobs[:count] {
            if item.request.operation == .Monitor_Maintenance {
                if position != 0 do panic("duplicate timer")
                position = i+1
            } else if !pressure_writer(item.request) || int(item.request.operation_id[14]) != start+i || item.result.replayed {
                panic("pressure FIFO")
            }
        }
        buf: [64]byte
        pressure_mark(fmt.bprintf(buf[:], "group-%d-%d-%d", start, count, position))
    }''')
    path.write_text(source)


def check_load(runner, spec, output, report, replay):
    model = spec / 'Pressure.tla'
    invariants = 'INVARIANTS Capacity Refusal RetryBound DrainExact\n'
    report['stages']['Pressure'] = bfs(runner, model, CFG + invariants, output, 'pressure_search')
    rows = json.loads((output / 'pressure.json').read_text())
    replay('pressure', rows, 'replays')
    i = rows.index([2, 48, 48])
    replay('pressure_early_refusal', rows[:i] + [[2, 48, 47]] + rows[i+1:])
    replay('pressure_missing_refusal', rows[:i] + rows[i+1:])
    i = rows.index([3, 49, 48])
    replay('pressure_missing_retry', rows[:i] + rows[i+1:])
    replay('pressure_late_retry', rows[:i] + [rows[i+1], [3, 49, 47]] + rows[i+2:])
    i = rows.index([6, 49, 31])
    replay('pressure_early_dispatch', rows[:i] + [rows[i+1], rows[i]] + rows[i+2:])
    replay('pressure_suffix', rows + [rows[i]])

    original = model.read_text()
    try:
        for name, inv, old, new in [
            ('pressure_charge', 'Capacity', '!.refused=@+1', '!.refused=@+1, !.used=@+1'),
            ('pressure_premature', 'Refusal', 'Full == s.used=48', 'Full == s.used=47'),
            ('pressure_starve', 'RetryBound', 's.collected<s.sent /\\ ~Retry', 's.collected<s.sent'),
            ('pressure_duplicate', 'DrainExact', '!.acks=@+1', '!.acks=@+2'),
        ]:
            model.write_text(mutate(original, dict(name=name, old=old, new=new)))
            report['mutants'][name] = bfs(runner, model, CFG + f'INVARIANT {inv}\n', output, name, inv)
    finally:
        model.write_text(original)
