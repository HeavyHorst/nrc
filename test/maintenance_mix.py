"""Observe mixed production credits and a transaction spilling subscriber events."""
import json

from model_hunts import bfs
from run_browser_recovery import CFG
from run_mutation_audit import mutate


def instrument_mix(work):
    def after(file, anchor, code):
        path = work/file
        path.write_text(mutate(path.read_text(), dict(name=file, old=anchor, new=anchor+code)))

    executor = 'workspace_db/executor_linux.odin'
    after(executor, 'import "core:time"', '\n@(thread_local) blend_released: int')
    after(executor, 'budget_reason := "connection_slots"\n\tdefer {', '''
        if os.exists("blend") && rejection^ != .None {
            if rejection^ != .Worker_Limit do panic("unexpected blend refusal")
            if request.operation == .Monitor_Maintenance {
                if budget_reason != "writer_slots" || port.writer_in_flight != 48 do panic("slot refusal")
                if os.exists("blend-full") {
                    if !os.exists("blend-read") || os.exists("blend-still-full") do panic("unexpected retry")
                    pressure_mark("blend-still-full")
                } else {
                    if os.remove("active") != nil do panic("disarm blend timer")
                    pressure_mark("blend-full")
                }
            } else {
                need := size_of(Completion)+size_of(Order_Stream)+len(request.workspace)+len(request.actor)+len(request.subject)+len(request.body)+mem.Megabyte
                if request.opcode != .C_ApplyTransaction || budget_reason != "writer_bytes" || port.writer_in_flight != 9 ||
                   need <= 10*mem.Megabyte-port.writer_charged_bytes {panic("byte refusal")}
                pressure_mark("blend-bytes")
            }
        }''')
    after(executor, 'published = true\n\tif rejection != nil do rejection^ = .None', '''
    if os.exists("blend") || os.exists("flow") {
        if e.capacity != 64 || e.read_reserved_requests != 16 || e.byte_budget != 16*mem.Megabyte ||
           e.read_reserved_bytes != 6*mem.Megabyte || e.max_result_bytes != mem.Megabyte {panic("production limits")}
        if request.opcode == .C_GetTasks && lane != 1 do panic("wrong read lane")
    }
    if lane == 0 && os.exists("blend") {
        buf: [96]byte
        if request.shard != 0 do panic("blend shard")
        if request.operation == .Monitor_Maintenance {
            if port.writer_in_flight != 48 || !os.exists("blend-first") do panic("late retry")
            pressure_mark("blend-retry")
        } else {
            expected := size_of(Completion)+size_of(Order_Stream)+len(request.workspace)+len(request.actor)+len(request.subject)
            if request.operation == .Create_Task {
                expected += pr.MAX_USERNAME_LENGTH+len(request.task.title)+len(request.task.description)+len(request.task.created_by)
            } else {expected += mem.Megabyte+len(request.body)}
            if expected != charge do panic("wrong blend charge")
            n := request.operation == .Create_Task ? request.operation_id[14] : request.operation_id[15]
            pressure_mark(fmt.bprintf(buf[:], "blend-in-%d-%d", n, port.writer_charged_bytes))
        }
    }
    if lane == 0 && os.exists("flow") {
        if request.shard != 0 do panic("flow shard")
        if request.operation == .Monitor_Maintenance {
            if port.writer_in_flight != 3 || os.remove("active") != nil do panic("flow admission")
            pressure_mark("flow-page")
        } else if request.operation == .Create_Task {
            if port.writer_in_flight != 2 && port.writer_in_flight != 4 do panic("flow credits")
            pressure_mark(port.writer_in_flight == 2 ? "flow-write-1" : "flow-write-2")
        }
    }''')
    after(executor, 'port.charged_bytes -= job.charge', '''
        if job.lane != 0 && os.exists("blend-full") && os.exists("blend") {
            if job.request.opcode != .C_GetTasks || port.writer_in_flight != 48 do panic("wrong read")
            pressure_mark("blend-read")
        }''')
    after(executor, 'port.writer_charged_bytes -= job.charge', '''
            if os.exists("blend") {
                blend_released += 1
                r := job.request
                rank := r.operation == .Monitor_Maintenance ? 49 : int(r.operation == .Create_Task ? r.operation_id[14] : r.operation_id[15])
                if rank != blend_released || port.writer_in_flight != (rank == 1 ? 48 : 49)-rank do panic("blend release order")
                if rank == 1 do pressure_mark("blend-first")
                if rank == 2 && !os.exists("blend-retry") do panic("missed retry")
                if rank == 32 && os.remove("blend-second") != nil do panic("second group gate")
                buf: [64]byte
                pressure_mark(fmt.bprintf(buf[:], "blend-release-%d", rank))
            }
            if os.exists("blend") && job.request.operation == .Monitor_Maintenance {
                if port.writer_in_flight != 0 || port.writer_charged_bytes != 0 do panic("undrained blend")
                pressure_mark("blend-drained")
            }
            if os.exists("flow") && job.result.command.spool.open {
                if port.writer_in_flight != 3 || !os.exists("flow-held") || job.result.delivery_failed do panic("early stream release")
                maintenance_hold("flow-return")
                pressure_mark("flow-released")
            }''')
    after(executor, 'port.streaming -= 1', '''
                    if os.exists("flow") {
                        if port.streaming != 0 || !os.exists("flow-released") do panic("missing worker release")
                        pressure_mark("flow-final")
                    }''')
    after(executor, 'if worked do continue\n\t\twake_drain(&e.wakes[lane])', '''
        if lane == 0 && os.exists("flow-held") && !os.exists("flow-hold") && os.exists("flow-return") {
            if os.remove("flow-return") != nil do panic("writer scan")
        }''')
    after(executor, 'if job, ok := spsc.try_pop(port.returns); ok {', '''
                if os.exists("flow") && job.result.command.more {
                    if lane != 0 || port.streaming != 1 || job.request.opcode != .C_ApplyTransaction || job.result.command.bytes <= 0 do panic("flow chunk")
                    pressure_mark("flow-held")
                    maintenance_hold("flow-hold")
                }''')
    after(executor, 'jobs: [GROUP_COMMIT_MAX_JOBS]^Completion', '''
    if os.exists("blend") {
        maintenance_hold("blend-hold")
        if first.request.operation_id[14] == 33 do maintenance_hold("blend-second")
    }''')
    after(executor, 'count, bytes := 0, 0\n\tjob := first', '''
    if os.exists("flow") && first.request.operation == .Create_Task {
        if !os.exists("flow-final") do panic("queued group overtook final stream return")
        pressure_mark("flow-start")
    }''')
    after(executor, 'if rc == sql.OK do rc = commit(store, first.request.shard, count)', '''
    if os.exists("blend") && !os.exists("blend-drained") {
        start := int(first.request.operation_id[14])
        position := 0
        for item, i in jobs[:count] {
            if rc != sql.OK || item.result.status != sql.OK || item.result.replayed do panic("blend commit")
            r := item.request
            if r.operation == .Monitor_Maintenance {position = i+1} else if r.opcode == .C_ApplyTransaction {
                if int(r.operation_id[15]) != start+i do panic("transaction order")
            } else if r.operation != .Create_Task || int(r.operation_id[14]) != start+i do panic("small order")
        }
        buf: [96]byte
        pressure_mark(fmt.bprintf(buf[:], "blend-group-%d-%d-%d", start, count, position))
    }
    if os.exists("flow") && first.request.operation == .Create_Task {
        if !os.exists("flow-final") || rc != sql.OK || count != 3 || jobs[1].request.operation != .Monitor_Maintenance ||
           jobs[2].request.operation != .Create_Task {panic("flow group")}
        for item in jobs[:count] {if item.result.status != sql.OK do panic("flow result")}
        pressure_mark("flow-group")
    }''')
    after('worker_db.odin', 'td.database.stopping = true', '''
    if os.exists("flow-hold") {
        if td.database.port.writer_in_flight != 4 || !td.database.monitor_pending do panic("shutdown credits")
        maintenance_mark("flow-stopping")
    }''')
    after('worker_db.odin', 'db.release_completion(td.database.port, job)', '''
    if os.exists("flow-group") && td.database.port.in_flight == 0 {
        if td.database.port.writer_in_flight != 0 || td.database.port.charged_bytes != 0 || td.database.port.writer_charged_bytes != 0 ||
           td.database.monitor_pending || len(td.database.pending) != 0 {panic("flow did not drain")}
        maintenance_mark("flow-drained")
    }''')
    after('worker_db.odin', 'if !pending.resync_started && !job.result.delivery_failed {', '''
            if job.result.command.more && os.exists("flow") {
                for handle in td.connection_handles[:] {
                    if handle == {} do continue
                    client := connection_get_by_handle(handle)
                    if client != nil && client.verified_username == "slow" {
                        size := i32(4096)
                        if linux.setsockopt(linux.Fd(client.sock), linux.SOL_SOCKET, linux.Socket_Option.SNDBUF, &size) != .NONE do panic("send buffer")
                    }
                }
            }''')
    after('worker_db.odin', 'pending.callback(c, pending.correlation, job)', '''
            if (job.request.opcode == .C_GetTasks || job.result.command.more) && os.exists("flow") {
                for handle in td.connection_handles[:] {
                    if handle == {} do continue
                    client := connection_get_by_handle(handle)
                    if client != nil && client.verified_username == "slow" {
                        if job.result.command.more && send_queue_len(client) >= 64 do maintenance_mark("flow-burst")
                        // writev can move the entire queue into one outstanding send.
                        if job.request.opcode == .C_GetTasks && client.is_sending && client.send_watchdog_slot != 0 &&
                           os.exists("flow-burst") {maintenance_mark("flow-queued")}
                    }
                }
            }''')


