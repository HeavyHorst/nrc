"""Match retained room and DM histories from real NRC restarts, then explore TLC."""
import argparse
import json
import os
import subprocess
from pathlib import Path

from campaign_report import campaign_report
from interval_replay import check_intervals, recheck_intervals
from model_hunts import bfs
from run_browser_recovery import ROOT, CFG, vector
from run_mutation_audit import mutate


RETAINED = r'''
\* Two membership bits followed by the durable message IDs in sequence order.
RECURSIVE Page(_,_)
Page(v,n) == IF n=0 THEN <<>> ELSE <<n,v[n+2]>> \o Page(v,n-1)
Apply(v,e) ==
    LET cid == e[4]
        high == Len(v)-2
        result == SubSeq(e,5,Len(e))
    IN CASE cid=62 -> IF v[1]=1 /\ result= <<cid>> THEN {[v EXCEPT ![1]=0]} ELSE {}
         [] cid \in {12,14} -> IF v[Writer]=1 /\ e[6]=high+1 THEN {Append(v,e[5])} ELSE {}
         [] cid \in {63,64} -> IF result= <<v[cid-62]>> THEN {v} ELSE {}
         [] OTHER -> LET before == e[5]
                         last == IF before=0 THEN high ELSE before-1
                         user == IF cid=54 THEN 2 ELSE 1
                         reply == IF v[user]=0 THEN <<0>> ELSE <<before,high>> \o Page(v,last)
                     IN IF result=reply THEN {v} ELSE {}
Accept(v) == Len(v)=Len(Initial)+1 /\ v[2]=1
'''


EXPIRY = r'''
\* Expiring sealed segments advances the floor without renumbering the tail.
Initial == 0
Messages == <<41,2,3,4,55>>
RECURSIVE Visible(_,_)
Visible(f,n) == IF n=f THEN <<>> ELSE <<n,Messages[n]>> \o Visible(f,n-1)
Apply(f,e) ==
    IF e[4]=0 THEN IF f=0 /\ e[5]=Len(Messages)-1 THEN {e[5]} ELSE {}
    ELSE IF SubSeq(e,5,Len(e))= <<0,Len(Messages)>> \o Visible(f,Len(Messages)) THEN {f} ELSE {}
Accept(f) == f=4
'''


def retained_inputs(output):
    for case in (5, 6, 8):
        name = f'retained{case}'
        rows = json.loads((output / f'{name}.json').read_text())
        room = case == 5
        if room:
            rows, expiry = rows[:3], rows[3:]
            if ([(r[0], r[3]) for r in expiry] != [(3, 53), (4, 0), (5, 51)]
                    or len(expiry[1]) != 5 or expiry[0][1] < rows[2][2]
                    or expiry[2][1] < max(r[2] for r in expiry[:2])):
                raise ValueError('wrong expiry requests or restart boundary')
            bad = {k: [r.copy() for r in expiry] for k in ('response', 'final', 'timing')}
            bad['response'][1][4] -= 1
            bad['final'][2].extend([4, 4])  # resurrected by extending retention
            bad['timing'][0][1:3] = [expiry[1][2], expiry[2][1]]
            yield 'expiry', expiry, EXPIRY, bad, 0, None
        initial = [1, 1, 41, 2, 3] if room else [1, 1, 1]
        writer = 2 if case == 6 else 1  # Bob vs another device of the departing Alice
        requests = [(1, 52), (2, 14), (3, 51)] if room else [
            (1, 62), (2, 12), (3, 52), (4, 63), (5, 64), (5, 54)]
        final = 2 if room else 3
        if ([(r[0], r[3]) for r in rows] != requests or rows[1][4:5] != [4 if room else 2]
                or len(rows[1]) != 6 or rows[-1][4] != 0 or (room and rows[0][4] != 3)
                or max(r[1] for r in rows[:final]) >= min(r[2] for r in rows[:final])
                or min(r[1] for r in rows[final:]) < max(r[2] for r in rows[:final])):
            raise ValueError(f'{name}: wrong requests or restart boundary')
        bad = {k: [r.copy() for r in rows] for k in ('response', 'final', 'timing')}
        bad['response'][1][5] += 1
        bad['final'][-1][-1] += 1
        if room:
            # A snapshot taken after append cannot report the old high water.
            bad['timing'][0][1:3] = [rows[1][2], rows[2][1]]
        else:
            # A read finishing before leave cannot be denied.
            bad['timing'][2][1:3] = [rows[2][1], rows[0][1]]
        model = f'Initial == {vector(initial)}\nWriter == {writer}\n'+RETAINED
        yield name, rows, model, bad, initial, writer


