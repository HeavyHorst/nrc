package workspace_db

import "core:sync/chan"

stream_gate: chan.Chan(bool)
stream_pause_at: int

@(thread_local)
stream_chunk: int

stream_pause :: proc(event: Probe_Event) {
	if event.job != 1 do return
	stream_chunk += 1
	if stream_chunk == stream_pause_at do _, _ = chan.recv(stream_gate)
}
