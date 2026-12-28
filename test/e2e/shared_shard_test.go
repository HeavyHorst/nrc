package e2e

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"syscall"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	p "github.com/heavyhorst/nrc/protocol-go"
)

// Each workspace uses the same actor and key. The second task, not the
// first, is the source of the edge so task and asset IDs differ.
func sharedBatch(t *testing.T, ws string, cid uint32, reject bool) []byte {
	encode := func(b []byte, err error) []byte {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
		return b
	}
	task := func(title string) []byte {
		return encode(p.EncodeTransactionTaskCreate(p.TransactionTaskCreate{
			Title: title, BlockedBy: p.Existing(p.TransactionEntityTask, 0)}))
	}
	note := encode(p.EncodeTransactionAssetCreate(p.TransactionAssetCreate{AssetType: p.AssetTypeNote, Preview: []byte(mustNotePreviewJSON(t, ws, "")), Payload: []byte(ws), PayloadRawLen: uint32(len(ws))}))
	target := p.CreatedBy(p.TransactionEntityAsset, 2)
	if reject {
		// A already staged asset 1 in this group. B may not link to it.
		target = p.Existing(p.TransactionEntityAsset, 1)
	}
	edge := encode(p.EncodeTransactionEdgeCreate(p.TransactionEdgeCreate{Source: p.CreatedBy(p.TransactionEntityTask, 1), Target: target, Relation: p.RelationRelatedTo}))
	return encode(p.EncodeApplyTransaction(cid, []p.TransactionOperation{
		{Type: p.TransactionOpTaskCreate, Body: task(ws + "/first")}, {Type: p.TransactionOpTaskCreate, Body: task(ws + "/second")},
		{Type: p.TransactionOpAssetCreate, Body: note}, {Type: p.TransactionOpEdgeCreate, Body: edge},
	}))
}

type sharedGraph struct {
	Original int
	ID       uint64
	Stamp    int64
	Rows     string
}

