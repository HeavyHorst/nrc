package e2e

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"syscall"
	"testing"
	"time"

	"github.com/cespare/xxhash/v2"
	"github.com/gorilla/websocket"
	p "github.com/heavyhorst/nrc/protocol-go"
)

func monitorSave(t *testing.T, out, name string, samples any) {
	t.Helper()
	data, err := json.Marshal(samples)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(out, name+".disk.json"), data, 0600); err != nil {
		t.Fatal(err)
	}
}

func monitorDeath(t *testing.T, server *serverProcess) []int {
	t.Helper()
	server.killAndWait(t)
	exit := server.cmd.ProcessState
	status := exit.Sys().(syscall.WaitStatus)
	if !status.Signaled() || status.Signal() != syscall.SIGKILL {
		t.Fatalf("unexpected server exit: %s", exit)
	}
	return []int{exit.Pid(), int(status.Signal())}
}

// After SIGKILL even a read-only SQLite connection can rebuild the WAL
// index. Leave the original files untouched for the restarting NRC process.
func monitorCrashCopy(t *testing.T, path string) string {
	t.Helper()
	copyPath := filepath.Join(t.TempDir(), filepath.Base(path))
	for _, suffix := range []string{"", "-wal"} {
		data, err := os.ReadFile(path + suffix)
		if suffix == "-wal" && os.IsNotExist(err) {
			continue
		}
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(copyPath+suffix, data, 0600); err != nil {
			t.Fatal(err)
		}
	}
	return copyPath
}

// Called from the campaign's instrumented TestMonitorRace after both
// replies, each status and each new server's ready handshake.
func monitorRaceDisk(t *testing.T, dir string, pid int) []int64 {
	t.Helper()
	path := filepath.Join(dir, "data", "sharded-00000000000000000001", fmt.Sprintf("shard_%03d", xxhash.Sum64String("monitor-race")%256), "workspace.sqlite3")
	data, err := exec.Command("python3", "-I", "-c", `
import json, sqlite3, struct, sys
from pathlib import Path
db = sqlite3.connect(Path(sys.argv[1]).as_uri()+'?mode=ro', uri=True)
db.row_factory = sqlite3.Row
db.execute('BEGIN')
def num(x): return int.from_bytes(x, 'big')
r, = db.execute('SELECT * FROM monitor_runs')
i, = db.execute('SELECT * FROM monitor_instances')
a, = db.execute('SELECT * FROM assets WHERE id=?', (r['monitor_id'],))
assert r['workspace']==i['workspace']==a['workspace']==b'monitor-race'
assert r['monitor_id']==i['monitor_id']==r['receipt'][:8] and i['identity']==b'disk'
assert i['sequence']==r['sequence']==r['receipt'][16:24] and i['has_value']
assert r['revision']==num(r['receipt'][8:16])
v, = struct.unpack('>d', i['value_bits'])
assert v==int(v) and i['observation']==1
episodes = list(db.execute('SELECT * FROM monitor_episodes'))
assert len(episodes)==i['incident_open']
if episodes:
    e, = episodes
    assert e['instance_id']==i['id'] and not e['closed_at'] and num(e['episode'])==1
print(json.dumps([num(r['monitor_id']),num(i['id']),a['updated_at'],r['revision'],
                  num(i['sequence']),int(v),i['failures'],i['incident_open']]))
`, path).CombinedOutput()
	var row []int64
	if err != nil || json.Unmarshal(data, &row) != nil {
		t.Fatalf("race snapshot: %v %s", err, data)
	}
	return append(row, int64(pid))
}

