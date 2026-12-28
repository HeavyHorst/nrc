package e2e

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"syscall"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	p "github.com/heavyhorst/nrc/protocol-go"
)

// The runner instruments the two executor lanes in a disposable checkout.
func TestSystemModel(t *testing.T) {
	if os.Getenv("NRC_SYSTEM_MODEL") == "" {
		t.Skip("requires run_system_model.py")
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
			wait := func(name string) {
				t.Helper()
				for until := time.Now().Add(12 * time.Second); time.Now().Before(until); time.Sleep(5 * time.Millisecond) {
					if _, err := os.Stat(filepath.Join(dir, name)); err == nil {
						return
					}
				}
				t.Fatalf("missing marker %s", name)
			}
			events := [][]int{{0, scenario}}
			record := func(row ...int) { events = append(events, row) }
			// Retrieve each marker once, before reading its completion. Different
			// lanes' retrieval order says nothing about their COMMIT order.
			sample := func(tag int, label string, shard, cid int) {
				t.Helper()
				for until := time.Now().Add(12 * time.Second); time.Now().Before(until); time.Sleep(time.Millisecond) {
					var found []int
					for _, row := range maintenanceReadings(t, dir, label)[label] {
						if len(row) != 6 {
							t.Fatal("malformed executor sample")
						}
						if row[0] == shard && row[1] == cid {
							if found != nil {
								t.Fatal("duplicate executor sample")
							}
							found = row
						}
					}
					if found != nil {
						record(append([]int{tag}, found...)...)
						name := fmt.Sprintf("%s-%d-%d-%d-%d-%d-%d", label, shard, cid, found[2], found[3], found[4], found[5])
						check(os.Remove(filepath.Join(dir, name)))
						return
					}
				}
				t.Fatalf("missing %s sample for %d:%d", label, shard, cid)
			}
			origin := time.Now()
			now := func() int { return int(time.Since(origin)) }
			var calls [][]int
			type lane struct {
				shard, cut              int
				ws                      string
				primary, peer, observer *websocket.Conn
				replaced                bool
				tasks                   map[int]p.Task
				rows                    map[int]string
				pending                 [4][]int
				snapshots               int
			}
			lanes := []*lane{{shard: 40}, {shard: 21}}
			for i, l := range lanes {
				l.ws = mustFindE2EWorkspaceForLogicalShard(t, "system", uint64(l.shard))
				l.tasks = map[int]p.Task{}
				l.rows = map[int]string{}
				if scenario == 2 || scenario == 3+i {
					l.cut = 1
				}
				check(os.WriteFile(filepath.Join(dir, fmt.Sprintf("hold-%d-%d", l.shard, l.cut)), nil, 0600))
			}
			env := map[string]string{"NRC_THREAD_COUNT": "2"}
			server := startServerInWorkDirWithEnv(t, dir, env)
			defer func() {
				if t.Failed() {
					server.killAndWait(t)
				} else {
					server.stop(t)
				}
			}()
			dial := func(l *lane, user string) *websocket.Conn {
				c, err := dialNamedFaultCampaignClient(serverPort, l.ws, user)
				check(err)
				t.Cleanup(func() { c.Close() })
				return c
			}
			connect := func(l *lane) {
				l.primary = dial(l, "writer")
				l.peer = dial(l, "peer")
				l.observer = dial(l, "watch")
				stats := requestStatsResponse(t, l.primary, time.Now().UnixNano())
				record(1, l.shard, int(stats.TotalThreads), int(stats.ThreadID))
				check(subscribeFaultCampaignClient(l.observer))
			}
			title := func(l *lane, k int) string { return fmt.Sprintf("system-%d-%d", l.shard, k) }
			writer := func(l *lane, k int) *websocket.Conn {
				if k == 3 {
					return l.peer
				}
				return l.primary
			}
			send := func(l *lane, k, round int) {
				b, err := p.EncodeTaskCreateWithOperationID(0, title(l, k), "concurrent multi-client fault mutation", 1, "", nil, uint32(10*round+k), [16]byte{1, 15: byte(k)})
				check(err)
				if round == 0 && k > 1 {
					l.pending[k] = []int{10*l.shard + k, now(), 0, l.shard, k, 0}
					calls = append(calls, l.pending[k])
				}
				check(sendFaultCampaignMessage(writer(l, k), p.C_CreateTask, b))
				record(2, l.shard, 10*round+k)
			}
			remember := func(l *lane, task p.Task) int {
				for k := 1; k <= 3; k++ {
					if task.Title == title(l, k) {
						user := "writer"
						if k == 3 {
							user = "peer"
						}
						check(validateMultiClientFaultCampaignCreation(task, user, task.Title))
						if prev, ok := l.tasks[k]; ok && !reflect.DeepEqual(prev, task) {
							t.Fatalf("changed task: %+v != %+v", prev, task)
						}
						l.tasks[k] = task
						return k
					}
				}
				t.Fatalf("unexpected task in %s: %+v", l.ws, task)
				return 0
			}
			ack := func(l *lane, k int) {
				c := writer(l, k)
				mustSetReadDeadline(t, c, 10*time.Second)
				m, err := readFaultCampaignMessage(c)
				stop := now()
				check(err)
				if m.Opcode != p.S_TaskCreated {
					t.Fatalf("expected ACK, got %d", m.Opcode)
				}
				a, err := p.DecodeTaskCreated(m.Data)
				check(err)
				if call := l.pending[k]; call != nil && call[2] == 0 {
					call[2], call[5] = stop, int(a.CorrelationID)
				}
				record(3, l.shard, int(a.CorrelationID), remember(l, *a.Task))
			}
			// Record every creation before the pong, including unexpected replay broadcasts.
			fence := func(l *lane) {
				for _, c := range []*websocket.Conn{l.primary, l.peer, l.observer} {
					stamp := time.Now().UnixNano()
					check(sendFaultCampaignMessage(c, p.C_Ping, p.EncodePing(stamp)))
					mustSetReadDeadline(t, c, 10*time.Second)
					for {
						m, err := readFaultCampaignMessage(c)
						check(err)
						if m.Opcode == p.S_Pong {
							pong, err := p.DecodePongResponse(m.Data)
							check(err)
							if pong.Timestamp != stamp {
								t.Fatal("wrong fence")
							}
							break
						}
						tag := 4
						if l.replaced && c == l.primary {
							tag = 14
						} else if c != l.observer {
							t.Fatalf("unexpected writer frame %d", m.Opcode)
						}
						if m.Opcode != p.S_TaskCreated {
							t.Fatalf("unexpected frame %d", m.Opcode)
						}
						a, err := p.DecodeTaskCreated(m.Data)
						check(err)
						record(tag, l.shard, int(a.CorrelationID), remember(l, *a.Task))
					}
				}
				record(5, l.shard)
			}
			snapshot := func(l *lane, list bool) {
				path := filepath.Join(dir, "data", "sharded-00000000000000000001", fmt.Sprintf("shard_%03d", l.shard), "workspace.sqlite3")
				start := now()
				rows := systemRows(t, path, l.ws)
				l.snapshots++
				if l.snapshots == 2 || l.snapshots == 3 {
					calls = append(calls, []int{l.shard, start, now(), l.shard, 0, len(rows)})
				}
				for i, row := range rows {
					k := i + 1
					if row.Title != title(l, k) || row.Key != k || l.rows[k] != "" && l.rows[k] != row.Body {
						t.Fatalf("changed durable row: %+v", row)
					}
					l.rows[k] = row.Body
				}
				record(6, l.shard, len(rows))
				if list {
					cid := uint32(100 + len(events))
					check(sendFaultCampaignMessage(l.observer, p.C_GetTasks, p.EncodeGetTasksWithCorrelation(0, cid)))
					mustSetReadDeadline(t, l.observer, 10*time.Second)
					m, err := readFaultCampaignMessage(l.observer)
					check(err)
					if m.Opcode != p.S_TaskListResponse {
						t.Fatalf("unexpected subscriber frame %d", m.Opcode)
					}
					page, err := p.DecodeTaskListResponse(m.Data)
					check(err)
					if !page.Success || page.ConvID != 0 || page.CorrelationID != cid {
						t.Fatalf("wrong task page: %+v", page)
					}
					var tasks []p.Task
					for _, task := range page.Tasks {
						remember(l, *task)
						tasks = append(tasks, *task)
					}
					var expected []p.Task
					for k := 1; k <= len(rows); k++ {
						expected = append(expected, l.tasks[k])
					}
					check(checkFaultCampaignModel(tasks, expected))
					record(7, l.shard, len(tasks))
				}
				for i, row := range rows {
					if task, ok := l.tasks[i+1]; ok && (task.ID != row.ID || task.CreatedAt != row.Created || int(task.OrderIndex) != row.Position) {
						t.Fatalf("SQLite mismatch: %+v %+v", row, task)
					}
				}
			}
			for _, l := range lanes {
				connect(l)
				send(l, 1, 0)
			}
			for _, l := range lanes {
				sample(15, "durable", l.shard, 1)
				ack(l, 1)
				fence(l)
				snapshot(l, true)
			}
			for _, l := range lanes {
				send(l, 2, 0)
			}
			for _, l := range lanes {
				wait(fmt.Sprintf("gate-%d-%d", l.shard, l.cut))
				sample(8, []string{"held", "durable"}[l.cut], l.shard, 2)
			}
			for _, l := range lanes {
				send(l, 3, 0)
			}
			for _, l := range lanes {
				wait(fmt.Sprintf("queued-%d", l.shard))
				record(9, l.shard)
				fence(l)
				snapshot(l, false)
			}
			if scenario == 2 {
				for _, l := range lanes {
					check(l.primary.Close())
					wait(fmt.Sprintf("gone-%d", l.shard))
					l.primary = dial(l, "writer")
					check(subscribeFaultCampaignClient(l.primary))
					l.replaced = true
					record(10, l.shard)
				}
			}
			crash := scenario >= 3
			if crash {
				server.killAndWait(t)
				// Bound unresolved calls at process exit, never at the retry ACK.
				stop := now()
				for _, l := range lanes {
					l.pending[2][2], l.pending[3][2] = stop, stop
				}
				if server.cmd.ProcessState.Sys().(syscall.WaitStatus).Signal() != syscall.SIGKILL {
					t.Fatal("expected killed process")
				}
			}
			for _, l := range lanes {
				check(os.Remove(filepath.Join(dir, fmt.Sprintf("hold-%d-%d", l.shard, l.cut))))
			}
			if crash {
				env["NRC_THREAD_COUNT"] = "3"
				server = startServerInWorkDirWithEnv(t, dir, env)
				probe := dial(lanes[0], "restart")
				stats := requestStatsResponse(t, probe, time.Now().UnixNano())
				check(probe.Close())
				record(11, int(stats.TotalThreads))
				for _, l := range lanes {
					connect(l)
					snapshot(l, true)
				}
			} else {
				record(12)
				for _, l := range lanes {
					if l.cut == 0 {
						sample(15, "durable", l.shard, 2)
					}
					sample(15, "durable", l.shard, 3)
					if scenario == 1 {
						ack(l, 2)
					} else {
						wait(fmt.Sprintf("stale-%d", l.shard))
						l.pending[2][2] = now()
						record(13, l.shard)
					}
					ack(l, 3)
					fence(l)
					snapshot(l, true)
				}
			}
			for round := 1; round <= 2; round++ {
				for k := 2; k <= 3; k++ {
					for _, l := range lanes {
						send(l, k, round)
					}
					for _, l := range lanes {
						sample(15, "durable", l.shard, 10*round+k)
						ack(l, k)
					}
				}
				for _, l := range lanes {
					fence(l)
					snapshot(l, true)
				}
			}
			for label, rows := range maintenanceReadings(t, dir, "held", "durable") {
				if len(rows) != 0 {
					t.Fatalf("unused %s samples: %v", label, rows)
				}
			}
			writeOperationTrace(t, fmt.Sprintf("system%d", scenario), events)
			writeOperationTrace(t, fmt.Sprintf("system%d-calls", scenario), calls)
		})
	}
}

