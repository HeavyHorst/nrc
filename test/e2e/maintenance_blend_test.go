package e2e

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	p "github.com/heavyhorst/nrc/protocol-go"
)

// Exhaust writer bytes before slots, then fill the remaining slots with
// small writes. The oldest writer returns only a small credit for the timer.
func TestMaintenanceBlend(t *testing.T) {
	if os.Getenv("NRC_MAINT_MODEL") != "1" {
		t.Skip("requires maintenance instrumentation")
	}
	const slots, large, refused = 48, 30, 10
	dir := t.TempDir()
	check := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	file := func(name string) string { return filepath.Join(dir, name) }
	mark := func(name string) { check(os.WriteFile(file(name), nil, 0600)) }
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
	ws := mustFindE2EWorkspaceForLogicalShard(t, "blend-hot", 0)
	var writers [slots]*websocket.Conn
	for i := range writers {
		c, err := dialNamedFaultCampaignClient(serverPort, ws, fmt.Sprintf("writer%d", i))
		check(err)
		defer c.Close()
		writers[i] = c
	}
	extra, err := dialNamedFaultCampaignClient(serverPort, ws, "extra")
	check(err)
	defer extra.Close()
	reader, err := dialNamedFaultCampaignClient(serverPort, mustFindE2EWorkspaceForLogicalShard(t, "blend-empty", 0), "reader")
	check(err)
	defer reader.Close()
	stats := requestStatsResponse(t, writers[0], time.Now().UnixNano())
	if stats.TotalThreads != 1 || stats.ThreadID != 0 {
		t.Fatalf("unexpected owner: %+v", stats)
	}
	read := func(c *websocket.Conn, opcode uint16) []byte {
		t.Helper()
		mustSetReadDeadline(t, c, 10*time.Second)
		m, err := readFaultCampaignMessage(c)
		check(err)
		if m.Opcode != opcode {
			t.Fatalf("got opcode %d, want %d", m.Opcode, opcode)
		}
		return m.Data
	}
	transaction := func(n int) []byte {
		var ops [large]p.TransactionOperation
		for i := range ops {
			body, err := p.EncodeTransactionTaskCreate(p.TransactionTaskCreate{
				Title: fmt.Sprintf("batch-%d-%d", n, i), Description: strings.Repeat("x", 4000),
				BlockedBy: p.Existing(p.TransactionEntityTask, 0),
			})
			check(err)
			ops[i] = p.TransactionOperation{Type: p.TransactionOpTaskCreate, Body: body}
		}
		body, err := p.EncodeApplyTransaction(uint32(n), ops[:])
		check(err)
		return body
	}
	// Keep the exact envelope, correlation, operation key and connection for retry.
	retry, err := p.EncodeOperation(p.C_ApplyTransaction, transaction(refused), [16]byte{1, 15: refused})
	check(err)
	var events [][]int
	var receipts [][]int
	record := func(row ...int) { events = append(events, row) }
	mark("ledger")
	mark("blend")
	mark("blend-hold")
	mark("blend-second")
	charged := 0
	for i, c := range writers {
		n := i + 1
		if n == refused {
			check(sendProtocolMessage(extra, p.C_Operation, retry))
			e, err := p.DecodeErrorResponse(read(extra, p.S_ErrorResponse))
			check(err)
			if e.OriginOpcode != p.C_ApplyTransaction || e.CorrelationID != refused || e.ErrorMessage != "db_worker_overloaded" {
				t.Fatalf("wrong transaction refusal: %+v", e)
			}
			wait("blend-bytes")
			record(2)
		}
		if n >= 2 && n < refused {
			sendOperation(t, c, p.C_ApplyTransaction, transaction(n), byte(n))
		} else {
			body, err := p.EncodeTaskCreateWithOperationID(0, fmt.Sprintf("blend-%d", n), "concurrent multi-client fault mutation", 1, "", nil, uint32(n), [16]byte{14: byte(n), 15: 201})
			check(err)
			check(sendFaultCampaignMessage(c, p.C_CreateTask, body))
		}
		prefix := fmt.Sprintf("blend-in-%d-", n)
		used, err := strconv.Atoi(strings.TrimPrefix(wait(prefix+"*"), prefix))
		check(err)
		if used <= charged {
			t.Fatalf("writer %d: charge did not increase: %d -> %d", n, charged, used)
		}
		charged = used
		record(1, n, used)
	}
	mark("active")
	wait("blend-full")
	record(3)
	check(sendFaultCampaignMessage(reader, p.C_GetTasks, p.EncodeGetTasksWithCorrelation(0, 101)))
	page, err := p.DecodeTaskListResponse(read(reader, p.S_TaskListResponse))
	check(err)
	if !page.Success || page.CorrelationID != 101 || page.ConvID != 0 || len(page.Tasks) != 0 || page.ErrorMessage != "" {
		t.Fatalf("wrong read under pressure: %+v", page)
	}
	record(4)
	wait("blend-still-full")
	record(11)
	audit := func(count int) {
		t.Helper()
		path := file("data/sharded-00000000000000000001/shard_000/workspace.sqlite3")
		out, err := exec.Command("python3", "-c", blendSnapshot, path, ws, fmt.Sprint(count), fmt.Sprint(p.C_CreateTask), fmt.Sprint(p.C_ApplyTransaction), fmt.Sprint(p.S_TransactionResult)).CombinedOutput()
		if err != nil {
			t.Fatalf("blend snapshot after %d writes: %v %s", count, err, out)
		}
	}
	audit(0)
	check(os.Remove(file("blend-hold")))
	nextID := uint64(1)
	ackTransaction := func(c *websocket.Conn, n int) {
		t.Helper()
		a, err := p.DecodeTransactionResult(read(c, p.S_TransactionResult))
		check(err)
		if int(a.CorrelationID) != n || a.Status != p.TransactionStatusCommitted || a.FailedOperation != p.TransactionFailedNone || len(a.Results) != large {
			t.Fatalf("wrong transaction ACK for %d: %+v", n, a)
		}
		receipts = append(receipts, []int{int(a.CorrelationID), int(a.Results[0].EntityID), len(a.Results)})
		for i, result := range a.Results {
			if result.Type != p.TransactionOpTaskCreate || result.EntityID != nextID {
				t.Fatalf("transaction %d operation %d: expected task %d, got %+v", n, i, nextID, result)
			}
			nextID++
		}
	}
	// Transaction creates use order zero. Only standalone creates append
	// after the current maximum, independently of the task ID sequence.
	order := 0
	for _, group := range [][3]int{{1, 32, 0}, {33, 17, 17}} {
		first, count, position := group[0], group[1], group[2]
		wait(fmt.Sprintf("blend-group-%d-%d-%d", first, count, position))
		record(6, first, count, position)
		for n := first; n < first+count; n++ {
			wait(fmt.Sprintf("blend-release-%d", n))
			if n == slots+1 {
				wait("page-1-0-0-0-0-0")
				wait("budget-1-1-7")
				wait("idle-1-1")
				wait("blend-drained")
				checkMaintenancePages(t, dir, 1)
				record(8)
				continue
			}
			c := writers[n-1]
			if n >= 2 && n < refused {
				ackTransaction(c, n)
			} else {
				a, err := p.DecodeTaskCreated(read(c, p.S_TaskCreated))
				check(err)
				if int(a.CorrelationID) != n || a.Task == nil || a.Task.ID != nextID || int(a.Task.OrderIndex) != order {
					t.Fatalf("wrong ACK for writer %d: %+v", n, a)
				}
				check(validateMultiClientFaultCampaignCreation(*a.Task, fmt.Sprintf("writer%d", n-1), fmt.Sprintf("blend-%d", n)))
				receipts = append(receipts, []int{int(a.CorrelationID), int(a.Task.ID), 1})
				nextID++
				order++
			}
			record(7, n)
			if n == 1 {
				wait("blend-retry")
				record(5)
			}
		}
	}
	audit(slots)
	check(os.Remove(file("blend")))
	check(sendProtocolMessage(extra, p.C_Operation, retry))
	ackTransaction(extra, refused)
	record(9)
	audit(slots + 1)
	checkMaintenancePages(t, dir, 1)
	record(10)
	sites := maintenanceReadings(t, dir, "ledgerrow", "dispatch", "batch", "published", "page")
	sites["acks"] = receipts
	sites["read"] = [][]int{{int(page.CorrelationID), len(page.Tasks)}}
	writeOperationTrace(t, "blend-sites", sites)
	writeOperationTrace(t, "blend", events)
}

