package workspace_db

import "core:sync/chan"
import "core:sys/linux"

stream_gate: chan.Chan(bool)
stream_pause_at: int

@(thread_local)
stream_chunk: int

stream_pause :: proc(event: Probe_Event) {
	if event.job != 1 do return
	stream_chunk += 1
	if probe_contended && stream_chunk > 1 do chan.send(stream_gate, true)
	if stream_chunk == stream_pause_at do _, _ = chan.recv(stream_gate)
}

// After a nonfinal return, race the next push + wake against the worker's
// rearm. The worker can see the push even before the producer signals.
stream_publish :: proc(job: ^Completion) -> Probe_Event {
	e := probe_begin("publish", job)
	if probe_contended && e.job == 1 && stream_chunk > 0 {
		executor_tx.trial = stream_chunk - 1
		probe_rendezvous()
		e.start = probe_now()
	}
	return e
}

stream_rearm :: proc(port: ^Worker_Port) {
	if !probe_contended {
		rearm_completions(port)
		return
	}
	log := probe_logs[2][:]
	last := &log[len(log) - 1]
	if last.op == "release" && last.more && last.point_start == 0 {
		probe_rendezvous()
		last.point_start = probe_now()
		rearm_completions(port)
		last.point_stop = probe_now()
		// Both calls have returned. Check before the worker can drain on timeout.
		_, _ = chan.recv(stream_gate)
		fds := [1]linux.Poll_Fd{{fd = port.wake.fd, events = {.IN}}}
		n, err := linux.poll(fds[:], 0)
		assert(err == .NONE)
		last.found = n == 1 && .IN in fds[0].revents
		executor_tx.trial += 1
	} else {
		rearm_completions(port)
	}
}