def recheck(output, intervals):
    for name, rows, model, bad, initial, writer in retained_inputs(output):
        evidence = intervals[name]
        states = [initial]
        for index in evidence['order']:
            row = rows[index-1]
            cid, result = row[3], row[4:]
            state = states[-1]
            if name == 'expiry':
                if cid == 0:
                    state = 4
                    expected = [state]
                else:
                    expected = [0, 5]
                    for seq, msg in reversed(list(enumerate([41, 2, 3, 4, 55], 1))):
                        if seq > state:
                            expected.extend([seq, msg])
            elif cid == 62:
                state = [0, *state[1:]]
                expected = [cid]
            elif cid in (12, 14):
                if not state[writer-1]:
                    raise ValueError(f'{name}: send after leaving')
                state = [*state, result[0]]
                expected = [result[0], len(state)-2]
            elif cid in (63, 64):
                expected = [state[cid-63]]
            elif not state[int(cid == 54)]:
                expected = [0]
            else:
                before = 3 if cid == 52 else 0
                expected = [before, len(state)-2]
                for seq in range(len(state)-2, 0, -1):
                    if not before or seq < before:
                        expected.extend([seq, state[seq+1]])
            if expected != result:
                raise ValueError(f'{name}: wrong reply for {cid}')
            states.append(state)
        recheck_intervals(output, 'retained/spec', name, rows, model, bad, evidence, states)


