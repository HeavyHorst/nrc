package workspace_db

import "core:sync/chan"

budget_gate: chan.Chan(bool)
budget_ready: chan.Chan(int)

// Pair each initial writer batch with a reader on the same worker wake.
budget_publish :: proc(job: ^Completion) -> Probe_Event {
	e := probe_begin("publish", job)
	if probe_contended && (e.job == 1 || e.job == 33 || e.job == 49 || e.job == 50) {
		executor_tx.trial = e.job == 1 || e.job == 49 ? 0 : 1
		probe_rendezvous()
		e.start = probe_now()
	}
	return e
}

budget_signal :: proc(lane: int, event: Probe_Event, count: int) {
	e := event
	e.counter = u64(count)
	probe_end(lane, e)
	chan.send(budget_ready, count)
}
