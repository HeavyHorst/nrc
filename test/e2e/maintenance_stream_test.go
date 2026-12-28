package e2e

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	p "github.com/heavyhorst/nrc/protocol-go"
)

const streamDependents = 340

func TestMaintenanceStream(t *testing.T) {
	if os.Getenv("NRC_MAINT_MODEL") != "1" {
		t.Skip("requires maintenance instrumentation")
	}
	for scenario := 1; scenario <= 3; scenario++ {
		t.Run(fmt.Sprint(scenario), func(t *testing.T) {
			runMaintenanceStream(t, scenario)
		})
	}
}

func runMaintenanceStream(t *testing.T, scenario int) {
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
	wait := func(name string) {
		t.Helper()
		for until := time.Now().Add(12 * time.Second); time.Now().Before(until); time.Sleep(time.Millisecond) {
			if _, err := os.Stat(file(name)); err == nil {
				return
			}
		}
		t.Fatalf("missing %s", name)
	}
	events := [][]int{{0, scenario}}
	record := func(row ...int) { events = append(events, row) }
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
	seedMaintenance(t, 0, 1)
	stream := mustFindE2EWorkspaceForLogicalShard(t, "stream", 0)
	small := mustFindE2EWorkspaceForLogicalShard(t, "small", 0)
	monitor := mustFindE2EWorkspaceForLogicalShard(t, "aging", 0)
	connect := func(ws, user string) *websocket.Conn {
		c, err := dialNamedFaultCampaignClient(serverPort, ws, user)
		check(err)
		t.Cleanup(func() { c.Close() })
		return c
	}
	writer := connect(stream, "streamer")
	sendTxn := func(cid uint32, ops []p.TransactionOperation) {
		body, err := p.EncodeApplyTransaction(cid, ops)
		check(err)
		check(sendProtocolMessage(writer, p.C_ApplyTransaction, body))
	}
	ackTxn := func(cid uint32, op uint8, first, count int) {
		t.Helper()
		mustSetReadDeadline(t, writer, 10*time.Second)
		a, err := p.DecodeTransactionResult(mustReadUntilOpcode(t, writer, p.S_TransactionResult, 1))
		check(err)
		if a.Status != p.TransactionStatusCommitted || a.FailedOperation != p.TransactionFailedNone || a.CorrelationID != cid || len(a.Results) != count {
			t.Fatalf("transaction %d: %+v", cid, a)
		}
		for i, result := range a.Results {
			if result.Type != op || result.EntityID != uint64(first+i) {
				t.Fatalf("transaction %d result %d: %+v", cid, i, result)
			}
		}
	}
	// Commit the blocker first so every dependent can reference its durable ID.
	description := strings.Repeat("x", 4000)
	for first := 1; first <= streamDependents+1; {
		count := min(20, streamDependents+2-first)
		blocker := uint64(1)
		if first == 1 {
			count, blocker = 1, 0
		}
		ops := make([]p.TransactionOperation, count)
		for i := range ops {
			body, err := p.EncodeTransactionTaskCreate(p.TransactionTaskCreate{
				Title: fmt.Sprintf("stream-%d", first+i), Description: description,
				BlockedBy: p.Existing(p.TransactionEntityTask, blocker),
			})
			check(err)
			ops[i] = p.TransactionOperation{Type: p.TransactionOpTaskCreate, Body: body}
		}
		sendTxn(uint32(first), ops)
		ackTxn(uint32(first), p.TransactionOpTaskCreate, first, count)
		first += count
	}
	writers := []*websocket.Conn{connect(small, "first"), connect(small, "second")}
	reader := connect(small, "reader")
	slow, _, err := slowReaderDialer(t).Dial(wsURLForWorkspace(stream), mustAuthHeader(t, "slow"))
	check(err)
	defer slow.Close()
	mustSetReadDeadline(t, slow, 5*time.Second)
	mustExpectServerReady(t, slow)
	mustSubscribeWorkspaceData(t, slow)
	// No reads from slow after the subscription barrier until the live drain.
	mark("ledger")
	mark("flow")
	mark("flow-hold")
	mark("flow-return")
	patch, err := p.EncodeTransactionTaskPatch(p.TransactionTaskPatch{
		Task: p.Existing(p.TransactionEntityTask, 1), Present: p.TransactionTaskPatchStatus, Status: p.TaskStatusDone,
	})
	check(err)
	sendTxn(500, []p.TransactionOperation{{Type: p.TransactionOpTaskPatch, Body: patch}})
	wait("flow-held")
	record(1)
	for i, c := range writers {
		n := i + 1
		check(sendProtocolMessage(c, p.C_CreateTask, p.EncodeTaskCreateWithCorrelation(0, fmt.Sprintf("small-%d", n), "", 1, uint32(n))))
		wait(fmt.Sprintf("flow-write-%d", n))
		record(2 * n)
		if n == 1 {
			mark("active")
			wait("flow-page")
			record(3)
		}
	}
	mustSetReadDeadline(t, reader, 5*time.Second)
	check(sendProtocolMessage(reader, p.C_GetTasks, p.EncodeGetTasksWithCorrelation(0, 501)))
	list, err := p.DecodeTaskListResponse(mustReadUntilOpcode(t, reader, p.S_TaskListResponse, 1))
	check(err)
	if !list.Success || list.ConvID != 0 || list.ErrorMessage != "" || list.CorrelationID != 501 || len(list.Tasks) != 0 {
		t.Fatalf("read while held: %+v", list)
	}
	wait("flow-queued")
	var delivered, killed, snapshots [][]int
	oldPID := server.cmd.Process.Pid
	record(5)
	record(6, scenario)
	page := func() {
		wait("page-1-0-0-0-0-0")
		wait("budget-1-1-7")
		wait("idle-1-1")
		checkMaintenancePages(t, dir, 1)
	}
	if scenario == 3 {
		server.killAndWait(t)
		if server.cmd.ProcessState.Sys().(syscall.WaitStatus).Signal() != syscall.SIGKILL {
			t.Fatal("missing SIGKILL")
		}
		killed = append(killed, []int{oldPID, int(server.cmd.ProcessState.Sys().(syscall.WaitStatus).Signal())})
		checkMaintenancePages(t, dir, 0)
		remove("flow-hold")
		remove("flow-return")
	} else {
		if scenario == 2 {
			check(server.cmd.Process.Signal(syscall.SIGINT))
			wait("flow-stopping")
		}
		remove("flow-hold")
		wait("flow-final")
		record(7)
		wait("flow-start")
		record(13)
		wait("flow-group")
		record(8)
		wait("flow-drained")
		page()
		record(12)
		if scenario == 2 {
			check(server.waitForShutdown())
		} else {
			ackTxn(500, p.TransactionOpTaskPatch, 1, 1)
			for i, c := range writers {
				mustSetReadDeadline(t, c, 10*time.Second)
				a, err := p.DecodeTaskCreated(mustReadUntilOpcode(t, c, p.S_TaskCreated, 1))
				check(err)
				if a.CorrelationID != uint32(i+1) || a.Task == nil || a.Task.ID != uint64(streamDependents+2+i) || a.Task.Title != fmt.Sprintf("small-%d", i+1) {
					t.Fatalf("small write %d: %+v", i+1, a)
				}
				delivered = append(delivered, []int{int(a.CorrelationID), int(a.Task.ID)})
			}
			mustSetReadDeadline(t, slow, 30*time.Second)
			seen := make(map[uint64]bool)
			for len(seen) < streamDependents+1 {
				u, err := p.DecodeTaskUpdated(mustReadUntilOpcode(t, slow, p.S_TaskUpdated, 1))
				check(err)
				task := u.Task
				status := p.TaskStatusBacklog
				if task.ID == 1 {
					status = p.TaskStatusDone
				}
				if task.ID < 1 || task.ID > streamDependents+1 || seen[task.ID] || u.CorrelationID != 0 || task.BlockedBy != 0 || task.Status != status || task.Title != fmt.Sprintf("stream-%d", task.ID) || task.Description != description {
					t.Fatalf("bad update id=%d duplicate=%v status=%d blocker=%d correlation=%d", task.ID, seen[task.ID], task.Status, task.BlockedBy, u.CorrelationID)
				}
				seen[task.ID] = true
				delivered = append(delivered, []int{int(u.CorrelationID), int(task.ID)})
			}
			check(sendProtocolMessage(slow, p.C_Ping, p.EncodePing(502)))
			mustReadUntilOpcode(t, slow, p.S_Pong, 1)
			record(9)
			server.stop(t)
		}
	}
	remove("flow")
	remove("ledger")
	server = startServerInWorkDirWithEnv(t, dir, env)
	audit := func(writes, stale int) {
		t.Helper()
		path := file("data/sharded-00000000000000000001/shard_000/workspace.sqlite3")
		out, err := exec.Command("python3", "-c", streamAudit, path, stream, small, monitor, fmt.Sprint(streamDependents+1), fmt.Sprint(writes), fmt.Sprint(stale)).CombinedOutput()
		if err != nil {
			t.Fatalf("stream audit: %v %s", err, out)
		}
		var row []int
		check(json.Unmarshal(out, &row))
		snapshots = append(snapshots, row)
	}
	if scenario == 3 {
		audit(0, 0)
		record(10, 0, 0)
		mark("active")
		page()
		remove("active")
		audit(0, 1)
		record(11)
	} else {
		audit(2, 1)
		record(10, 2, 1)
	}
	sites := maintenanceReadings(t, dir, "ledgerrow", "chunk", "releasedchunk", "returned", "started", "batch", "empty", "stopping", "page", "published")
	sites["read"] = [][]int{{int(list.CorrelationID), len(list.Tasks)}}
	sites["restart"] = [][]int{{oldPID, server.cmd.Process.Pid}}
	sites["snapshot"] = snapshots
	if killed != nil {
		sites["kill"] = killed
	}
	if delivered != nil {
		sites["delivery"] = delivered
	}
	writeOperationTrace(t, fmt.Sprintf("flow%d-sites", scenario), sites)
	writeOperationTrace(t, fmt.Sprintf("flow%d", scenario), events)
}