def instrument(work):
    def insert(file, anchor, extra):
        target = work / file
        target.write_text(mutate(target.read_text(), dict(name=file, old=anchor, new=anchor+'\n'+extra)))

    path = work / 'retained_message_handlers.odin'
    source = path.read_text()
    source = mutate(source, dict(name='format', old='import "core:mem"', new='import "core:mem"\nimport "core:fmt"'))
    for cut, anchor in enumerate(('_ = nrc_io_append_wal(store.wal.file,',
                                    'resume_durable_outboxes(&store.durability_waiters)'), 1):
        gate = f'''model_exit := os.get_env_alloc("NRC_MODEL_EXIT", context.allocator)
        if model_exit == "{cut}" {{
            model_site("exit", {80+cut}, store.high_water, store.wal.buffered_record_count, store.wal.durable_record_count)
            os.exit({80+cut})
        }}
        delete(model_exit)
        '''
        if cut == 2:
            gate = '''model_site("sync", store.high_water, snapshot.record_count, store.wal.durable_record_count, store.wal.pending_bytes)
        ''' + gate
        source = mutate(source, dict(name='exit', old=anchor, new=gate+anchor))
    path.write_text(source + '''
// All observations belong to the single worker owning the isolated shard.
@(thread_local) model_order: u64
model_site :: proc(site: string, key: u64, fields: ..u64) {
    name, data: [256]byte
    file := fmt.bprintf(name[:], "site-%s-%d", site, key)
    identity := os.get_env_alloc("NRC_MODEL_IDENTITY", context.allocator)
    defer delete(identity)
    model_order += 1
    n := len(fmt.bprintf(data[:], "%s %d ", identity, model_order))
    for value in fields do n += len(fmt.bprintf(data[n:], "%d ", value))
    if os.exists(file) || os.write_entire_file(file, data[:n]) != nil do panic("model site")
}
@(thread_local) model_reader: ^Retained_History_Context
@(thread_local) model_peer: ^Retained_Dedup_Context
@(thread_local) model_sync: ^Message_Store
model_mark :: proc(name: string) {
    if os.write_entire_file(name, nil) != nil do panic("model marker")
}
model_resume_sync :: proc() {
    if model_reader != nil && model_reader.correlation_id == 53 && os.exists("expire") {
        model_release()
    }
    if model_sync != nil && !os.exists("hold-sync") {
        store := model_sync
        model_sync = nil
        model_site("resumed", store.high_water, u64(store.fsync_in_flight), store.wal.durable_record_count)
        retained_message_fsync_complete(store, .NONE)
    }
}
model_release :: proc() {
    if model_reader != nil {
        ctx := model_reader
        model_reader = nil
        retained_history_finish(ctx)
    }
    if model_peer != nil {
        ctx := model_peer
        model_peer = nil
        retained_message_queue_append(ctx, false)
    }
}
''')
    # Only the worker owning the request touches a delayed context. Let the
    # worker keep polling while a commit, duplicate or leave is outstanding.
    insert(path, 'if store == nil || !store.fsync_in_flight do return', '''
        if err == .NONE && os.exists("hold-sync") {
            model_sync = store
            model_site("due", store.high_water, u64(store.fsync_in_flight), store.wal.durable_record_count)
            model_mark("sync-due")
            return
        }''')
    insert('worker.odin', 'worker_finish_callback_wave :: proc() -> (did_work, ok: bool) {', 'model_resume_sync()')
    insert(path, 'os.exit(82)\n        }',
           'if os.exists("sync-due") do model_mark("synced")')
    insert(path, 'store.pending_dedup[key] = pending_index', '''
        model_site("stage", ctx.message.sequence, u64(ctx.correlation_id), u64(ctx.message.client_message_id[0]),
                   store.wal.buffered_record_count, u64(len(store.pending_appends)), store.high_water)
        if ctx.correlation_id == 11 && os.exists("hold-primary") {
            model_mark("staged")
            return true
        }''')
    insert(path, 'append(&store.pending_appends, Message_Pending_Append{ctx = ctx, sequence = primary.sequence, duplicate = true})', '''
        if ctx.correlation_id == 15 && os.exists("hold-primary") {
            follower := store.pending_appends[len(store.pending_appends)-1]
            model_site("follow", u64(ctx.correlation_id), follower.sequence, u64(follower.duplicate),
                       u64(ctx.message.client_message_id[0]), store.wal.buffered_record_count, u64(len(store.pending_appends)))
            model_mark("follower")
            retained_message_schedule_store_flush(store)
        }''')
    insert(path, '_ = retained_message_finish_staged_batch(store, write_ok)', '''
        if write_ok {
            model_site("write", store.high_water, store.wal.record_count, store.wal.durable_record_count,
                       u64(len(store.pending_appends)), store.wal.buffered_record_count, u64(store.wal.pending_bytes > 0))
        }''')
    insert(path, 'if result == .Appended || result == .Duplicate {\n\t\tctx.message.sequence = sequence', '''
        model_site("result", u64(ctx.correlation_id), sequence, u64(ctx.message.client_message_id[0]),
                   u64(result == .Appended), u64(ctx.message.sender_principal == "bob"), u64(model_peer != nil))''')
    insert(path, 'delete(ctx.workspace); delete(ctx.specs); delete(ctx.active_specs); delete(ctx.frozen_specs); retained_history_clear_record_batch(ctx)', '''
        if ctx.correlation_id == 52 || ctx.correlation_id == 53 {
            model_site("release", u64(ctx.correlation_id), u64(ctx.holds_store_reader), u64(ctx.store.async_readers))
        }''')
    insert(path, 'retained_history_finish :: proc(ctx: ^Retained_History_Context) {', '''
        if ctx.correlation_id == 51 && ctx.store.retention == 5*time.Minute {
            model_site("config", 51, u64(ctx.store.retention))
        }
        retain := ctx.correlation_id == 53
        if retain && !os.exists("expire") {
            assert(ctx.holds_store_reader)
            model_site("pin", 53, u64(ctx.store.async_readers), ctx.high_water, u64(len(ctx.messages)))
            model_reader = ctx
            model_mark("pinned-expiry")
            return
        }
        target := ctx.store
        maintenance_time: i64
        defer {
            if retain {
                assert(target.async_readers == 0)
                if !maintain_message_store(target, maintenance_time, false) do panic("retention")
            }
        }
        if retain {
            store := target
            assert(ctx.holds_store_reader && len(store.segments) == 4 && len(ctx.messages) == 5)
            maintenance_time = store.segments[3].max_time + i64(store.retention) + 1
            if !maintain_message_store(store, maintenance_time, false) do panic("held retention")
            assert(!store.lifecycle_in_flight && len(store.segments) == 4)
        }
        if ctx.correlation_id == 52 && !os.exists("reading") {
            assert(ctx.holds_store_reader && ctx.store.async_readers > 0 && len(ctx.messages) > 0)
            model_site("pin", 52, u64(ctx.store.async_readers), ctx.high_water, u64(len(ctx.messages)))
            model_reader = ctx
            model_mark("reading")
            return
        }''')
    # The production reader guard must return before the next statement.
    insert(path, 'if store.frozen != nil do return true', '''
        pinned := model_reader != nil && model_reader.correlation_id == 52 && model_reader.store == store && os.exists("rotate")
        defer {
            if pinned {
                model_site("block", 52, u64(store.async_readers), u64(len(store.segments)), u64(store.rotation_pending))
                model_mark("blocked-roll")
                model_release()
            }
        }''')
    insert(path, 'if store.async_readers != 0 do return true',
           'assert(!pinned, "rotation passed the pinned reader")')
    insert('message_store_runtime.odin', 'if remove_count == 0 do return true', '''
        if store.async_readers > 0 && remove_count == 4 {
            model_site("block", 53, u64(store.async_readers), u64(remove_count), u64(store.lifecycle_in_flight))
            model_mark("blocked-retain")
        }''')
    insert('message_store_runtime.odin', 'if store.async_readers > 0 do return true', 'assert(store.async_readers == 0)')
    insert('storage_lifecycle.odin', 'removed := len(s.segments) - len(plan.store.segments)',
           'model_last_removed := s.segments[removed-1].last_seq')
    insert('storage_lifecycle.odin', 's.total_bytes = plan.store.total_bytes; s.purge_floor_ns = plan.store.purge_floor_ns', '''
        model_site("expire", model_last_removed, u64(removed), u64(len(s.segments)), u64(s.async_readers), s.high_water)
        if removed == 4 do model_mark("retained")''')
    insert('storage_lifecycle.odin', 's.seal_phase = .Published', '''
        model_site("seal", descriptor.last_seq, descriptor.first_seq, u64(len(s.segments)))
        marks := [5]string{"", "sealed-1", "sealed-2", "sealed-3", "sealed-4"}
        if descriptor.last_seq <= 4 do model_mark(marks[descriptor.last_seq])''')
    insert(path, '\n\tctx.counts_connection_io = true', '''
        if ctx.correlation_id == 12 && os.exists("hold-peer") {
            model_peer = ctx
            model_site("hold", 12, u64(ctx.message.client_message_id[0]), u64(ctx.message.sender_principal == "bob"), u64(ctx.io_ctx.pinned))
            model_mark("admitted")
            return
        }''')
    insert('sqlite_dms.odin', '// Finish the membership pass before issuing the first success frame.', '''
        model_site("membership", u64(correlation), u64(is_user_in_dm(ws, "alice", state.id)),
                   u64(is_user_in_dm(ws, "bob", state.id)), u64(is_user_online(ws, "bob")))
        if !adding do model_release()''')
    insert('message_store_runtime.odin', 'initialized = written', '''
        if written && store.shard == int(shard_for_workspace(transmute([]byte)string("model-chat"))) {
            model_site("open", 0, store.high_water, store.wal.durable_record_count, u64(len(store.pending_appends)),
                       u64(len(store.segments)), u64(store.retention))
        }''')
    insert('message_store_runtime.odin', 'c.store.high_water = m.sequence', '''
        model_site("recovered", m.sequence, u64(m.client_message_id[0]))''')