func TestSharedShard(t *testing.T) {
	if os.Getenv("NRC_SHARED_MODEL") == "" {
		t.Skip("requires run_shared_shard_model.py")
	}
	for scenario := 1; scenario <= 5; scenario++ {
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
			wait := func(name string) {
				t.Helper()
				for until := time.Now().Add(12 * time.Second); time.Now().Before(until); time.Sleep(5 * time.Millisecond) {
					if _, err := os.Stat(file(name)); err == nil {
						return
					}
				}
				t.Fatalf("missing marker %s", name)
			}
			events := [][]int{{0, scenario}}
			record := func(row ...int) { events = append(events, row) }
			// Only the two uninterrupted runs have replies for every invocation.
			live := scenario <= 2
			epoch := time.Now()
			tick := func() int { return int(time.Since(epoch).Nanoseconds()) }
			var intervals [][]int
			env := map[string]string{"NRC_THREAD_COUNT": "2"}
			mark("bundle-on")
			server := startServerInWorkDirWithEnv(t, dir, env)
			defer func() {
				if t.Failed() {
					server.killAndWait(t)
					t.Log(server.logs.String())
				} else {
					server.stop(t)
				}
			}()
			var names [3]string
			var writers, observers [3]*websocket.Conn
			var durable [3]sharedGraph
			connect := func() {
				for i := range names {
					names[i] = mustFindE2EWorkspaceForLogicalShard(t, fmt.Sprintf("bundle%d", i+1), 40)
					for _, user := range []string{"writer", "watch"} {
						c, err := dialNamedFaultCampaignClient(serverPort, names[i], user)
						check(err)
						t.Cleanup(func() { c.Close() })
						stats := requestStatsResponse(t, c, time.Now().UnixNano())
						if fmt.Sprint(stats.TotalThreads) != env["NRC_THREAD_COUNT"] || stats.ThreadID != 40%stats.TotalThreads {
							t.Fatalf("wrong worker: %+v", stats)
						}
						if user == "writer" {
							writers[i] = c
						} else {
							observers[i] = c
							check(subscribeFaultCampaignClient(c))
						}
					}
				}
			}
			connect()
			read := func(c *websocket.Conn) *p.Message {
				t.Helper()
				mustSetReadDeadline(t, c, 10*time.Second)
				m, err := readFaultCampaignMessage(c)
				check(err)
				return m
			}
			expect := func(c *websocket.Conn, op uint16) []byte {
				t.Helper()
				m := read(c)
				if m.Opcode != op {
					t.Fatalf("opcode %d, want %d, frame %x", m.Opcode, op, m.Data)
				}
				return m.Data
			}
			snapshot := func(round int) {
				path := file("data/sharded-00000000000000000001/shard_040/workspace.sqlite3")
				cmd := exec.Command("python3", "../model_check/shared_shard/snapshot.py", path, fmt.Sprint(p.C_ApplyTransaction), fmt.Sprint(p.S_TransactionResult), names[0], names[1], names[2])
				start := tick()
				out, err := cmd.CombinedOutput()
				stop := tick()
				if err != nil {
					t.Fatalf("snapshot: %v %s", err, out)
				}
				var rows []sharedGraph
				check(json.Unmarshal(out, &rows))
				if len(rows) != 3 {
					t.Fatal("missing workspace")
				}
				for i, g := range rows {
					if durable[i].ID == 0 && g.ID != 0 && g.Original != 100*(round+1)+i+1 {
						t.Fatalf("wrong original correlation: %d", g.Original)
					}
					if durable[i].ID != 0 && durable[i] != g {
						t.Fatalf("changed graph for %s: %+v != %+v", names[i], durable[i], g)
					}
					durable[i] = g
				}
				record(4, int(rows[0].ID), int(rows[1].ID), int(rows[2].ID))
				if live {
					intervals = append(intervals, []int{4, start, stop, int(rows[0].ID), int(rows[1].ID), int(rows[2].ID), rows[0].Original, rows[1].Original, rows[2].Original})
				}
			}
			// A normal-queue echo fences all earlier task, asset and edge frames.
			fence := func(i int, quiet bool) {
				for _, c := range []*websocket.Conn{writers[i], observers[i]} {
					stamp := time.Now().UnixNano()
					check(sendFaultCampaignMessage(c, p.C_Ping, p.EncodePing(stamp)))
					for {
						m := read(c)
						if m.Opcode == p.S_Pong {
							pong, err := p.DecodePongResponse(m.Data)
							check(err)
							if pong.Timestamp != stamp {
								t.Fatal("stale pong")
							}
							break
						}
						if quiet || c != observers[i] {
							t.Fatalf("unexpected frame %d for %s", m.Opcode, names[i])
						}
						g := durable[i]
						var kind int
						var id uint64
						var corr uint32
						switch m.Opcode {
						case p.S_TaskCreated:
							a, err := p.DecodeTaskCreated(m.Data)
							check(err)
							id, corr = a.Task.ID, a.CorrelationID
							kind = 1
							if a.Task.Title != names[i]+"/first" && a.Task.Title != names[i]+"/second" || a.Task.CreatedAt != g.Stamp || a.Task.CreatedBy != "writer" || a.Task.ConvID != 0 || (a.Task.Title == names[i]+"/first") != (id%2 == 1) {
								t.Fatalf("wrong task: %+v", a.Task)
							}
						case p.S_AssetCreated:
							a, err := p.DecodeAssetCreated(m.Data)
							check(err)
							id, corr = a.Asset.AssetID, a.CorrelationID
							kind = 2
							if a.Asset.Payload != names[i] || a.Asset.Preview != mustNotePreviewJSON(t, names[i], "") || a.Asset.AssetType != p.AssetTypeNote || a.Asset.Owner != "writer" || a.Asset.CreatedAt != g.Stamp || a.Asset.ConvID != 0 {
								t.Fatalf("wrong asset: %+v", a.Asset)
							}
						case p.S_EdgeCreated:
							a, err := p.DecodeEdgeCreated(m.Data)
							check(err)
							id, corr = a.Edge.EdgeID, a.CorrelationID
							kind = 3
							if a.Edge != (p.Edge{EdgeID: g.ID, SourceType: p.TargetTypeTask, SourceID: 2 * g.ID, TargetType: p.TargetTypeAsset, TargetID: g.ID, Relation: p.RelationRelatedTo, CreatedAt: g.Stamp, CreatedBy: "writer"}) {
								t.Fatalf("wrong edge: %+v", a.Edge)
							}
						default:
							t.Fatalf("unexpected opcode %d", m.Opcode)
						}
						if corr != 0 || id == 0 || g.ID == 0 {
							t.Fatalf("unexpected broadcast %d:%d:%d", kind, id, corr)
						}
						record(8, i+1, kind, int(id))
					}
				}
				record(9, i+1)
			}
			verify := func() {
				for i, c := range observers {
					cid := uint32(1000 + len(events))
					check(sendFaultCampaignMessage(c, p.C_GetTasks, p.EncodeGetTasksWithCorrelation(0, cid)))
					tasks, err := p.DecodeTaskListResponse(expect(c, p.S_TaskListResponse))
					check(err)
					check(sendFaultCampaignMessage(c, p.C_ListAssets, p.EncodeListAssetsWithCorrelation(0, false, 0, true, cid+1)))
					assets, err := p.DecodeAssetListResponse(expect(c, p.S_AssetList))
					check(err)
					check(sendFaultCampaignMessage(c, p.C_ListAllEdges, p.EncodeListAllEdgesWithCorrelation(0, cid+2)))
					edges, err := p.DecodeAllEdgeListResponse(expect(c, p.S_AllEdgeList))
					check(err)
					if tasks.CorrelationID != cid || !tasks.Success || tasks.ConvID != 0 || assets.CorrelationID != cid+1 || assets.ConvID != 0 || !assets.FullContent || edges.CorrelationID != cid+2 || edges.ConvID != 0 {
						t.Fatal("wrong response metadata")
					}
					g := durable[i]
					n := 0
					if g.ID != 0 {
						n = 1
					}
					if len(tasks.Tasks) != 2*n || len(assets.Assets) != n || len(edges.Edges) != n {
						t.Fatalf("incomplete graph in %s", names[i])
					}
					if n != 0 {
						seen := map[uint64]string{}
						for _, task := range tasks.Tasks {
							seen[task.ID] = task.Title
							if task.CreatedAt != g.Stamp || task.CreatedBy != "writer" {
								t.Fatal("task identity")
							}
						}
						a, e := assets.Assets[0], edges.Edges[0]
						if seen[2*g.ID-1] != names[i]+"/first" || seen[2*g.ID] != names[i]+"/second" || a.AssetID != g.ID || a.Payload != names[i] || a.Preview != mustNotePreviewJSON(t, names[i], "") || a.CreatedAt != g.Stamp || e.EdgeID != g.ID || e.SourceID != 2*g.ID || e.TargetID != g.ID || e.SourceType != p.TargetTypeTask || e.TargetType != p.TargetTypeAsset || e.Relation != p.RelationRelatedTo || e.CreatedAt != g.Stamp {
							t.Fatalf("wrong graph in %s", names[i])
						}
					}
					record(10, i+1, int(g.ID))
				}
			}
			for round, order := range [][3]int{{1, 2, 3}, {3, 2, 1}, {2, 1, 3}} {
				cut := "before"
				if round == 0 && scenario >= 4 {
					cut = "after"
				}
				mark("collect")
				mark(cut)
				var pending [3][]int
				for _, w := range order {
					cid := 100*(round+1) + w
					reject := round == 0 && w == 2 && (scenario == 2 || scenario == 5)
					batch := sharedBatch(t, names[w-1], uint32(cid), reject)
					pending[w-1] = []int{w, 0, 0, cid, 0}
					if reject {
						pending[w-1][4] = 1
					}
					pending[w-1][1] = tick()
					sendOperation(t, writers[w-1], p.C_ApplyTransaction, batch, 7)
					wait(fmt.Sprintf("admitted-%d", cid))
					record(1, cid)
				}
				remove("collect")
				wait("at-" + cut)
				for j := range order {
					data, err := os.ReadFile(file(fmt.Sprintf("member-%d", j)))
					check(err)
					var ws string
					var count int
					_, err = fmt.Sscan(string(data), &ws, &count)
					check(err)
					if !slices.Contains(names[:], ws) {
						t.Fatalf("wrong member %s", ws)
					}
					record(2, slices.Index(names[:], ws)+1, count)
				}
				record(3, map[string]int{"before": 0, "after": 1}[cut])
				snapshot(round)
				for i := range names {
					fence(i, true)
				}
				if round == 0 && scenario >= 3 {
					server.killAndWait(t)
					if server.cmd.ProcessState.Sys().(syscall.WaitStatus).Signal() != syscall.SIGKILL {
						t.Fatal("expected SIGKILL")
					}
					record(5)
					remove(cut)
					env["NRC_THREAD_COUNT"] = "3"
					server = startServerInWorkDirWithEnv(t, dir, env)
					connect()
					snapshot(round)
					verify()
				} else {
					remove(cut)
					record(6)
					for i, c := range writers {
						data := expect(c, p.S_TransactionResult)
						pending[i][2] = tick()
						a, err := p.DecodeTransactionResult(data)
						check(err)
						row := []int{7, i + 1, int(a.CorrelationID), int(a.Status), int(a.FailedOperation)}
						for _, r := range a.Results {
							row = append(row, int(r.Type), int(r.EntityID))
						}
						record(row...)
						if live {
							intervals = append(intervals, append(pending[i], row[2:]...))
						}
					}
					snapshot(round)
					for i := range names {
						fence(i, false)
					}
					verify()
				}
				remove("at-" + cut)
				for j := range order {
					remove(fmt.Sprintf("member-%d", j))
				}
			}
			writeOperationTrace(t, fmt.Sprintf("bundle%d", scenario), events)
			writeOperationTrace(t, fmt.Sprintf("bundle%d-sites", scenario), maintenanceReadings(t, dir, "queued", "staged", "durable"))
			if live {
				writeOperationTrace(t, fmt.Sprintf("shared%d", scenario), intervals)
			}
		})
	}
}
