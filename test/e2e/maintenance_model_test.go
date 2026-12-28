package e2e

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	p "github.com/heavyhorst/nrc/protocol-go"
)

// Preserve the actual worker/executor markers separately from the projected
// scenario events. The first field is the local sequence or request ID.
func maintenanceReadings(t *testing.T, dir string, prefixes ...string) map[string][][]int {
	t.Helper()
	readings := make(map[string][][]int)
	for _, prefix := range prefixes {
		paths, err := filepath.Glob(filepath.Join(dir, prefix+"-*"))
		if err != nil {
			t.Fatal(err)
		}
		rows := make([][]int, 0, len(paths))
		for _, path := range paths {
			var row []int
			for _, field := range strings.Split(filepath.Base(path), "-")[1:] {
				n, err := strconv.Atoi(field)
				if err != nil {
					t.Fatal(err)
				}
				row = append(row, n)
			}
			rows = append(rows, row)
		}
		slices.SortFunc(rows, slices.Compare[[]int])
		readings[prefix] = rows
	}
	return readings
}

func checkMaintenancePages(t *testing.T, dir string, count int) {
	t.Helper()
	for _, prefix := range []string{"page-", "budget-"} {
		paths, err := filepath.Glob(filepath.Join(dir, prefix+"*"))
		if err != nil || len(paths) != count {
			t.Fatalf("expected %d %s markers, got %v: %v", count, prefix, paths, err)
		}
	}
}

func seedMaintenance(t *testing.T, shard uint64, count int) {
	ws := mustFindE2EWorkspaceForLogicalShard(t, "aging", shard)
	c, err := dialNamedFaultCampaignClient(serverPort, ws, "checker")
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	mustSetReadDeadline(t, c, 15*time.Second)
	const config = `{"version":1,"name":"Disk","evaluator":"checker","enabled":true,"interval_ns":60000000000,"timeout_ns":1000000000,"failures":2,"recoveries":1,"missing":2}`
	if err := sendProtocolMessage(c, p.C_CreateAsset, p.EncodeCreateAssetWithCorrelation(0, p.AssetTypeMonitor, 0, 0, config, `{"kind":"http"}`, 100)); err != nil {
		t.Fatal(err)
	}
	created, err := p.DecodeAssetCreated(mustReadUntilOpcode(t, c, p.S_AssetCreated, 16))
	if err != nil || created.CorrelationID != 100 || created.Asset.AssetID != 1 {
		t.Fatalf("monitor: %+v %v", created, err)
	}
	run := p.ApplyMonitorRun{CorrelationID: 101, MonitorID: 1, Revision: created.Asset.UpdatedAt, Sequence: 1}
	for i := 0; i < count; i++ {
		run.Observations = append(run.Observations, p.MonitorObservation{Identity: fmt.Sprintf("disk-%04d", i), Condition: 1, Value: 42})
	}
	wire, err := p.EncodeApplyMonitorRun(run)
	if err != nil {
		t.Fatal(err)
	}
	if err = c.WriteMessage(websocket.BinaryMessage, wire); err != nil {
		t.Fatal(err)
	}
	ack, err := p.DecodeMonitorRunApplied(mustReadUntilOpcode(t, c, p.S_MonitorRunApplied, 16))
	if err != nil || ack.MonitorID != 1 || ack.CorrelationID != 101 || ack.Sequence != 1 || ack.Replayed {
		t.Fatalf("run: %+v %v", ack, err)
	}
}