def observe(work, output):
    instrument(work)
    path = work / 'retained_message_handlers.odin'
    subprocess.run(['go', 'test', '-count=1', '-run', '^TestRetainedModel$', '-v', '.'],
                   cwd=work/'test/e2e', env=dict(os.environ, NRC_RETAINED_TRACE=str(output)), check=True)

    # Rebuild the disposable server with one regression. Only the observer
    # should distinguish this replay from the unmodified after-sync case.
    mutant = output / 'rebroadcast'
    mutant.mkdir()
    path.write_text(mutate(path.read_text(), dict(name='rebroadcast',
        old='if result == .Appended do broadcast_retained_message(',
        new='broadcast_retained_message(')))
    subprocess.run(['go', 'test', '-count=1', '-run', '^TestRetainedModel$/^2$', '-v', '.'],
                   cwd=work/'test/e2e', env=dict(os.environ, NRC_RETAINED_TRACE=str(mutant)), check=True)


def controls(output, case, events):
    tag, replacement = {1: (3, []), 2: (4, [[4,82],[1,11,1]]), 3: (1, [[1,11,2]]),
                        4: (9, [[1,23,1],[9]]), 5: (18, []), 6: (8, [[8,1]]),
                        7: (15, [[15,0]]), 8: (12, [])}[case]
    i = next(i for i, event in enumerate(events) if event[0] == tag)
    j = max(j for j, event in enumerate(events) if event[0] == 2)
    result = {'wrong': events[:j] + [events[j][:-1] + [events[j][-1]+1]] + events[j+1:],
              'boundary': events[:i] + replacement + events[i+1:]}
    if case == 2:
        changed = json.loads((output / 'rebroadcast/chat2.json').read_text())
        if events[-1] != [19, 0] or changed != events[:-1] + [[19, 1]]:
            raise ValueError('expected exactly one extra replay broadcast')
        result['rebroadcast'] = changed
    if case == 4:
        result['suffix'] = events + [[1,21,1]]
    return result


