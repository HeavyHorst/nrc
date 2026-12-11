package main

import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:testing"
import pr "protocol"
import sql "sqlite"
import db "workspace_db"

wire_monitoring :: proc(t: ^testing.T, dir: string) {
	tmp, err := os.make_directory_temp("", "nrc-wire-monitor-*", context.allocator)
	if !testing.expect(t, err == nil) do return
	defer {os.remove_all(tmp); delete(tmp)}
	path := fmt.caprintf("%s/model.db", tmp); defer delete(path)
	store, rc := db.open(path, true)
	if !testing.expect_value(t, rc, sql.OK) do return
	defer db.close(&store)
	if !testing.expect_value(t, db.begin(&store), sql.OK) do return
	defer db.rollback(&store)

	execute :: proc(t: ^testing.T, dir: string, store: ^db.Store, frame: []byte, actor: string, at: i64, save: pr.Opcode = {}) -> bool {
		request := db.Request {
			opcode    = pr.get_opcode(frame),
			workspace = "wire",
			actor     = actor,
			subject   = actor,
			timestamp = at,
			body      = frame[2:],
		}
		out := db.Command_Output {
			limit = 1024 * 1024,
		}; defer db.destroy_command_output(&out)
		if !testing.expect_value(t, sqlite_execute_command(store, &request, &out), sql.OK) do return false
		if save != {} {
			for reply in out.frames[:out.count] {
				if pr.get_opcode(reply.payload) == save {wire_save(t, dir, reply.payload); return true}
			}
			return testing.expect(t, false, "missing monitoring reply")
		}
		return true
	}
	wire: [1024]byte
	preview := `{"version":1,"name":"Disk","evaluator":"checker","enabled":true,"interval_ns":60,"timeout_ns":10,"failures":2,"recoveries":1,"missing":3,"webhooks":["ops-v1"]}`
	payload := `{"kind":"http"}`
	n := pr.serializeCreateAssetRequest(
		{asset_type = .Monitor, preview = transmute([]byte)preview, payload = transmute([]byte)payload, payload_raw_len = u32(len(payload))},
		wire[:],
	)
	if !execute(t, dir, &store, wire[:n], "alice", 100) do return
	rows := [3]pr.Monitor_Observation{{"host=a", 0, 1}, {"host=b", 0, 2}, {"host=c", 1, 7.25}}
	run := pr.ApplyMonitorRunRequest {
		correlation_id = 41,
		monitor_id     = 1,
		revision       = 100,
		sequence       = 1,
		observations   = rows[:],
	}
	n = pr.serializeApplyMonitorRunRequest(run, wire[:])
	if !execute(t, dir, &store, wire[:n], "checker", 101) do return
	run.sequence = 2
	n = pr.serializeApplyMonitorRunRequest(run, wire[:])
	if !execute(t, dir, &store, wire[:n], "checker", 102) do return
	if !execute(t, dir, &store, wire[:n], "checker", 103, .S_MonitorRunApplied) do return

	state: [14]byte
	endian.put_u16(state[:], .Big, u16(pr.Opcode.C_GetMonitorState))
	endian.put_u32(state[2:], .Big, 42); endian.put_u64(state[6:], .Big, 1)
	if !execute(t, dir, &store, state[:], "checker", 104, .S_MonitorState) do return
	n = pr.serializeMonitorDeliveryRequest({correlation_id = 43, monitor_id = 1, stream = 1, route = "ops-v1", action = 1}, wire[:])
	if !execute(t, dir, &store, wire[:n], "checker", 105, .S_MonitorDelivery) do return
	n = pr.serializeActOnIncidentRequest({44, 2, 102, 0, ""}, wire[:])
	if !execute(t, dir, &store, wire[:n], "alice", 106, .S_IncidentActionApplied) do return

	status: [33]byte
	endian.put_u16(status[:], .Big, u16(pr.Opcode.C_QueryMonitorStatus))
	endian.put_u32(status[2:], .Big, 45); endian.put_u64(status[6:], .Big, 1); status[31] = 1
	if !execute(t, dir, &store, status[:], "alice", 107, .S_MonitorStatusPage) do return
	open: [15]byte
	endian.put_u16(open[:], .Big, u16(pr.Opcode.C_ListOpenIncidents))
	endian.put_u32(open[2:], .Big, 46); open[14] = 1
	if !execute(t, dir, &store, open[:], "alice", 107, .S_OpenIncidentPage) do return
	n = pr.serializeListIncidentsRequest({correlation_id = 47, limit = 1}, wire[:])
	if !execute(t, dir, &store, wire[:n], "alice", 107, .S_IncidentPage) do return
	n = pr.serializeControlMonitorInstanceRequest({48, 1, 100, 3, 0}, wire[:])
	execute(t, dir, &store, wire[:n], "alice", 108, .S_MonitorInstanceControlled)
}