func TestMaintenanceModel(t *testing.T) {
	if os.Getenv("NRC_MAINT_MODEL") != "1" {
		t.Skip("requires maintenance instrumentation")
	}
	for scenario := 1; scenario <= 4; scenario++ {
		t.Run(fmt.Sprint(scenario), func(t *testing.T) {
			dir := t.TempDir()
			check := func(err error) {
				t.Helper()
				if err != nil {
					t.Fatal(err)
				}
			}
			file := func(name string) string { return filepath.Join(dir, name) }
			mark := func(name string) { check(os.WriteFile(file(name), nil, 0600)) }
			remove := func(name string) { check(os.Remove(file(name))) }
			wait := func(pattern string) string {
				t.Helper()
				for until := time.Now().Add(12 * time.Second); time.Now().Before(until); time.Sleep(time.Millisecond) {
					paths, err := filepath.Glob(file(pattern))
					check(err)
					if len(paths) == 1 {
						return filepath.Base(paths[0])
					}
					if len(paths) > 1 {
						t.Fatalf("multiple markers: %v", paths)
					}
				}
				t.Fatalf("missing %s", pattern)
				return ""
			}
			events := [][]int{{0, scenario}}
			var killed []int
			record := func(row ...int) { events = append(events, row) }
			origin := time.Now()
			now := func() int { return int(time.Since(origin).Nanoseconds()) }
			var windows [][]int
			var started [3]int
			measuring := false
			env := map[string]string{"NRC_THREAD_COUNT": "1"}
			server := startServerInWorkDirWithEnv(t, dir, env)
			defer func() {
				if t.Failed() {
					server.killAndWait(t)
					t.Log(server.logs.String())
				} else {
					server.stop(t)
				}
			}()
			var durable string
			snapshot := func(shard, size int, writers ...string) {
				path := file(fmt.Sprintf("data/sharded-00000000000000000001/shard_%03d/workspace.sqlite3", shard))
				args := []string{"../model_check/maintenance/snapshot.py", path, fmt.Sprint(size), fmt.Sprint(p.S_TransactionResult)}
				begin := now()
				out, err := exec.Command("python3", append(args, writers...)...).CombinedOutput()
				end := now()
				if err != nil {
					t.Fatalf("snapshot %v: %s", err, out)
				}
				var row struct {
					Stale, Graphs int
					Rows          string
				}
				check(json.Unmarshal(out, &row))
				if durable != "" && durable != row.Rows {
					t.Fatal("committed graph changed after restart or replay")
				}
				durable = row.Rows
				record(1, shard, row.Stale, row.Graphs)
				if measuring {
					windows = append(windows, []int{4, begin, end, row.Stale, row.Graphs})
				}
			}
			pages := func(count int) {
				for n := 1; n <= count; n++ {
					var seq, shard, in, limit, out, through, tick, budget int
					_, err := fmt.Sscanf(wait(fmt.Sprintf("page-%d-*", n)), "page-%d-%d-%d-%d-%d-%d", &seq, &shard, &in, &limit, &out, &through)
					check(err)
					if measuring && n == 1 {
						windows = append(windows, []int{3, started[2], now(), out, through})
					}
					_, err = fmt.Sscanf(wait(fmt.Sprintf("budget-%d-*", n)), "budget-%d-%d-%d", &seq, &tick, &budget)
					check(err)
					record(2, shard, in, limit, out, through, tick, budget)
					if n == count {
						wait(fmt.Sprintf("idle-%d-%d", n, tick))
					}
				}
				remove("active")
				checkMaintenancePages(t, dir, count)
			}
			if scenario == 4 {
				mark("rotate")
				sizes := []int{321, 257, 193}
				for i, size := range sizes {
					seedMaintenance(t, uint64(i), size)
					snapshot(i, size)
				}
				mark("active")
				pages(15)
				for i, size := range sizes {
					snapshot(i, size)
				}
			} else {
				seedMaintenance(t, 0, 65)
				names := []string{mustFindE2EWorkspaceForLogicalShard(t, "left", 0), mustFindE2EWorkspaceForLogicalShard(t, "right", 0)}
				var writers [2]*websocket.Conn
				connect := func() {
					for i, name := range names {
						c, err := dialNamedFaultCampaignClient(serverPort, name, "writer")
						check(err)
						t.Cleanup(func() { c.Close() })
						writers[i] = c
					}
				}
				send := func(i, base int) {
					started[i] = now()
					sendOperation(t, writers[i], p.C_ApplyTransaction, sharedBatch(t, names[i], uint32(base+i+1), false), byte(7+2*i))
				}
				ack := func(i int) {
					mustSetReadDeadline(t, writers[i], 10*time.Second)
					m, err := readFaultCampaignMessage(writers[i])
					end := now()
					check(err)
					if m.Opcode != p.S_TransactionResult {
						t.Fatalf("unexpected opcode %d", m.Opcode)
					}
					a, err := p.DecodeTransactionResult(m.Data)
					check(err)
					rank := uint64(i + 1)
					want := []p.TransactionOperationResult{{Type: 1, EntityID: 2*rank - 1}, {Type: 1, EntityID: 2 * rank}, {Type: 3, EntityID: rank + 1}, {Type: 5, EntityID: rank}}
					if a.Status != 0 || a.FailedOperation != 65535 || !slices.Equal(a.Results, want) {
						t.Fatalf("bad result: %+v", a)
					}
					record(3, i, int(a.CorrelationID), int(a.Results[3].EntityID))
					if measuring {
						windows = append(windows, []int{i + 1, started[i], end, int(a.CorrelationID), int(a.Results[3].EntityID)})
					}
				}
				connect()
				snapshot(0, 65, names...)
				for _, f := range []string{"mixed", "collect", "before", "after"} {
					mark(f)
				}
				measuring = scenario == 1
				send(0, 100)
				wait("writer-101")
				record(4, 0)
				started[2] = now()
				mark("active")
				wait("admitted")
				record(4, 1)
				send(1, 100)
				wait("writer-102")
				record(4, 2)
				remove("collect")
				wait("at-before")
				record(5, 0)
				snapshot(0, 65, names...)
				if scenario != 2 {
					begin := now()
					remove("before")
					wait("at-after")
					if measuring {
						windows = append(windows, []int{5, begin, now(), 3})
					}
					record(5, 1)
					snapshot(0, 65, names...)
				}
				if matches, err := filepath.Glob(file("page-*")); err != nil || len(matches) != 0 {
					t.Fatal("early callback")
				}
				remove("mixed")
				if scenario == 1 {
					remove("after")
					ack(0)
					ack(1)
					pages(2)
					writeOperationTrace(t, "mixed-calls", windows)
					measuring = false
				} else {
					server.killAndWait(t)
					if server.cmd.ProcessState.Sys().(syscall.WaitStatus).Signal() != syscall.SIGKILL {
						t.Fatal("missing SIGKILL")
					}
					killed = []int{server.cmd.Process.Pid, int(server.cmd.ProcessState.Sys().(syscall.WaitStatus).Signal())}
					for _, c := range writers {
						mustSetReadDeadline(t, c, 2*time.Second)
						if _, data, err := c.ReadMessage(); err == nil {
							t.Fatalf("frame before release: %x", data)
						}
					}
					record(6)
					remove("active")
					if scenario == 2 {
						remove("before")
					}
					remove("after")
					server = startServerInWorkDirWithEnv(t, dir, env)
					connect()
					snapshot(0, 65, names...)
					mark("active")
					if scenario == 2 {
						pages(2)
					} else {
						pages(1)
					}
				}
				snapshot(0, 65, names...)
				// Preserve allocation order if the original commit never happened.
				for i := range writers {
					send(i, 100)
					ack(i)
				}
				snapshot(0, 65, names...)
				for i := range writers {
					send(i, 200)
					ack(i)
				}
				snapshot(0, 65, names...)
			}
			writeOperationTrace(t, fmt.Sprintf("maintenance%d", scenario), events)
			sites := maintenanceReadings(t, dir, "queued", "durable", "published", "reset", "scanned")
			if killed != nil {
				sites["kill"] = [][]int{append(killed, server.cmd.Process.Pid)}
			}
			writeOperationTrace(t, fmt.Sprintf("maintenance%d-sites", scenario), sites)
		})
	}
}
