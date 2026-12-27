package e2e

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	p "github.com/heavyhorst/nrc/protocol-go"
)

func TestMonitorRace(t *testing.T) {
	out := os.Getenv("NRC_MONITOR_TRACE")
	if out == "" {
		t.Skip("requires the monitoring model runner")
	}
	for n := 1; n <= 4; n++ {
		t.Run(fmt.Sprint(n), func(t *testing.T) {
			dir := t.TempDir()
			env := map[string]string{"NRC_THREAD_COUNT": "2"}
			server := startServerInWorkDirWithEnv(t, dir, env)
			defer func() { server.stop(t) }()
			dial := func(user string) *websocket.Conn {
				c, _, err := websocket.DefaultDialer.Dial(wsURLForWorkspace("monitor-race"), mustAuthHeader(t, user))
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { c.Close() })
				mustSetReadDeadline(t, c, 15*time.Second)
				mustExpectServerReady(t, c)
				return c
			}
			a, b, op := dial("checker"), dial("checker"), dial("operator")
			rows := [][]int{{0, n}}
			record := func(row ...int) { rows = append(rows, row) }
			restart := func() {
				server.killAndWait(t)
				server = startServerInWorkDirWithEnv(t, dir, env)
				a, b, op = dial("checker"), dial("checker"), dial("operator")
				record(4)
			}
			const config = `{"version":1,"name":"Disk","evaluator":"checker","enabled":true,"interval_ns":60000000000,"timeout_ns":1000000000,"failures":%d,"recoveries":1,"missing":2}`
			const payload = `{"kind":"http"}`
			if err := sendProtocolMessage(op, p.C_CreateAsset, p.EncodeCreateAssetWithCorrelation(0, p.AssetTypeMonitor, 0, 0, fmt.Sprintf(config, 3), payload, 1)); err != nil {
				t.Fatal(err)
			}
			created, err := p.DecodeAssetCreated(mustReadUntilOpcode(t, op, p.S_AssetCreated, 16))
			if err != nil || created.CorrelationID != 1 || created.Asset.AssetType != p.AssetTypeMonitor {
				t.Fatalf("create: %+v %v", created, err)
			}
			id, original := created.Asset.AssetID, created.Asset.UpdatedAt
			wire := func(data []byte, err error) []byte {
				if err != nil {
					t.Fatal(err)
				}
				return data
			}
			run := func(cid uint32, seq uint64, rev int64, value int) []byte {
				return wire(p.EncodeApplyMonitorRun(p.ApplyMonitorRun{CorrelationID: cid, MonitorID: id, Sequence: seq, Revision: rev,
					Observations: []p.MonitorObservation{{Identity: "disk", Condition: 1, Value: float64(value)}},
				}))
			}
			// Start both writers together and join both before reading either reply.
			// Reply positions name the sockets, not the server's serialization order.
			epoch := time.Now()
			now := func() int { return int(time.Since(epoch)) }
			var starts [2]int
			var calls [][]int
			race := func(x *websocket.Conn, left []byte, y *websocket.Conn, right []byte) {
				start := make(chan struct{})
				results := make(chan error, 2)
				write := func(i int, c *websocket.Conn, data []byte) {
					<-start
					starts[i] = now()
					results <- c.WriteMessage(websocket.BinaryMessage, data)
				}
				go write(0, x, left)
				go write(1, y, right)
				close(start)
				if first, second := <-results, <-results; first != nil || second != nil {
					t.Fatalf("race writes: %v / %v", first, second)
				}
			}
			result := func(c *websocket.Conn, cid uint32, seq uint64) int {
				t.Helper()
				mustSetReadDeadline(t, c, 15*time.Second)
				for i := 0; i < 32; i++ {
					msg := mustReadProtocolMessage(t, c)
					switch msg.Opcode {
					case p.S_ErrorResponse:
						e, err := p.DecodeErrorResponse(msg.Data)
						if err != nil || e.CorrelationID != cid || e.OriginOpcode != p.C_ApplyMonitorRun || e.ErrorMessage != "Monitor run rejected: check evaluator, revision, sequence, instance limits and queue capacity" {
							t.Fatalf("run %d: %+v %v", cid, e, err)
						}
						return 0
					case p.S_MonitorRunApplied:
						r, err := p.DecodeMonitorRunApplied(msg.Data)
						if err != nil || r.CorrelationID != cid || r.MonitorID != id || r.Sequence != seq {
							t.Fatalf("run %d: %+v %v", cid, r, err)
						}
						if r.Replayed {
							return 2
						}
						return 1
					}
				}
				t.Fatalf("missing run reply %d", cid)
				return 0
			}
			var instance string
			status := func(cid uint32, rev int64) {
				mustSetReadDeadline(t, op, 15*time.Second)
				query := wire(p.EncodeQueryMonitorStatus(p.MonitorStatusQuery{CorrelationID: cid, MonitorID: id, Limit: 2, IncludeRetired: true}))
				if err := op.WriteMessage(websocket.BinaryMessage, query); err != nil {
					t.Fatal(err)
				}
				page, err := p.DecodeMonitorStatusPage(mustReadUntilOpcode(t, op, p.S_MonitorStatusPage, 32))
				if err != nil || page.CorrelationID != cid || page.HasMore || len(page.Rows) != 1 || page.MonitorID != strconv.FormatUint(id, 10) || page.ConfigRevision != strconv.FormatInt(rev, 10) {
					t.Fatalf("status: %+v %v", page, err)
				}
				r := page.Rows[0]
				if instance == "" {
					instance = r.ID
				}
				seq, err := strconv.Atoi(r.Sequence)
				if err != nil || instance == "" || instance == "0" || r.ID != instance || r.MonitorID != page.MonitorID || r.Revision != page.ConfigRevision || r.Identity != "disk" || r.Paused || r.Retired || r.Observation != 1 || r.Value == nil || *r.Value != float64(int(*r.Value)) || r.IncidentOpen != (r.IncidentID != "0") {
					t.Fatalf("instance: %+v", r)
				}
				open := 0
				if r.IncidentOpen {
					open = 1
				}
				record(2, seq, int(*r.Value), int(r.Failures), open)
			}

			// Only case 1 uses identical measurements. Retry both bodies with fresh IDs.
			race(a, run(2, 1, original, 1), b, run(3, 1, original, n))
			record(1, result(a, 2, 1), result(b, 3, 1))
			status(4, original)
			restart()
			race(a, run(5, 1, original, 1), b, run(6, 1, original, n))
			record(1, result(a, 5, 1), result(b, 6, 1))
			status(7, original)

			update := &p.Message{Opcode: p.C_UpdateAsset, Data: p.EncodeUpdateAssetWithCorrelation(0, id, fmt.Sprintf(config, 2), payload, 9)}
			candidate, edit := run(8, 2, original, 3), wire(update.Write())
			// Cases 3 and 4 pin the two orders independently of the socket scheduler.
			var outcome int
			if n <= 2 {
				race(a, candidate, op, edit)
				outcome = result(a, 8, 2)
			} else {
				if n == 3 {
					if err := a.WriteMessage(websocket.BinaryMessage, candidate); err != nil {
						t.Fatal(err)
					}
					outcome = result(a, 8, 2)
				}
				if err := op.WriteMessage(websocket.BinaryMessage, edit); err != nil {
					t.Fatal(err)
				}
			}
			updated, err := p.DecodeAssetUpdated(mustReadUntilOpcode(t, op, p.S_AssetUpdated, 32))
			if err != nil || updated.CorrelationID != 9 || updated.Asset.AssetID != id || updated.Asset.UpdatedAt <= original || updated.Asset.Preview != fmt.Sprintf(config, 2) {
				t.Fatalf("update: %+v %v", updated, err)
			}
			current := updated.Asset.UpdatedAt
			if n == 4 {
				if err := a.WriteMessage(websocket.BinaryMessage, candidate); err != nil {
					t.Fatal(err)
				}
				outcome = result(a, 8, 2)
			}
			record(3, outcome)
			restart()
			status(10, current)
			// Revision fences even exact retries. Sequence survives the edit.
			finish := func(c *websocket.Conn, owner, cid, seq, revision, value int) int {
				reply := result(c, uint32(cid), uint64(seq))
				calls = append(calls, []int{owner, starts[owner-1], now(), cid, seq, revision, value, reply})
				return reply
			}
			race(a, run(11, 2, original, 3), b, run(12, 2, current, 4))
			record(1, finish(a, 1, 11, 2, 1, 3), finish(b, 2, 12, 2, 2, 4))
			status(13, current)
			race(a, run(14, 3, current, 5), b, run(15, 3, current, 5))
			record(1, finish(a, 1, 14, 3, 2, 5), finish(b, 2, 15, 3, 2, 5))
			begin := now()
			status(16, current)
			if n >= 3 {
				calls = append(calls, append([]int{3, begin, now(), 16}, rows[len(rows)-1][1:]...))
				data, err := json.Marshal(calls)
				if err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(filepath.Join(out, fmt.Sprintf("incident%d.json", n)), data, 0600); err != nil {
					t.Fatal(err)
				}
			}
			data, err := json.Marshal(rows)
			if err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(out, fmt.Sprintf("race%d.json", n)), data, 0600); err != nil {
				t.Fatal(err)
			}
		})
	}
}
