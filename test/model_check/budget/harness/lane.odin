package workspace_db

import "core:sync"
import "core:sync/chan"

budget_gate: chan.Chan(bool)
budget_ready: chan.Chan(int)
budget_load: bool
budget_dispatch: int

// In both load schedules, post-tick jobs are 65, 67, ... . The intervening
// even IDs are submitted before the pre-tick drain and must not wait for I/O.
budget_tick_job :: proc(id: int) -> bool {
	return probe_contended && budget_load && id >= 65 && id % 2 == 1
}

budget_depth :: proc(lane: ^Worker_Lane) -> int {
	q := lane.completions
	return (sync.atomic_load(&q.head.value) - sync.atomic_load(&q.tail.value) + len(q.data)) % len(q.data)
}

budget_publish :: proc(port: ^Worker_Lane, job: ^Completion) -> Probe_Event {
	e := probe_begin("publish", job)
	e.rows_before = i64(budget_depth(port))
	if budget_tick_job(int(e.job)) {
		executor_tx.trial = int(e.job - 65) / 2
		probe_rendezvous()
		// Do not start timing until the worker has entered its callback wave.
		deadline := probe_now() + 5_000_000_000
		for spins := 0; sync.atomic_load(&budget_dispatch) != int(e.job); spins += 1 {
			if spins % 1024 == 1023 do assert(probe_now() < deadline)
			sync.cpu_relax()
		}
	} else if probe_contended && !budget_load && (e.job == 1 || e.job == 33 || e.job == 49 || e.job == 50) {
		executor_tx.trial = e.job == 1 || e.job == 49 ? 0 : 1
		probe_rendezvous()
	}
	e.start = probe_now()
	return e
}

budget_signal :: proc(port: ^Worker_Lane, lane: int, event: Probe_Event, count: int) {
	e := event
	e.counter = u64(count)
	e.rows_after = i64(budget_depth(port))
	e.accepted = sync.atomic_load(&port.owner.wake.pending)
	// Keep the stop captured at wake_signal return. The worker cannot drain
	// this lane until the notification below; eventfd readiness is shared.
	append(&probe_logs[lane], e)
	chan.send(budget_ready, count)
}
