package e2e

import (
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	p "github.com/heavyhorst/nrc/protocol-go"
)

// Keep 16 jobs pending across each refill. Each hot socket has at most one
// outstanding write, so this exercises the worker limit, not repeat admission.
func TestSharedLoad(t *testing.T) {
	if os.Getenv("NRC_SHARED_MODEL") == "" {
		t.Skip("requires shared-shard instrumentation")
	}
	const slots, batch, total = 48, 32, 112
	dir := t.TempDir()
	check := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	path := func(format string, args ...any) string {
		return filepath.Join(dir, fmt.Sprintf("load-"+format, args...))
	}
	wait := func(file string) {
		t.Helper()
		for until := time.Now().Add(10 * time.Second); time.Now().Before(until); time.Sleep(time.Millisecond) {
			if _, err := os.Stat(file); err == nil {
				return
			}
		}
		t.Fatalf("missing %s", file)
	}
	check(os.WriteFile(path("on"), nil, 0600))
	for first := 1; first <= total; first += batch {
		check(os.WriteFile(path("hold-%d", first), nil, 0600))
	}
	server := startServerInWorkDirWithEnv(t, dir, map[string]string{"NRC_THREAD_COUNT": "2"})
	defer func() {
		if t.Failed() {
			server.killAndWait(t)
		} else {
			server.stop(t)
		}
	}()
	var clients [slots + 2]*websocket.Conn
	var expected [3][]p.Task
	var events [][]int
	record := func(row ...int) { events = append(events, row) }
	for w, prefix := range []string{"load-hot", "load-b", "load-c"} {
		ws := mustFindE2EWorkspaceForLogicalShard(t, prefix, 40)
		for i := range clients {
			if max(0, i-slots+1) != w {
				continue
			}
			c, err := dialNamedFaultCampaignClient(serverPort, ws, fmt.Sprintf("writer%d", i))
			check(err)
			defer c.Close()
			clients[i] = c
		}
		stats := requestStatsResponse(t, clients[(slots-1)+w], time.Now().UnixNano())
		if stats.TotalThreads != 2 || stats.ThreadID != 0 {
			t.Fatalf("unexpected owner: %+v", stats)
		}
	}
	// Ordinals 57 and 73 retry the two refused operations amid new hot
	// traffic. They land on opposite sides of the second group boundary.
	client := func(n int) int {
		switch n {
		case 57:
			return slots
		case 73:
			return slots + 1
		}
		return (n - 1) % slots
	}
	send := func(n, cid int) {
		body, err := p.EncodeTaskCreateWithOperationID(0, fmt.Sprintf("load-%d", n), "concurrent multi-client fault mutation", 1, "", nil, uint32(cid), [16]byte{14: byte(n), 15: 200})
		check(err)
		check(sendFaultCampaignMessage(clients[client(n)], p.C_CreateTask, body))
	}
	read := func(c *websocket.Conn, op uint16) []byte {
		t.Helper()
		mustSetReadDeadline(t, c, 10*time.Second)
		m, err := readFaultCampaignMessage(c)
		check(err)
		if m.Opcode != op {
			t.Fatalf("got opcode %d, want %d", m.Opcode, op)
		}
		return m.Data
	}
	admitted := 0
	for first := 1; first <= total; first += batch {
		for admitted < min(total, first-1+slots) {
			admitted++
			n := admitted
			send(n, 1000+n)
			used := n - first + 1
			wait(path("admit-%d-%d", n, used))
			record(1, n, max(0, client(n)-slots+1), used)
		}
		if first == 1 {
			for i, n := range []int{57, 73} {
				send(n, 2000+n)
				response, err := p.DecodeTaskListResponse(read(clients[client(n)], p.S_TaskListResponse))
				// The decoder returns the populated response and an error for a server refusal.
				if err == nil || response == nil || response.Success || response.ConvID != 0 || len(response.Tasks) != 0 || int(response.CorrelationID) != 2000+n || response.ErrorMessage != "db_worker_overloaded" {
					t.Fatalf("wrong refusal: %+v (%v)", response, err)
				}
				wait(path("full-%d-%d", n, slots))
				record(2, n, i+1, slots)
			}
		}
		check(os.Remove(path("hold-%d", first)))
		count := min(batch, admitted-first+1)
		wait(path("group-%d-%d", first, count))
		record(3, first, count)
		for n := first; n < first+count; n++ {
			index := client(n)
			w := max(0, index-slots+1)
			a, err := p.DecodeTaskCreated(read(clients[index], p.S_TaskCreated))
			check(err)
			if int(a.CorrelationID) != 1000+n || a.Task == nil || a.Task.ID != uint64(n) || int(a.Task.OrderIndex) != len(expected[w]) {
				t.Fatalf("wrong ACK for %d: %+v", n, a)
			}
			check(validateMultiClientFaultCampaignCreation(*a.Task, fmt.Sprintf("writer%d", index), fmt.Sprintf("load-%d", n)))
			expected[w] = append(expected[w], *a.Task)
			record(4, n, w, int(a.Task.OrderIndex))
		}
	}
	wait(path("released-%d-0", total))
	record(5, 0)
	check(os.Remove(path("on")))
	for i, n := range []int{57, 73} {
		send(n, 4000+n)
		a, err := p.DecodeTaskCreated(read(clients[client(n)], p.S_TaskCreated))
		check(err)
		if int(a.CorrelationID) != 4000+n || a.Task == nil {
			t.Fatalf("wrong replay for %d: %+v", n, a)
		}
		check(checkFaultCampaignModel([]p.Task{*a.Task}, expected[i+1]))
		record(8, i+1, int(a.Task.ID))
	}
	for w, want := range expected {
		c := clients[slots-1+w]
		cid := uint32(3000 + w)
		check(sendFaultCampaignMessage(c, p.C_GetTasks, p.EncodeGetTasksWithCorrelation(0, cid)))
		page, err := p.DecodeTaskListResponse(read(c, p.S_TaskListResponse))
		check(err)
		if !page.Success || page.CorrelationID != cid || page.ConvID != 0 {
			t.Fatalf("invalid page: %+v", page)
		}
		var got []p.Task
		for _, task := range page.Tasks {
			got = append(got, *task)
		}
		check(checkFaultCampaignModel(got, want))
		record(6, w, len(got))
	}
	for _, c := range clients {
		stamp := time.Now().UnixNano()
		check(sendFaultCampaignMessage(c, p.C_Ping, p.EncodePing(stamp)))
		pong, err := p.DecodePongResponse(read(c, p.S_Pong))
		check(err)
		if pong.Timestamp != stamp {
			t.Fatal("wrong load fence")
		}
	}
	record(7, len(clients))
	writeOperationTrace(t, "load", events)
	writeOperationTrace(t, "load-sites", maintenanceReadings(t, dir, "charged", "returned"))
}