type systemRow struct {
	Key, Position int
	ID            uint64
	Created       int64
	Title, Body   string
}

func systemRows(t *testing.T, path, workspace string) []systemRow {
	t.Helper()
	out, err := exec.Command("python3", "-c", `
import json,sqlite3,struct,sys
db=sqlite3.connect('file:'+sys.argv[1]+'?mode=ro',uri=True)
db.execute('BEGIN')
rows=[]
for task in db.execute('SELECT * FROM tasks ORDER BY title'):
    ws,tid,title=task[:3]
    h,=db.execute('SELECT * FROM history WHERE workspace=? AND entity_id=?',(ws,tid))
    r,=db.execute('SELECT * FROM operation_receipts WHERE workspace=? AND substr(result,1,8)=?',(ws,tid))
    if ws!=sys.argv[2].encode() or r[2][:15]!=bytes([1])+bytes(14) or r[4]!=int(sys.argv[3]): raise ValueError((task,r))
    actor=b'peer' if r[2][-1]==3 else b'writer'
    receipt=tid+struct.pack('>QHH',task[10],len(rows),len(actor))+actor
    if task[5]!=len(rows) or task[9]!=actor or r[1]!=b'u:'+actor or r[5]!=receipt: raise ValueError((task,r))
    event=json.loads(h[4])
    expected=dict(id=str(int.from_bytes(h[1],'big')),entityId=str(int.from_bytes(tid,'big')),entityType='task',
                  entityLabel=title.decode(),action='created',actorId=actor.decode(),actorName=actor.decode(),timestamp=str(task[10]))
    if h[2]!=1 or any(event[k]!=v for k,v in expected.items()): raise ValueError((h,event,expected))
    rows.append(dict(Key=r[2][-1],ID=int.from_bytes(tid,'big'),Title=title.decode(),Position=task[5],Created=task[10],Body=repr((task,h,r))))
for table in ('history','operation_receipts'):
    if db.execute('SELECT count(*) FROM '+table).fetchone()!=(len(rows),): raise ValueError(table)
print(json.dumps(rows))`, path, workspace, fmt.Sprint(p.C_CreateTask)).CombinedOutput()
	if err != nil {
		t.Fatalf("SQLite snapshot: %v %s", err, out)
	}
	var rows []systemRow
	if err = json.Unmarshal(out, &rows); err != nil {
		t.Fatal(err)
	}
	return rows
}