// Check the committed rows independently of the ACKs, including the absence
// of the refused operation before retry and every ID in its saved result.
const blendSnapshot = `
from pathlib import Path
import sqlite3, struct, sys

path, name, *args = sys.argv[1:]
count, create, apply, reply = map(int, args)
ws = name.encode()
db = sqlite3.connect(Path(path).as_uri() + '?mode=ro', uri=True)
db.execute('BEGIN')
def expect(actual, expected):
    if actual != expected:
        raise ValueError((actual, expected))
def key(n):
    return n.to_bytes(8, 'big')
state = (3, 0) if count else (1, 1)
expect(db.execute('SELECT id,freshness,failures,recoveries,sequence,has_value,incident_open FROM monitor_instances').fetchall(),
       [(key(1), *state, 0, key(1), 1, 0)])
for table, size in [('assets', 1), ('edges', 0), ('task_attachments', 0), ('operation_receipts', count)]:
    expect(db.execute('SELECT count(*) FROM '+table).fetchone(), (size,))
tasks = db.execute('SELECT * FROM tasks ORDER BY id')
receipts = db.execute('SELECT workspace,principal,operation_id,opcode,result FROM operation_receipts').fetchall()
expected = []
tid, order = 1, 0
for rank in range(1, count+1):
    n = 10 if rank == 49 else rank
    user = b'extra' if rank == 49 else f'writer{n-1}'.encode()
    batch = 2 <= rank <= 9 or rank == 49
    if batch:
        op = bytes([1])+bytes(14)+bytes([n])
        result = struct.pack('>HBBIHH', reply, 1, 0, n, 65535, 30)
    else:
        op = bytes(14)+bytes([n, 201])
    for i in range(30 if batch else 1):
        row = next(tasks)
        stamp = row[10]
        if stamp <= 0:
            raise ValueError(stamp)
        if batch:
            title, desc = f'batch-{n}-{i}'.encode(), b'x'*4000
            result += struct.pack('>BBQ', 1, 0, tid)
        else:
            title, desc = f'blend-{n}'.encode(), b'concurrent multi-client fault mutation'
            result = struct.pack('>QQHH', tid, stamp, order, len(user))+user
        expect(row, (ws, key(tid), title, desc, 0, 0 if batch else order, b'', 0 if batch else 1,
                     0, user, stamp, stamp, b'', 0, key(0), 0, b'', b''))
        tid += 1
    expected.append((ws, b'u:'+user, op, apply if batch else create, result))
    if not batch:
        order += 1
expect(tasks.fetchone(), None)
expect(sorted(receipts), sorted(expected))
expect(db.execute('SELECT id,entity_kind,entity_id FROM history WHERE workspace=? ORDER BY id', (ws,)).fetchall(),
       [(key(i), 1, key(i)) for i in range(1, tid)])
expect(db.execute('SELECT high_water FROM history_sequences WHERE workspace=?', (ws,)).fetchall(),
       [(key(tid-1),)] if count else [])
`