const streamAudit = `
import json, sqlite3, sys
from pathlib import Path
path, stream, small, monitor = sys.argv[1:5]
total, writes, stale = map(int, sys.argv[5:])
db = sqlite3.connect(Path(path).as_uri()+'?mode=ro', uri=True)
db.execute('BEGIN')
def key(n): return n.to_bytes(8, 'big')
tasks = db.execute('SELECT workspace,id,title,description,status,blocked_by FROM tasks ORDER BY id').fetchall()
if len(tasks) != total+writes: raise ValueError(len(tasks))
for i, row in enumerate(tasks, 1):
    if i <= total:
        want = (stream.encode(), key(i), f'stream-{i}'.encode(), b'x'*4000, 3 if i == 1 else 0, key(0))
    else:
        want = (small.encode(), key(i), f'small-{i-total}'.encode(), b'', 0, key(0))
    if row != want: raise ValueError((i, row[:3], len(row[3]), row[4:]))
assets = db.execute('SELECT workspace,id FROM assets').fetchall()
if assets != [(monitor.encode(), key(1))]: raise ValueError(assets)
rows = db.execute('SELECT workspace,id,monitor_id,identity,sequence,freshness,failures,recoveries,has_value,incident_open FROM monitor_instances').fetchall()
state = (3, 0) if stale else (1, 1)
if rows != [(monitor.encode(), key(1), key(1), b'disk-0000', key(1), *state, 0, 1, 0)]: raise ValueError(rows)
print(json.dumps([sum(t[0] == small.encode() for t in tasks), sum(r[5] == 3 for r in rows)]))
`
