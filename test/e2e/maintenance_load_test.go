package e2e

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	p "github.com/heavyhorst/nrc/protocol-go"
)

// Disarm the timer at capacity. Only the first returned credit can admit
// maintenance at rank 49 before clients refill the port.
func TestMaintenanceLoad(t *testing.T) {
	if os.Getenv("NRC_MAINT_MODEL") != "1" {
		t.Skip("requires maintenance instrumentation")
	}
	const slots, batch, timer, total = 48, 32, 49, 112
	dir := t.TempDir()
	check := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	mark := func(file string) { check(os.WriteFile(filepath.Join(dir, file), nil, 0600)) }
	wait := func(format string, args ...any) {
		t.Helper()
		file := filepath.Join(dir, fmt.Sprintf(format, args...))
		for until := time.Now().Add(10 * time.Second); time.Now().Before(until); time.Sleep(time.Millisecond) {
			if _, err := os.Stat(file); err == nil {
				return
			}
		}
		t.Fatalf("missing %s", file)
	}
	server := startServerInWorkDirWithEnv(t, dir, map[string]string{"NRC_THREAD_COUNT": "1"})
	defer func() {
		if t.Failed() {
			server.killAndWait(t)
			t.Log(server.logs.String())
		} else {
			server.stop(t)
		}
	}()
	seedMaintenance(t, 0, 1)
	ws := mustFindE2EWorkspaceForLogicalShard(t, "pressure-hot", 0)
	audit := func(total, stale int) []int {
		t.Helper()
		path := filepath.Join(dir, "data/sharded-00000000000000000001/shard_000/workspace.sqlite3")
		out, err := exec.Command("python3", "../model_check/maintenance/snapshot.py", path, "1", fmt.Sprint(p.C_CreateTask), ws, fmt.Sprint(total), fmt.Sprint(stale)).CombinedOutput()
		if err != nil {
			t.Fatalf("pressure snapshot: %v %s", err, out)
		}
		var row []int
		check(json.Unmarshal(out, &row))
		return row
	}
	var clients [slots]*websocket.Conn
	for i := range clients {
		c, err := dialNamedFaultCampaignClient(serverPort, ws, fmt.Sprintf("writer%d", i))
		check(err)
		defer c.Close()
		clients[i] = c
	}
	stats := requestStatsResponse(t, clients[0], time.Now().UnixNano())
	if stats.TotalThreads != 1 || stats.ThreadID != 0 {
		t.Fatalf("unexpected owner: %+v", stats)
	}
	mark("ledger")
	mark("pressure")
	for first := 1; first <= total; first += batch {
		mark(fmt.Sprintf("hold-%d", first))
	}
	var events [][]int
	record := func(row ...int) { events = append(events, row) }
	admitted, acks := 0, 0
	for first := 1; first <= total; first += batch {
		for admitted < min(total, first-1+slots) {
			admitted++
			n := admitted
			used := n - first + 1
			body, err := p.EncodeTaskCreateWithOperationID(0, fmt.Sprintf("pressure-%d", n), "concurrent multi-client fault mutation", 1, "", nil, uint32(n), [16]byte{14: byte(n), 15: 201})
			check(err)
			check(sendFaultCampaignMessage(clients[(n-1)%slots], p.C_CreateTask, body))
			wait("writer-%d-%d", n, used)
			record(1, n, used)
		}
		if admitted < timer {
			mark("active")
			wait("full-%d-%d", admitted, slots)
			audit(acks, 0)
			record(2, admitted, slots)
		}
		check(os.Remove(filepath.Join(dir, fmt.Sprintf("hold-%d", first))))
		count := min(batch, admitted-first+1)
		position := 0
		if first <= timer && timer < first+count {
			position = timer - first + 1
		}
		wait("group-%d-%d-%d", first, count, position)
		record(4, first, count, position)
		for n := first; n < first+count; n++ {
			if n == timer {
				wait("page-1-0-0-0-0-0")
				wait("idle-1-1")
				checkMaintenancePages(t, dir, 1)
				audit(first+count-2, 1)
				record(6, n, admitted-n)
				continue
			}
			i := (n - 1) % slots
			mustSetReadDeadline(t, clients[i], 10*time.Second)
			m, err := readFaultCampaignMessage(clients[i])
			check(err)
			if m.Opcode != p.S_TaskCreated {
				t.Fatalf("unexpected opcode %d for writer %d", m.Opcode, n)
			}
			a, err := p.DecodeTaskCreated(m.Data)
			check(err)
			if int(a.CorrelationID) != n || a.Task == nil || a.Task.ID != uint64(acks+1) || int(a.Task.OrderIndex) != acks {
				t.Fatalf("wrong ACK for %d: %+v", n, a)
			}
			check(validateMultiClientFaultCampaignCreation(*a.Task, fmt.Sprintf("writer%d", i), fmt.Sprintf("pressure-%d", n)))
			record(5, n, int(a.Task.OrderIndex))
			acks++
			if n == 1 {
				wait("released-1-47")
				wait("timer-%d", slots)
				wait("released-2")
				admitted++
				record(3, admitted, slots)
			}
		}
	}
	wait("drained-%d", total)
	sites := maintenanceReadings(t, dir, "credit", "group", "drained", "ledgerrow", "batch", "page", "published")
	sites["snapshot"] = [][]int{audit(acks, 1)}
	writeOperationTrace(t, "pressure-sites", sites)
	record(7, acks, 0)
	writeOperationTrace(t, "pressure", events)
}
