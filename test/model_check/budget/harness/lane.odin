package workspace_db

import "core:sync/chan"

budget_gate: chan.Chan(bool)
budget_ready: chan.Chan(int)
budget_load: bool

// In both load schedules, post-tick jobs are 65, 67, ... . The intervening
// even IDs are submitted before the pre-tick drain and must not wait for I/O.
budget_tick_job :: proc(id: int) -> bool {
	return probe_contended && budget_load && id >= 65 && id % 2 == 1
}

budget_publish :: proc(job: ^Completion) -> Probe_Event {
	e := probe_begin("publish", job)
	if budget_tick_job(int(e.job)) {
		executor_tx.trial = int(e.job - 65) / 2
	} else if probe_contended && !budget_load && (e.job == 1 || e.job == 33 || e.job == 49 || e.job == 50) {
		executor_tx.trial = e.job == 1 || e.job == 49 ? 0 : 1
	} else {
		return e
	}
	probe_rendezvous()
	e.start = probe_now()
	return e
}

budget_signal :: proc(lane: int, event: Probe_Event, count: int) {
	e := event
	e.counter = u64(count)
	probe_end(lane, e)
	chan.send(budget_ready, count)
}