def check_mix(runner, spec, output, report, replay):
    for module, invariants in [('Blend', 'Credits Exact'), ('Flow', 'Ordered Durable')]:
        model = spec/(module+'.tla')
        report['stages'][module] = bfs(runner, model, CFG+'INVARIANTS '+invariants+'\n', output, module)
        original = model.read_text()
        faults = [
            ('blend_late', 'Credits', '(s.collected#1 \\/ s.retried)', 'TRUE'),
            ('blend_duplicate', 'Exact', '!.tasks=@+30', '!.tasks=@+60'),
        ] if module == 'Blend' else [
            ('flow_overtake', 'Ordered', 's.final /\\ s.queued=3', 's.cut /\\ s.queued=3'),
            ('flow_loss', 'Durable', '!.restarted=TRUE', '!.restarted=TRUE, !.writes=0'),
        ]
        try:
            for name, inv, old, new in faults:
                model.write_text(mutate(original, dict(name=name, old=old, new=new)))
                report['mutants'][name] = bfs(runner, model, CFG+'INVARIANT '+inv+'\n', output, name, inv)
        finally:
            model.write_text(original)

    rows = json.loads((output/'blend.json').read_text())
    used = 0
    for row in rows:
        if row == [2] and used+1048576+120000 <= 10*1048576:
            raise ValueError('byte refusal before large request exhausted writer reserve')
        if row[0] != 1:
            continue
        _, n, total = row
        delta = total-used
        large = 2 <= n <= 9
        lo, hi = (1048576+120000, 1048576+131072+4096) if large else (1, 4096)
        if not lo <= delta <= hi or total > 10*1048576:
            raise ValueError(f'writer {n}: invalid charge {delta} at {total}')
        row[2] = 1144 if large else 2
        used = total
    report['blend_writer_bytes'] = used
    replay('blend', rows, 'replays', 'Blend')
    i = rows.index([4])
    replay('blend_early_read', rows[:i-1]+[[4], [3]]+rows[i+1:], module='Blend')
    replay('blend_early_refusal', rows[:i]+[[11], [4]]+rows[i+2:], module='Blend')
    for name, event in [('bytes', [2]), ('read', [4]), ('retry', [5]), ('client', [9])]:
        replay('blend_'+name, [r for r in rows if r != event], module='Blend')
    for case in range(1, 4):
        name = f'flow{case}'
        rows = json.loads((output/(name+'.json')).read_text())
        if rows[0] != [0, case]:
            raise ValueError(f'wrong stream schedule {case}')
        replay(name, rows, 'replays', 'Flow')
        replay(name+'_partial', rows[:-1], module='Flow')
        if case < 3:
            i = rows.index([7])
            replay(name+'_early', rows[:i]+[[13], [7]]+rows[i+2:], module='Flow')
            replay(name+'_early_commit', rows[:i+1]+[[8], [13]]+rows[i+3:], module='Flow')
        else:
            replay(name+'_ghost', rows[:-2]+[[10, 2, 1], [11]], module='Flow')