// No other request is in flight. Read the committed rows before issuing the
// next request, including after errors and retries that should change nothing.
func monitorStorage(t *testing.T, path string) []int {
	t.Helper()
	data, err := exec.Command("python3", "-I", "-c", `
import json, sqlite3, sys
from pathlib import Path
db = sqlite3.connect(Path(sys.argv[1]).as_uri()+'?mode=ro', uri=True)
db.row_factory = sqlite3.Row
db.execute('BEGIN')
def num(x): return int.from_bytes(x, 'big')
def rows(table, tail=''):
    result = list(db.execute('SELECT * FROM monitor_'+table+' '+tail))
    assert all(r['workspace']==b'monitor-model' for r in result)
    return result
def status(obj): return {'firing':1,'recovered':2,'removed':3}[obj['status']]
def ack(obj): return int(bool(obj.get('acknowledged_by')))
inst, runs = rows('instances'), rows('runs')
state = [0]*6
if inst or runs:
    i, = inst
    r, = runs
    assert r['sequence']==i['sequence'] and r['monitor_id']==i['monitor_id'] and i['identity']==b'disk'
    revision, = db.execute('SELECT updated_at FROM assets WHERE id=?',(r['monitor_id'],)).fetchone()
    assert r['receipt'][:8]==r['monitor_id'] and r['revision']==revision
    # Retiring advances the acceptance fence without rewriting the old run.
    prior = num(r['receipt'][8:16])
    assert (prior < revision if i['retired'] else prior == revision)
    state = [num(i['sequence']),i['observation'],i['failures'],i['missing'],num(i['episode']),i['retired']]
episodes = rows('episodes','ORDER BY episode')
assert len(episodes)==state[4]
first = [0,0]
for ordinal, episode in enumerate(episodes, 1):
    preview, = db.execute('SELECT preview FROM assets WHERE id=?',(episode['incident_id'],)).fetchone()
    obj = json.loads(preview)
    assert num(episode['episode'])==int(obj['episode'])==ordinal
    assert episode['instance_id']==i['id'] and bool(episode['closed_at'])==(status(obj)!=1)
    if ordinal==1:
        first = [status(obj),ack(obj)]
    else:
        assert status(obj)==1 and not ack(obj)
queue = []
lease = 0
for d in rows('deliveries','ORDER BY id'):
    assert d['route']==b'ops' and d['stream']==1 and not d['dead']
    obj = json.loads(d['body'])['incident']
    assert d['generation']==d['attempts']==int(d['lease_until']>0)
    if d['generation']:
        assert not queue and d['actor']==b'checker'
        lease = d['generation']
    queue.append(status(obj)+2*ack(obj))
settled = 0
receipts = rows('delivery_receipts')
if receipts:
    receipt, = receipts
    assert receipt['action']==2 and receipt['generation']==1 and receipt['route']==b'ops'
    settled = num(receipt['id'])
print(json.dumps(state+first+[lease,settled,len(queue)]+queue))
`, path).CombinedOutput()
	var row []int
	if err != nil || json.Unmarshal(data, &row) != nil {
		t.Fatalf("monitor snapshot: %v %s", err, data)
	}
	return row
}

