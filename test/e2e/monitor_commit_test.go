package e2e

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"github.com/cespare/xxhash/v2"
	"github.com/gorilla/websocket"
	p "github.com/heavyhorst/nrc/protocol-go"
)

func TestMonitorCommit(t *testing.T) {
	out := os.Getenv("NRC_MONITOR_TRACE")
	if out == "" {
		t.Skip("requires the monitoring model runner")
	}
	lib := buildCommitFault(t)
	for i, phase := range []string{"before", "after"} {
		t.Run(phase, func(t *testing.T) {
			const workspace = "monitor-commit"
			dir := t.TempDir()
			path := filepath.Join(dir, "data", "sharded-00000000000000000001", fmt.Sprintf("shard_%03d", xxhash.Sum64String(workspace)%256), "workspace.sqlite3")
			arm, reached := filepath.Join(dir, "arm"), filepath.Join(dir, "reached")
			// The existing capture gate tests count(assets)=2 inside the transaction.
			// Only this run can add the second asset (the firing incident).
			server := startServerInWorkDirWithEnv(t, dir, map[string]string{
				"NRC_THREAD_COUNT": "1", "LD_PRELOAD": lib, "NRC_TEST_COMMIT_KIND": "capture",
				"NRC_TEST_COMMIT_DB": path, "NRC_TEST_COMMIT_ARM": arm, "NRC_TEST_COMMIT_REACHED": reached,
			})
			t.Cleanup(func() { server.killAndWait(t) })
			connect := func() *websocket.Conn {
				t.Helper()
				c, _, err := websocket.DefaultDialer.Dial(wsURLForWorkspace(workspace), mustAuthHeader(t, "checker"))
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { c.Close() })
				mustSetReadDeadline(t, c, 15*time.Second)
				mustExpectServerReady(t, c)
				return c
			}
			c := connect()
			const config = `{"version":1,"name":"Disk","evaluator":"checker","enabled":true,"interval_ns":60000000000,"timeout_ns":1000000000,"failures":1,"recoveries":1,"missing":2,"webhooks":["ops"]}`
			if err := sendProtocolMessage(c, p.C_CreateAsset, p.EncodeCreateAssetWithCorrelation(0, p.AssetTypeMonitor, 0, 0, config, `{"kind":"http"}`, 100)); err != nil {
				t.Fatal(err)
			}
			created, err := p.DecodeAssetCreated(mustReadUntilOpcode(t, c, p.S_AssetCreated, 16))
			if err != nil || created.CorrelationID != 100 || created.Asset.AssetType != p.AssetTypeMonitor {
				t.Fatalf("create monitor: %+v %v", created, err)
			}
			run := p.ApplyMonitorRun{CorrelationID: 101, MonitorID: created.Asset.AssetID, Revision: created.Asset.UpdatedAt, Sequence: 1,
				Observations: []p.MonitorObservation{{Identity: "disk", Condition: 1, Value: 42}}}
			wire, err := p.EncodeApplyMonitorRun(run)
			if err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(arm, []byte(phase), 0600); err != nil {
				t.Fatal(err)
			}
			if err := c.WriteMessage(websocket.BinaryMessage, wire); err != nil {
				t.Fatal(err)
			}
			waitForCommitBoundary(t, reached, phase)
			server.killAndWait(t)
			for {
				msg, err := readFaultCampaignMessage(c)
				if websocket.IsCloseError(err, websocket.CloseAbnormalClosure) {
					break
				}
				if err != nil {
					t.Fatal(err)
				}
				if msg.Opcode == p.S_MonitorRunApplied || msg.Opcode == p.S_ErrorResponse || msg.Opcode == p.S_AssetCreated {
					t.Fatalf("premature response at %s COMMIT: %+v", phase, msg)
				}
			}
			server = startServerInWorkDirWithEnv(t, dir, map[string]string{"NRC_THREAD_COUNT": "1"})
			c = connect()
			// Read without leasing the webhook. Compare the full rows as well as
			// counts so a replay cannot silently replace IDs, timestamps or bytes.
			snapshot := func(want int) ([]int, string) {
				t.Helper()
				check := exec.Command("python3", "-I", "-c", `
import base64, json, sqlite3, sys
from pathlib import Path
path, workspace, receipt, kind = sys.argv[1:]
db = sqlite3.connect(Path(path).as_uri() + '?mode=ro', uri=True)
db.row_factory = sqlite3.Row
db.execute('BEGIN')
groups = [list(map(dict, db.execute('SELECT * FROM monitor_' + table)))
          for table in ('runs', 'instances', 'episodes')]
groups.append(list(map(dict, db.execute('SELECT * FROM assets WHERE asset_type=?', (int(kind),)))))
groups.extend(list(map(dict, db.execute('SELECT * FROM monitor_' + table)))
              for table in ('deliveries', 'snapshots'))
counts = list(map(len, groups))
def num(b): return int.from_bytes(b, 'big')
if all(counts):
    run, inst, episode, incident, delivery, page = [rows[0] for rows in groups]
    assert all(rows[0]['workspace'] == workspace.encode() for rows in groups)
    assert run['receipt'] == bytes.fromhex(receipt)
    assert run['monitor_id'] == inst['monitor_id'] == delivery['monitor_id'] == page['monitor_id'] == run['receipt'][:8]
    assert run['revision'] == num(run['receipt'][8:16])
    assert run['sequence'] == inst['sequence'] and num(run['sequence']) == 1
    assert run['evaluated_at'] == inst['evaluated_at'] == episode['opened_at'] == page['observed_at']
    assert inst['identity'] == incident['payload'] == b'disk' and inst['incident_open'] == 1
    assert inst['id'] == episode['instance_id'] and episode['incident_id'] == incident['id']
    assert inst['episode'] == episode['episode'] and num(inst['episode']) == 1 and not episode['closed_at']
    preview = json.loads(incident['preview'])
    assert preview['monitor_id'] == str(num(run['monitor_id'])) and preview['instance_id'] == str(num(inst['id']))
    assert preview['episode'] == '1' and preview['status'] == 'firing'
    assert delivery['route'] == b'ops' and not delivery['attempts'] and not delivery['dead']
    body = json.loads(delivery['body'])
    assert body['incident_id'] == str(num(incident['id'])) and body['incident'] == preview
    identity = body['identity']
    assert (base64.b64decode(identity) if isinstance(identity, str) else bytes(identity)) == b'disk'
print(json.dumps({'counts': counts, 'rows': repr(groups)}))
`, path, workspace, fmt.Sprintf("%x", wire[6:]), fmt.Sprint(p.AssetTypeIncident))
				data, err := check.CombinedOutput()
				var result struct {
					Counts []int
					Rows   string
				}
				if err != nil || json.Unmarshal(data, &result) != nil || !slices.Equal(result.Counts, []int{want, want, want, want, want, want}) {
					t.Fatalf("expected %d of each run effect: %v\n%s", want, err, data)
				}
				return result.Counts, result.Rows
			}
			before, original := snapshot(i)
			if err := c.WriteMessage(websocket.BinaryMessage, wire); err != nil {
				t.Fatal(err)
			}
			ack, err := p.DecodeMonitorRunApplied(mustReadUntilOpcode(t, c, p.S_MonitorRunApplied, 16))
			if err != nil || ack.CorrelationID != run.CorrelationID || ack.MonitorID != run.MonitorID || ack.Sequence != run.Sequence || ack.Replayed != (phase == "after") {
				t.Fatalf("retry: %+v %v", ack, err)
			}
			replayed := 0
			if ack.Replayed {
				replayed = 1
			}
			after, final := snapshot(1)
			if ack.Replayed && original != final {
				t.Fatalf("replay changed committed rows: %s -> %s", original, final)
			}
			events := [][]int{{0, i + 1}, append([]int{1}, before...), {2, int(ack.Sequence), replayed}, append([]int{3}, after...)}
			data, err := json.Marshal(events)
			if err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(out, fmt.Sprintf("commit%d.json", i+1)), data, 0600); err != nil {
				t.Fatal(err)
			}
		})
	}
}
