package workspace_db

import "core:sync/chan"

budget_gate: chan.Chan(bool)
budget_ready: chan.Chan(int)

budget_signal :: proc(lane: int, event: Probe_Event, count: int) {
	e := event
	e.counter = u64(count)
	probe_end(lane, e)
	chan.send(budget_ready, count)
}