// The model consumes observations rather than the intended outcome of each request.
func TestMonitoringModel(t *testing.T) {
	out := os.Getenv("NRC_MONITOR_TRACE")
	if out == "" {
		t.Skip("requires the monitoring model runner")
	}
	for n := 1; n <= 4; n++ {
		t.Run(fmt.Sprint(n), func(t *testing.T) {
			dir := t.TempDir()
			path := filepath.Join(dir, "data", "sharded-00000000000000000001", fmt.Sprintf("shard_%03d", xxhash.Sum64String("monitor-model")%256), "workspace.sqlite3")
			server := startServerInWorkDirWithEnv(t, dir, map[string]string{"NRC_THREAD_COUNT": "1"})
			defer func() { server.stop(t) }()
			dial := func(user string) *websocket.Conn {
				c, _, err := websocket.DefaultDialer.Dial(wsURLForWorkspace("monitor-model"), mustAuthHeader(t, user))
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { c.Close() })
				mustSetReadDeadline(t, c, 15*time.Second)
				mustExpectServerReady(t, c)
				return c
			}
			evaluator, operator := dial("checker"), dial("operator")
			events := [][]int{{0, n}}
			var storage [][]int
			claims := make(map[uint64]int)
			record := func(row ...int) {
				events = append(events, row)
				snapshot := monitorStorage(t, path)
				// The model counts FIFO settlements. Database IDs can have gaps.
				if id := uint64(snapshot[9]); id != 0 {
					ordinal, ok := claims[id]
					if !ok {
						t.Fatalf("receipt for unclaimed delivery %d", id)
					}
					snapshot[9] = ordinal
				}
				storage = append(storage, snapshot)
			}
			bit := func(b bool) int {
				if b {
					return 1
				}
				return 0
			}
			number := func(s string) uint64 {
				x, err := strconv.ParseUint(s, 10, 64)
				if err != nil {
					t.Fatal(err)
				}
				return x
			}
			var cid uint32
			wire := func(b []byte, err error) []byte {
				if err != nil {
					t.Fatal(err)
				}
				return b
			}
			exchange := func(c *websocket.Conn, b []byte, want uint16, rejection string) []byte {
				t.Helper()
				mustSetReadDeadline(t, c, 15*time.Second)
				if err := c.WriteMessage(websocket.BinaryMessage, b); err != nil {
					t.Fatal(err)
				}
				for i := 0; i < 32; i++ {
					msg := mustReadProtocolMessage(t, c)
					if msg.Opcode == p.S_ErrorResponse {
						e, err := p.DecodeErrorResponse(msg.Data)
						if err != nil || rejection == "" || e.CorrelationID != cid || e.OriginOpcode != uint16(b[0])<<8|uint16(b[1]) || e.ErrorMessage != rejection {
							t.Fatalf("request %d: %+v %v", cid, e, err)
						}
						return nil
					}
					if msg.Opcode == want {
						return msg.Data
					}
					if msg.Opcode >= p.S_MonitorRunApplied && msg.Opcode <= p.S_MonitorStatusPage {
						t.Fatalf("unexpected response %d", msg.Opcode)
					}
				}
				t.Fatalf("missing reply %d", want)
				return nil
			}
			config := `{"version":1,"name":"Disk","evaluator":"checker","enabled":true,"interval_ns":60000000000,"timeout_ns":1000000000,"failures":2,"recoveries":1,"missing":2,"webhooks":["ops"]}`
			if err := sendProtocolMessage(evaluator, p.C_CreateAsset, p.EncodeCreateAssetWithCorrelation(0, p.AssetTypeMonitor, 0, 0, config, `{"kind":"http"}`, 100)); err != nil {
				t.Fatal(err)
			}
			created, err := p.DecodeAssetCreated(mustReadUntilOpcode(t, evaluator, p.S_AssetCreated, 16))
			if err != nil || created.CorrelationID != 100 || created.Asset.AssetType != p.AssetTypeMonitor {
				t.Fatalf("create: %+v %v", created, err)
			}
			id, rev := created.Asset.AssetID, created.Asset.UpdatedAt
			storage = append(storage, monitorStorage(t, path))
			var instance, first uint64
			var acknowledged int64
			checkAck := func(by, at string, expected bool) {
				t.Helper()
				if expected && acknowledged > 0 {
					if by != "operator" || at != strconv.FormatInt(acknowledged, 10) {
						t.Fatalf("wrong acknowledgment: %q at %q", by, at)
					}
				} else if by != "" || at != "" {
					t.Fatalf("unexpected acknowledgment: %q at %q", by, at)
				}
			}
			status := func() uint64 {
				cid++
				b := wire(p.EncodeQueryMonitorStatus(p.MonitorStatusQuery{CorrelationID: cid, MonitorID: id, Limit: 2, IncludeRetired: true}))
				page, err := p.DecodeMonitorStatusPage(exchange(operator, b, p.S_MonitorStatusPage, ""))
				if err != nil || page.CorrelationID != cid || page.HasMore || len(page.Rows) != 1 || number(page.MonitorID) != id || number(page.ConfigRevision) != uint64(rev) {
					t.Fatalf("status: %+v %v", page, err)
				}
				r := page.Rows[0]
				if instance == 0 {
					instance = number(r.ID)
				}
				if instance == 0 || number(r.ID) != instance || r.Identity != "disk" || number(r.MonitorID) != id || r.Paused {
					t.Fatalf("instance: %+v", r)
				}
				record(2, int(number(r.Sequence)), int(r.Observation), int(r.Failures), int(r.Missing), bit(r.IncidentOpen), bit(r.Retired))
				current := number(r.IncidentID)
				checkAck(r.AcknowledgedBy, r.AcknowledgedAt, current == first)
				if r.AssignedTo != "" || r.IncidentOpen && current == 0 || !r.IncidentOpen && current != first {
					t.Fatalf("unexpected incident projection: %+v", r)
				}
				return current
			}
			run := func(seq uint64, observation int, revision int64) {
				cid++
				r := p.ApplyMonitorRun{MonitorID: id, Revision: revision, Sequence: seq, CorrelationID: cid, Failed: observation == 4}
				if observation < 3 {
					r.Observations = []p.MonitorObservation{{Identity: "disk", Condition: uint8(observation), Value: float64(observation)}}
				} else if observation == 5 { // Same condition, different measurement.
					r.Observations = []p.MonitorObservation{{Identity: "disk", Condition: 1, Value: 42}}
				}
				data := exchange(evaluator, wire(p.EncodeApplyMonitorRun(r)), p.S_MonitorRunApplied, "Monitor run rejected: check evaluator, revision, sequence, instance limits and queue capacity")
				outcome := 0
				if data != nil {
					a, err := p.DecodeMonitorRunApplied(data)
					if err != nil || a.MonitorID != id || a.CorrelationID != cid || a.Sequence != seq {
						t.Fatalf("run: %+v %v", a, err)
					}
					outcome = 1 + bit(a.Replayed)
				}
				record(1, int(seq), observation, bit(revision == rev), outcome)
			}
			type incident struct {
				Status   string
				Episode  string
				Monitor  string `json:"monitor_id"`
				Instance string `json:"instance_id"`
				Ack      string `json:"acknowledged_by"`
				At       string `json:"acknowledged_at"`
			}
			read := func(assetID uint64) int64 {
				mustSetReadDeadline(t, operator, 15*time.Second)
				if err := sendProtocolMessage(operator, p.C_GetAsset, p.EncodeGetAsset(0, assetID)); err != nil {
					t.Fatal(err)
				}
				a, err := p.DecodeAssetFull(mustReadUntilOpcode(t, operator, p.S_AssetFull, 16))
				var v incident
				if err != nil || a.AssetID != assetID || a.AssetType != p.AssetTypeIncident || a.Payload != "disk" || json.Unmarshal([]byte(a.Preview), &v) != nil || number(v.Monitor) != id || number(v.Instance) != instance || v.Ack != "" && v.Ack != "operator" {
					t.Fatalf("incident: %+v %v", a, err)
				}
				checkAck(v.Ack, v.At, assetID == first)
				record(3, int(number(v.Episode)), map[string]int{"firing": 1, "recovered": 2, "removed": 3}[v.Status], bit(v.Ack != ""))
				return a.UpdatedAt
			}
			for i, obs := range []int{1, 3, 4, 1, 1} {
				run(uint64(i+1), obs, rev)
				if i < 4 {
					status()
				}
			}
			first = status()
			initial := read(first)
			var until uint64
			delivery := func(action uint8, key uint64, gen int64) p.MonitorDeliveryResult {
				if until != 0 && uint64(time.Now().UnixNano()) >= until {
					t.Fatal("lease expired during live-lease scenario")
				}
				cid++
				b := wire(p.EncodeMonitorDelivery(p.MonitorDelivery{MonitorID: id, CorrelationID: cid, Route: "ops", Stream: 1, Action: action, ID: key, Generation: gen}))
				data := exchange(evaluator, b, p.S_MonitorDelivery, "Monitor delivery rejected: check evaluator, stream, event and lease")
				if data == nil {
					record(6, int(action), 9, 0, 0)
					return p.MonitorDeliveryResult{}
				}
				d, err := p.DecodeMonitorDeliveryResult(data)
				if err != nil || d.CorrelationID != cid {
					t.Fatalf("delivery: %+v %v", d, err)
				}
				event := 0
				if d.State == 2 {
					if deliveryID := number(d.ID); claims[deliveryID] == 0 {
						claims[deliveryID] = len(claims) + 1
					}
					var payload struct {
						ID       string `json:"incident_id"`
						Incident incident
						Identity []byte
					}
					if json.Unmarshal([]byte(d.Payload), &payload) != nil || number(payload.ID) != first || number(payload.Incident.Monitor) != id || number(payload.Incident.Instance) != instance || payload.Incident.Episode != "1" || d.Attempts != 1 || number(d.LeaseUntil) == 0 {
						t.Fatalf("event: %+v", d)
					}
					until = number(d.LeaseUntil)
					event = map[string]int{"firing": 1, "recovered": 2}[payload.Incident.Status]
					if event == 0 || string(payload.Identity) != "disk" || until <= uint64(time.Now().UnixNano()) {
						t.Fatalf("invalid webhook snapshot: %+v", d)
					}
					checkAck(payload.Incident.Ack, payload.Incident.At, event == 2)
					if payload.Incident.Ack == "operator" {
						event += 2
					} else if payload.Incident.Ack != "" {
						t.Fatal(d.Payload)
					}
				}
				if d.State == 4 {
					if number(d.ID) != key || number(d.Generation) != uint64(gen) {
						t.Fatal("wrong settlement")
					}
					until = 0
				}
				record(6, int(action), int(d.State), int(number(d.Generation)), event)
				return d
			}
			lease := delivery(1, 0, 0)
			var cuts [][]int
			restart := func() {
				death := monitorDeath(t, server)
				stopped := monitorStorage(t, monitorCrashCopy(t, path))
				if stopped[9] != 0 {
					stopped[9] = claims[uint64(stopped[9])]
				}
				server = startServerInWorkDirWithEnv(t, dir, map[string]string{"NRC_THREAD_COUNT": "2"})
				evaluator, operator = dial("checker"), dial("operator")
				cuts = append(cuts, append(append(death, server.cmd.Process.Pid, len(events)), stopped...))
				record(7)
			}
			restart()
			run(5, 0, rev)
			run(5, 5, rev)
			run(5, 1, rev)
			if status() != first {
				t.Fatal("replaced incident")
			}
			if again := delivery(1, 0, 0); again.ID != lease.ID || again.LeaseUntil != lease.LeaseUntil || again.Payload != lease.Payload {
				t.Fatal("lease changed across restart")
			}
			ack := func(actor *websocket.Conn) {
				cid++
				b := wire(p.EncodeActOnIncident(p.ActOnIncident{CorrelationID: cid, IncidentID: first, Revision: initial, Action: p.AcknowledgeIncident}))
				data := exchange(actor, b, p.S_IncidentActionApplied, "Incident action rejected: check incident ID and revision")
				outcome := 0
				if data != nil {
					a, err := p.DecodeIncidentActionApplied(data)
					if err != nil || a.CorrelationID != cid || a.IncidentID != first || a.Revision <= initial || a.Replayed && a.Revision != acknowledged {
						t.Fatalf("ack: %+v %v", a, err)
					}
					acknowledged = a.Revision
					outcome = 1 + bit(a.Replayed)
				}
				record(4, outcome, bit(actor == operator))
			}
			original := rev
			retire := func() {
				cid++
				b := wire(p.EncodeControlMonitorInstance(p.ControlMonitorInstance{CorrelationID: cid, MonitorID: id, Revision: original, InstanceID: instance, Action: p.RetireMonitorInstance}))
				a, err := p.DecodeMonitorInstanceControlled(exchange(operator, b, p.S_MonitorInstanceControlled, ""))
				if err != nil || a.CorrelationID != cid || a.MonitorID != id || a.InstanceID != instance || a.Revision <= original || a.Replayed && a.Revision != rev {
					t.Fatalf("retire: %+v %v", a, err)
				}
				rev = a.Revision
				record(5, bit(a.Replayed))
			}
			key := number(lease.ID)
			settle := func() {
				delivery(2, key, 2) // Wrong generation must leave the lease intact.
				delivery(2, key, 1)
			}
			if n%2 == 1 {
				ack(operator)
				ack(evaluator)
				ack(operator)
			} else {
				settle()
			}
			if n <= 2 {
				run(6, 0, rev)
			} else {
				retire()
				run(6, 0, original)
			}
			ack(operator)
			closed := read(first)
			status()
			if n%2 == 1 {
				settle()
			}
			restart()
			delivery(3, key, 1)
			delivery(2, key, 1)
			if read(first) != closed {
				t.Fatal("closed incident changed across restart")
			}
			status()
			if n <= 2 {
				next := delivery(1, 0, 0)
				if number(next.ID) <= key {
					t.Fatal("delivery order")
				}
				delivery(2, number(next.ID), 1)
			}
			delivery(1, 0, 0)
			if n > 2 {
				run(6, 1, rev)
				status()
				run(7, 1, rev)
				second := status()
				if second == first {
					t.Fatal("incident reused")
				}
				opened := read(second)
				retire()
				if status() != second || read(second) != opened || read(first) != closed {
					t.Fatal("retirement replay changed incident identity or revision")
				}
			}
			monitorSave(t, out, fmt.Sprintf("monitor%d", n), cuts)
			data, err := json.Marshal(events)
			if err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(out, fmt.Sprintf("monitor%d.json", n)), data, 0600); err != nil {
				t.Fatal(err)
			}
			data, err = json.Marshal(storage)
			if err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(out, fmt.Sprintf("outbox%d.json", n)), data, 0600); err != nil {
				t.Fatal(err)
			}
		})
	}
}