def check(work, output, report):
    runner = subprocess.check_output(['bash', 'test/fetch_specular_lite.sh'], cwd=work, text=True).strip()
    spec = work / 'test/model_check/retained/spec'
    model = spec / 'Retained.tla'
    trace = spec / 'Trace.tla'
    report.update(replays={}, negative={}, mutants={}, hunts={}, retained_evidence={'version': 2, 'runs': 8})
    for name, rows, reference, bad, _, _ in retained_inputs(output):
        check_intervals(runner, spec, output, report, name, rows, reference, bad)
    for case in range(1, 9):
        events = json.loads((output / f'chat{case}.json').read_text())
        if events[0] != [0, case]:
            raise ValueError(f'wrong scenario {case}')
        for kind, rows in {'chat': events, **controls(output, case, events)}.items():
            negative = kind != 'chat'
            name = f'{kind}{case}'
            log = '<<' + ','.join(map(vector, rows)) + '>>'
            trace.write_text(rf'''---- MODULE Trace ----
EXTENDS Retained
VARIABLE cursor
Log == {log}
Start == Init /\ cursor=0
Match == /\ Action
         /\ IF s'.event= <<>> THEN UNCHANGED cursor
            ELSE /\ cursor<Len(Log) /\ Log[cursor+1]=s'.event /\ cursor'=cursor+1
Step == Match \/ UNCHANGED <<s,cursor>>
Missing == ~(Done /\ cursor=Len(Log))
====
''')
            (output / f'{name}.tla').write_text(trace.read_text())
            result = bfs(runner, trace, 'INIT Start\nNEXT Step\nINVARIANT Missing\n', output, name,
                         None if negative else 'Missing')
            report['negative' if negative else 'replays'][name] = result
    report['search'] = bfs(runner, model, CFG+'INVARIANTS Durable Once Membership Retention Pinned\n', output, 'search')
    for inv in ('NoPeerFirst', 'NoLeaveFirst'):
        report['hunts'][inv] = bfs(runner, model, CFG+'INVARIANT '+inv+'\n', output, inv, inv)
    original = model.read_text()
    for name, inv, old, new in [
        ('early', 'Durable', 'Move("sync", IF', 'Move("ack", IF'),
        ('loss', 'Durable', '!.rows=SubSeq(s.rows,1,s.synced)', '!.rows= <<>>, !.synced=0'),
        ('pending', 'Once', '!.pending=s.pending', '!.pending=Append(s.pending,41)'),
        ('replay', 'Once', 'IF Hit THEN @ ELSE Append(@,41)', 'Append(@,41)'),
        ('leave', 'Membership', '!.alice=0', '!.alice=0, !.bob=0'),
        ('expire', 'Retention', '!.floor=4', '!.floor=5'),
        ('resurrect', 'Retention', 'Move("long", <<3>>)', '[Move("long", <<3>>) EXCEPT !.floor=0]'),
        ('pin', 'Pinned', 'Move("release", <<18>>)', '[Move("release", <<18>>) EXCEPT !.sealed=3]'),
    ]:
        model.write_text(mutate(original, dict(name=name, old=old, new=new)))
        report['mutants'][name] = bfs(runner, model, CFG+'INVARIANT '+inv+'\n', output, name, inv)
    model.write_text(original)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    with campaign_report(ROOT, 'retained', parser.parse_args()) as (work, output, report):
        observe(work, output)
        check(work, output, report)
        report['status'] = 'passed'


if __name__ == '__main__':
    main()
