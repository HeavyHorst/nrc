package e2e

import (
	"bytes"
	"encoding/json"
	"fmt"
	"math/rand"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"

	"github.com/cespare/xxhash/v2"
	"github.com/gorilla/websocket"
	protocol "github.com/heavyhorst/nrc/protocol-go"
)

// Keep one model across process lifetimes. A deleted task leaves the live set
// but its ID and history must survive every subsequent recovery.
type recoveryModel struct {
	tasks              []protocol.Task
	used               map[uint64]bool
	history            [][3]string
	assets             []protocol.Asset
	edges              []protocol.Edge
	slice, company, dm uint64
	monitor            protocol.MonitorState
	value              float64
}

func (m *recoveryModel) record(t *testing.T, task protocol.Task, action string) {
	t.Helper()
	if action == "created" {
		if m.used[task.ID] {
			t.Fatalf("reused task ID %d", task.ID)
		}
		m.used[task.ID] = true
	}
	m.history = append(m.history, [3]string{fmt.Sprint(task.ID), action, task.Title})
}

func (m *recoveryModel) addAsset(t *testing.T, c *websocket.Conn, kind uint16, preview, payload string) protocol.Asset {
	t.Helper()
	if err := sendProtocolMessage(c, protocol.C_CreateAsset, protocol.EncodeCreateAsset(faultCampaignRoomID, kind, protocol.ParentTypeNone, 0, preview, payload)); err != nil {
		t.Fatal(err)
	}
	created, err := protocol.DecodeAssetCreated(mustReadUntilOpcode(t, c, protocol.S_AssetCreated, 12))
	if err != nil {
		t.Fatal(err)
	}
	if err := validateFaultCampaignAssetCreation(created.Asset, kind, protocol.ParentTypeNone, 0, preview, payload); err != nil {
		t.Fatal(err)
	}
	m.assets = append(m.assets, created.Asset)
	return created.Asset
}

func (m *recoveryModel) seedRecords(t *testing.T, c *websocket.Conn, workspace string) {
	t.Helper()
	m.slice = m.addAsset(t, c, protocol.AssetTypeSlice, `{"version":1,"name":"Recovery","closed":false}`, "").AssetID
	m.company = m.addAsset(t, c, protocol.AssetTypeCustomerCompany, `{"version":1,"title":"Acme"}`, "").AssetID
	contact := m.addAsset(t, c, protocol.AssetTypeCustomerContact, `{"version":1,"title":"Ada"}`, "")
	m.addMember(t, c, contact.AssetID, m.company)
	monitor := m.addAsset(t, c, protocol.AssetTypeMonitor, `{"version":1,"name":"Disk","evaluator":"outside-in-client","enabled":true,"interval_ns":60000000000,"timeout_ns":10000000000,"failures":2,"recoveries":2,"missing":3}`, `{"kind":"tcp"}`)
	m.monitor = protocol.MonitorState{MonitorID: monitor.AssetID, Revision: monitor.UpdatedAt, CorrelationID: 81}
	peer, err := dialNamedFaultCampaignClient(serverPort, workspace, "bob")
	if err != nil {
		t.Fatal(err)
	}
	defer peer.Close()
	if err := sendProtocolMessage(c, protocol.C_StartDM, protocol.EncodeStartDMWithCorrelation("bob", 82)); err != nil {
		t.Fatal(err)
	}
	dm, err := protocol.DecodeDMStarted(mustReadUntilOpcode(t, c, protocol.S_DMStarted, 12))
	if err != nil || dm.ConvID == 0 || dm.Username != "bob" || dm.CorrelationID != 82 {
		t.Fatalf("start DM: %+v %v", dm, err)
	}
	m.dm = dm.ConvID
}

func (m *recoveryModel) addMember(t *testing.T, c *websocket.Conn, source, target uint64) {
	t.Helper()
	edge := createSliceMemberEdge(t, c, protocol.TargetTypeAsset, source, target)
	if err := validateFaultCampaignEdgeCreation(edge, source, target, protocol.RelationMemberOf); err != nil {
		t.Fatal(err)
	}
	m.edges = append(m.edges, edge)
}

func (m *recoveryModel) writeRound(t *testing.T, c *websocket.Conn, seed int64, rng *rand.Rand, first, count int) {
	t.Helper()
	for step := first; step < first+count; step++ {
		next, op, err := applyConfirmedFaultCampaignMutation(c, m.tasks, rng, seed, step, faultCampaignKillRace)
		if err != nil {
			t.Fatalf("step %d %s: %v", step, op, err)
		}
		switch op {
		case "create":
			m.record(t, next[len(next)-1], "created")
		case "update":
			for i, task := range next {
				if task.Title != m.tasks[i].Title {
					m.record(t, task, "updated")
				}
			}
		case "delete":
			for i, task := range m.tasks {
				if i == len(next) || next[i].ID != task.ID {
					m.record(t, task, "deleted")
					break
				}
			}
		}
		m.tasks = next
	}
	title := fmt.Sprintf("recovery-note-%d", first)
	note := m.addAsset(t, c, protocol.AssetTypeNote, title, title+"-payload")
	m.addMember(t, c, note.AssetID, m.slice)
	// A rejected reverse duplicate must leave neither a second edge nor history.
	if err := sendProtocolMessage(c, protocol.C_CreateEdge, protocol.EncodeCreateEdgeWithCorrelation(faultCampaignRoomID, protocol.TargetTypeAsset, m.slice, protocol.TargetTypeAsset, note.AssetID, protocol.RelationMemberOf, 83)); err != nil {
		t.Fatal(err)
	}
	mustReadErrorResponse(t, c, protocol.C_CreateEdge, 83)
	m.applyObservation(t, c, float64(first)+0.75)
}

func (m *recoveryModel) applyObservation(t *testing.T, c *websocket.Conn, value float64) {
	t.Helper()
	run := protocol.ApplyMonitorRun{
		CorrelationID: 84, MonitorID: m.monitor.MonitorID, Revision: m.monitor.Revision, Sequence: m.monitor.Sequence + 1,
		Observations: []protocol.MonitorObservation{{Identity: "disk", Value: value}},
	}
	wire, err := protocol.EncodeApplyMonitorRun(run)
	if err != nil {
		t.Fatal(err)
	}
	if err := c.WriteMessage(websocket.BinaryMessage, wire); err != nil {
		t.Fatal(err)
	}
	receipt, err := protocol.DecodeMonitorRunApplied(mustReadUntilOpcode(t, c, protocol.S_MonitorRunApplied, 12))
	if err != nil || receipt.Replayed || receipt.Sequence != run.Sequence || receipt.MonitorID != run.MonitorID || receipt.CorrelationID != run.CorrelationID {
		t.Fatalf("monitor receipt: %+v %v", receipt, err)
	}
	m.monitor.Sequence = run.Sequence
	m.value = run.Observations[0].Value
}

func (m *recoveryModel) checkTasks(t *testing.T, c *websocket.Conn, phase string) {
	t.Helper()
	tasks, err := listFaultCampaignTasks(c)
	if err != nil {
		t.Fatal(err)
	}
	if phase == "before" || phase == "after" {
		// The client never saw a receipt. The observed COMMIT boundary, not
		// the recovered database, decides whether the candidate must exist.
		candidate, found, err := resolveFaultCampaignCreate(tasks, faultCampaignCreate{title: "commit candidate", priority: 1})
		if err != nil || found != (phase == "after") {
			t.Fatalf("%s COMMIT: found=%v err=%v", phase, found, err)
		}
		if found {
			m.record(t, candidate, "created")
			m.tasks = append(m.tasks, candidate)
		}
	}
	if err := checkFaultCampaignModel(tasks, m.tasks); err != nil {
		t.Fatal(err)
	}
}

func (m *recoveryModel) checkProjections(t *testing.T, c *websocket.Conn) {
	t.Helper()
	assets, err := listFaultCampaignAssets(c)
	if err != nil {
		t.Fatal(err)
	}
	if err := checkFaultCampaignAssets(assets, m.assets); err != nil {
		t.Fatal(err)
	}
	edges, err := listFaultCampaignEdges(c)
	if err != nil {
		t.Fatal(err)
	}
	if err := checkFaultCampaignEdges(edges, m.edges); err != nil {
		t.Fatal(err)
	}
	slices := listSlices(t, c, protocol.SliceQuery{IncludeClosed: true, Limit: 10}, 85)
	slice := sliceByID(t, slices, m.slice)
	if slices.TotalCount != 1 || int(slice.Notes) != len(m.edges)-1 || slice.MemberCount() != uint32(slice.Notes) {
		t.Fatalf("slice projection: %+v", slices)
	}
	query, err := protocol.EncodeSearchCustomers(faultCampaignRoomID, 1, 0, false, "Ada", 86)
	if err != nil {
		t.Fatal(err)
	}
	if err := sendProtocolMessage(c, protocol.C_SearchCustomers, query); err != nil {
		t.Fatal(err)
	}
	page, err := protocol.DecodeCustomerSearchPage(mustReadUntilOpcode(t, c, protocol.S_CustomerSearchPage, 12))
	if err != nil || page.TotalCount != 1 || len(page.Assets) != 1 || page.Assets[0].AssetID != m.company {
		t.Fatalf("contact search: %+v %v", page, err)
	}
	if err := sendProtocolMessage(c, protocol.C_ListDMs, protocol.EncodeListDMsWithCorrelation(87)); err != nil {
		t.Fatal(err)
	}
	dms, err := protocol.DecodeDMList(mustReadUntilOpcode(t, c, protocol.S_DMList, 12))
	if err != nil || len(dms.Entries) != 1 || dms.Entries[0].ConvID != m.dm || dms.Entries[0].Username != "bob" {
		t.Fatalf("DM list: %+v %v", dms, err)
	}
	wire, err := protocol.EncodeGetMonitorState(m.monitor.MonitorID, m.monitor.CorrelationID)
	if err != nil {
		t.Fatal(err)
	}
	if err := c.WriteMessage(websocket.BinaryMessage, wire); err != nil {
		t.Fatal(err)
	}
	state, err := protocol.DecodeMonitorState(mustReadUntilOpcode(t, c, protocol.S_MonitorState, 12))
	if err != nil || state != m.monitor {
		t.Fatalf("monitor state: got %+v want %+v err=%v", state, m.monitor, err)
	}
}

func (m *recoveryModel) checkStorage(t *testing.T, path, workspace string) {
	t.Helper()
	var memberships [][4]string
	for _, e := range m.edges {
		memberships = append(memberships, [4]string{fmt.Sprint(e.EdgeID), "created", fmt.Sprint(e.SourceID), fmt.Sprint(e.TargetID)})
	}
	history, err := json.Marshal([]any{m.history, memberships})
	if err != nil {
		t.Fatal(err)
	}
	check := exec.Command("python3", "-I", "-c", `
import json, sqlite3, struct, sys
path, workspace, monitor, sequence, value = sys.argv[1:]
with sqlite3.connect('file:' + path + '?mode=ro', uri=True) as db:
    integrity = db.execute('PRAGMA integrity_check').fetchall()
    assert integrity == [('ok',)], integrity
    assert not db.execute('PRAGMA foreign_key_check').fetchall()
    rows = db.execute('SELECT monitor_id, identity, sequence, value_bits FROM monitor_instances WHERE workspace=?', (workspace.encode(),)).fetchall()
    assert rows == [(int(monitor).to_bytes(8, 'big'), b'disk', int(sequence).to_bytes(8, 'big'), struct.pack('>d', float(value)))], rows
    actual, memberships = [], []
    for row, in db.execute('SELECT body FROM history WHERE workspace=? ORDER BY id', (workspace.encode(),)):
        event = json.loads(row)
        if event['entityType'] == 'task':
            actual.append([event['entityId'], event['action'], event['entityLabel']])
        if event['entityType'] == 'edge':
            memberships.append([event['entityId'], event['action'], event['sourceId'], event['targetId']])
    expected, edges = json.load(sys.stdin)
    assert actual == expected, (actual, expected)
    assert memberships == edges, (memberships, edges)
`, path, workspace, fmt.Sprint(m.monitor.MonitorID), fmt.Sprint(m.monitor.Sequence), fmt.Sprint(m.value))
	check.Stdin = bytes.NewReader(history)
	if out, err := check.CombinedOutput(); err != nil {
		t.Fatalf("recovered storage: %v\n%s", err, out)
	}
}

func TestRepeatedCrashRecovery(t *testing.T) {
	const workspace = "recovery-campaign"
	seed := faultCampaignSeed(t)
	t.Logf("NRC_FAULT_CAMPAIGN_SEED=%d shard=%d", seed, xxhash.Sum64String(workspace)%256)
	rng := rand.New(rand.NewSource(seed))
	dir := t.TempDir()
	path := filepath.Join(dir, "data", "sharded-00000000000000000001", fmt.Sprintf("shard_%03d", xxhash.Sum64String(workspace)%256), "workspace.sqlite3")
	arm, reached := filepath.Join(dir, "arm"), filepath.Join(dir, "reached")
	lib := buildCommitFault(t)
	model := recoveryModel{used: make(map[uint64]bool)}
	var server *serverProcess
	t.Cleanup(func() { server.killAndWait(t) })
	previous, step := "", 0
	for _, round := range []struct {
		workers, phase string
		writes         int
	}{
		// Shard 82 moves through owners 0, 1, 2 and back to 0.
		{"1", "before", 92}, {"3", "after", 4}, {"4", "acknowledged", 8}, {"1", "", 4},
	} {
		t.Logf("workers=%s recovered=%s next=%s step=%d", round.workers, previous, round.phase, step)
		server = startServerInWorkDirWithEnv(t, dir, map[string]string{
			"NRC_THREAD_COUNT": round.workers, "LD_PRELOAD": lib, "NRC_TEST_COMMIT_KIND": "task",
			"NRC_TEST_COMMIT_DB": path, "NRC_TEST_COMMIT_ARM": arm, "NRC_TEST_COMMIT_REACHED": reached,
		})
		c, err := dialFaultCampaignClient(serverPort, workspace)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { c.Close() })
		if previous == "" {
			model.seedRecords(t, c, workspace)
		} else {
			model.checkTasks(t, c, previous)
			model.checkStorage(t, path, workspace)
			// On the first restart, resume writes before loading the other views.
			if previous != "before" {
				model.checkProjections(t, c)
			}
		}
		model.writeRound(t, c, seed, rng, step, round.writes)
		step += round.writes
		if round.phase == "" {
			model.checkTasks(t, c, "final")
			model.checkProjections(t, c)
			model.checkStorage(t, path, workspace)
			c.Close()
			server.stop(t)
			return
		}
		if round.phase != "acknowledged" {
			if err := os.WriteFile(arm, []byte(round.phase), 0600); err != nil {
				t.Fatal(err)
			}
			if err := sendProtocolMessage(c, protocol.C_CreateTask, protocol.EncodeTaskCreateWithCorrelation(faultCampaignRoomID, "commit candidate", "", 1, 88)); err != nil {
				t.Fatal(err)
			}
			waitForCommitBoundary(t, reached, round.phase)
		}
		server.killAndWait(t)
		for {
			msg, err := readFaultCampaignMessage(c)
			if websocket.IsCloseError(err, websocket.CloseAbnormalClosure) {
				break
			}
			if err != nil {
				t.Fatal(err)
			}
			if msg.Opcode == protocol.S_TaskCreated || msg.Opcode == protocol.S_TaskListResponse || msg.Opcode == protocol.S_ErrorResponse {
				t.Fatalf("unexpected reply at %s: %+v", round.phase, msg)
			}
		}
		c.Close()
		previous = round.phase
	}
}

func TestDirtyRestartRecoversKernelAcceptedTaskAssetEdgeState(t *testing.T) {
	serverWorkDir := t.TempDir()
	workspace := fmt.Sprintf("e2e-dirty-restart-%d", time.Now().UnixNano())

	server := startServerInWorkDir(t, serverWorkDir)
	servers := []*serverProcess{server}
	t.Cleanup(func() { cleanupFaultTestServers(t, servers) })

	conn, _, err := websocket.DefaultDialer.Dial(wsURLForWorkspace(workspace), mustAuthHeader(t, "e2e-dirty-restart-writer"))
	if err != nil {
		server.stop(t)
		t.Fatalf("failed to connect websocket client before dirty restart: %v", err)
	}

	mustSetReadDeadline(t, conn, 5*time.Second)
	mustExpectServerReady(t, conn)

	const roomID int64 = protocol.WorkspaceDataConvID
	const taskTitle = "dirty restart task"
	const taskDescription = "task survives abrupt process kill"
	const assetPreviewA = "dirty restart asset A"
	const assetPayloadA = "asset A survives abrupt process kill"
	const assetPreviewB = "dirty restart asset B"
	const assetPayloadB = "asset B survives abrupt process kill"

	if err := sendProtocolMessage(conn, protocol.C_CreateTask, protocol.EncodeTaskCreateFullWithCorrelation(roomID, taskTitle, taskDescription, 3, "dirty", nil, 0xD1170001)); err != nil {
		_ = conn.Close()
		server.stop(t)
		t.Fatalf("failed to send CreateTask before dirty restart: %v", err)
	}
	taskCreatedPayload := mustReadUntilOpcode(t, conn, protocol.S_TaskCreated, 12)
	taskCreated, err := protocol.DecodeTaskCreated(taskCreatedPayload)
	if err != nil {
		_ = conn.Close()
		server.stop(t)
		t.Fatalf("failed to decode S_TaskCreated before dirty restart: %v payload=%x", err, taskCreatedPayload)
	}

	if err := sendProtocolMessage(conn, protocol.C_CreateAsset, protocol.EncodeCreateAssetWithCorrelation(roomID, protocol.AssetTypeNote, protocol.ParentTypeNone, 0, assetPreviewA, assetPayloadA, 0xD1170002)); err != nil {
		_ = conn.Close()
		server.stop(t)
		t.Fatalf("failed to send first CreateAsset before dirty restart: %v", err)
	}
	assetAPayload := mustReadUntilOpcode(t, conn, protocol.S_AssetCreated, 12)
	assetA, err := protocol.DecodeAssetCreated(assetAPayload)
	if err != nil {
		_ = conn.Close()
		server.stop(t)
		t.Fatalf("failed to decode first S_AssetCreated before dirty restart: %v payload=%x", err, assetAPayload)
	}

	if err := sendProtocolMessage(conn, protocol.C_CreateAsset, protocol.EncodeCreateAssetWithCorrelation(roomID, protocol.AssetTypeDocument, protocol.ParentTypeNone, 0, assetPreviewB, assetPayloadB, 0xD1170003)); err != nil {
		_ = conn.Close()
		server.stop(t)
		t.Fatalf("failed to send second CreateAsset before dirty restart: %v", err)
	}
	assetBPayload := mustReadUntilOpcode(t, conn, protocol.S_AssetCreated, 12)
	assetB, err := protocol.DecodeAssetCreated(assetBPayload)
	if err != nil {
		_ = conn.Close()
		server.stop(t)
		t.Fatalf("failed to decode second S_AssetCreated before dirty restart: %v payload=%x", err, assetBPayload)
	}

	if err := sendProtocolMessage(conn, protocol.C_CreateEdge, protocol.EncodeCreateEdgeWithCorrelation(roomID, protocol.TargetTypeAsset, assetA.Asset.AssetID, protocol.TargetTypeTask, taskCreated.Task.ID, protocol.RelationRelatedTo, 0xD1170004)); err != nil {
		_ = conn.Close()
		server.stop(t)
		t.Fatalf("failed to send CreateEdge before dirty restart: %v", err)
	}
	edgePayload := mustReadUntilOpcode(t, conn, protocol.S_EdgeCreated, 12)
	edgeCreated, err := protocol.DecodeEdgeCreated(edgePayload)
	if err != nil {
		_ = conn.Close()
		server.stop(t)
		t.Fatalf("failed to decode S_EdgeCreated before dirty restart: %v payload=%x", err, edgePayload)
	}

	_ = conn.Close()

	server.killAndWait(t)

	server = startServerInWorkDir(t, serverWorkDir)
	servers = append(servers, server)

	connAfterRestart, _, err := websocket.DefaultDialer.Dial(wsURLForWorkspace(workspace), mustAuthHeader(t, "e2e-dirty-restart-reader"))
	if err != nil {
		t.Fatalf("failed to connect websocket client after dirty restart: %v", err)
	}
	defer connAfterRestart.Close()

	mustSetReadDeadline(t, connAfterRestart, 5*time.Second)
	mustExpectServerReady(t, connAfterRestart)

	if err := sendProtocolMessage(connAfterRestart, protocol.C_GetTasks, protocol.EncodeGetTasks(roomID)); err != nil {
		t.Fatalf("failed to send GetTasks after dirty restart: %v", err)
	}
	taskListPayload := mustReadUntilOpcode(t, connAfterRestart, protocol.S_TaskListResponse, 12)
	taskList, err := protocol.DecodeTaskListResponse(taskListPayload)
	if err != nil {
		t.Fatalf("failed to decode TaskListResponse after dirty restart: %v payload=%x", err, taskListPayload)
	}
	foundTask := false
	for _, task := range taskList.Tasks {
		if task.ID == taskCreated.Task.ID {
			foundTask = true
			if task.Title != taskTitle || task.Description != taskDescription || task.Project != "dirty" {
				t.Fatalf("restored dirty-restart task mismatch: %+v", task)
			}
		}
	}
	if !foundTask {
		t.Fatalf("task id %d missing after dirty restart", taskCreated.Task.ID)
	}

	if err := sendProtocolMessage(connAfterRestart, protocol.C_ListAssets, protocol.EncodeListAssets(roomID, false, 0, true)); err != nil {
		t.Fatalf("failed to send ListAssets after dirty restart: %v", err)
	}
	assetsPayload := mustReadUntilOpcode(t, connAfterRestart, protocol.S_AssetList, 12)
	assets, err := protocol.DecodeAssetList(assetsPayload, true)
	if err != nil {
		t.Fatalf("failed to decode S_AssetList after dirty restart: %v payload=%x", err, assetsPayload)
	}
	foundAssetA, foundAssetB := false, false
	for _, asset := range assets {
		switch asset.AssetID {
		case assetA.Asset.AssetID:
			foundAssetA = true
			if asset.Preview != assetPreviewA || asset.Payload != assetPayloadA {
				t.Fatalf("restored dirty-restart asset A mismatch: %+v", asset)
			}
		case assetB.Asset.AssetID:
			foundAssetB = true
			if asset.Preview != assetPreviewB || asset.Payload != assetPayloadB {
				t.Fatalf("restored dirty-restart asset B mismatch: %+v", asset)
			}
		}
	}
	if !foundAssetA || !foundAssetB {
		t.Fatalf("assets missing after dirty restart: foundA=%t foundB=%t total=%d", foundAssetA, foundAssetB, len(assets))
	}

	if err := sendProtocolMessage(connAfterRestart, protocol.C_ListAllEdges, protocol.EncodeListAllEdges(roomID)); err != nil {
		t.Fatalf("failed to send ListAllEdges after dirty restart: %v", err)
	}
	edgesPayload := mustReadUntilOpcode(t, connAfterRestart, protocol.S_AllEdgeList, 12)
	_, edges, err := protocol.DecodeAllEdgeList(edgesPayload)
	if err != nil {
		t.Fatalf("failed to decode S_AllEdgeList after dirty restart: %v payload=%x", err, edgesPayload)
	}
	foundEdge := false
	for _, edge := range edges {
		if edge.EdgeID == edgeCreated.Edge.EdgeID {
			foundEdge = true
			if edge.SourceID != assetA.Asset.AssetID || edge.TargetID != taskCreated.Task.ID || edge.Relation != protocol.RelationRelatedTo {
				t.Fatalf("restored dirty-restart edge mismatch: %+v", edge)
			}
		}
	}
	if !foundEdge {
		t.Fatalf("edge id %d missing after dirty restart", edgeCreated.Edge.EdgeID)
	}
}

func TestDirtyRestartIgnoresIncompleteSQLiteWALTail(t *testing.T) {
	serverWorkDir := t.TempDir()
	workspace := fmt.Sprintf("e2e-dirty-tail-%d", time.Now().UnixNano())
	server := startServerInWorkDir(t, serverWorkDir)
	servers := []*serverProcess{server}
	t.Cleanup(func() { cleanupFaultTestServers(t, servers) })

	conn, _, err := websocket.DefaultDialer.Dial(wsURLForWorkspace(workspace), mustAuthHeader(t, "e2e-dirty-tail-writer"))
	if err != nil {
		server.stop(t)
		t.Fatalf("failed to connect before trailing WAL corruption: %v", err)
	}
	mustSetReadDeadline(t, conn, 5*time.Second)
	mustExpectServerReady(t, conn)
	const roomID int64 = protocol.WorkspaceDataConvID
	const taskTitle = "valid task before trailing garbage"
	if err := sendProtocolMessage(conn, protocol.C_CreateTask, protocol.EncodeTaskCreateFullWithCorrelation(roomID, taskTitle, "valid durable prefix", 2, "fault-suite", nil, 0xD1171001)); err != nil {
		_ = conn.Close()
		server.stop(t)
		t.Fatalf("failed to create task before trailing WAL corruption: %v", err)
	}
	createdPayload := mustReadUntilOpcode(t, conn, protocol.S_TaskCreated, 12)
	created, err := protocol.DecodeTaskCreated(createdPayload)
	if err != nil {
		_ = conn.Close()
		server.stop(t)
		t.Fatalf("failed to decode task before trailing WAL corruption: %v", err)
	}
	_ = conn.Close()

	server.killAndWait(t)

	shard := xxhash.Sum64String(workspace) % 256
	walPath := filepath.Join(serverWorkDir, "data", "sharded-00000000000000000001", fmt.Sprintf("shard_%03d", shard), "workspace.sqlite3-wal")
	validInfo, err := os.Stat(walPath)
	if err != nil {
		t.Fatalf("failed to stat owning shard WAL %q: %v", walPath, err)
	}
	if validInfo.Size() == 0 {
		t.Fatalf("owning shard WAL %q has no durable prefix", walPath)
	}
	const trailingGarbage = "incomplete-real-environment-wal-record"
	wal, err := os.OpenFile(walPath, os.O_WRONLY|os.O_APPEND, 0)
	if err != nil {
		t.Fatalf("failed to open shard WAL for trailing corruption: %v", err)
	}
	if _, err := wal.WriteString(trailingGarbage); err != nil {
		_ = wal.Close()
		t.Fatalf("failed to append trailing WAL garbage: %v", err)
	}
	if err := wal.Sync(); err != nil {
		_ = wal.Close()
		t.Fatalf("failed to fsync trailing WAL garbage: %v", err)
	}
	if err := wal.Close(); err != nil {
		t.Fatalf("failed to close corrupted shard WAL: %v", err)
	}

	server = startServerInWorkDir(t, serverWorkDir)
	servers = append(servers, server)

	recoveredConn, _, err := websocket.DefaultDialer.Dial(wsURLForWorkspace(workspace), mustAuthHeader(t, "e2e-dirty-tail-reader"))
	if err != nil {
		t.Fatalf("failed to connect after trailing WAL recovery: %v", err)
	}
	defer recoveredConn.Close()
	mustSetReadDeadline(t, recoveredConn, 5*time.Second)
	mustExpectServerReady(t, recoveredConn)

	if err := sendProtocolMessage(recoveredConn, protocol.C_GetTasks, protocol.EncodeGetTasks(roomID)); err != nil {
		t.Fatalf("failed to list tasks after trailing WAL recovery: %v", err)
	}
	listPayload := mustReadUntilOpcode(t, recoveredConn, protocol.S_TaskListResponse, 12)
	list, err := protocol.DecodeTaskListResponse(listPayload)
	if err != nil {
		t.Fatalf("failed to decode tasks after trailing WAL recovery: %v", err)
	}
	for _, task := range list.Tasks {
		if task.ID == created.Task.ID && task.Title == taskTitle {
			return
		}
	}
	t.Fatalf("durable task %d missing after trailing WAL recovery", created.Task.ID)
}

func readUntilOpcode(conn *websocket.Conn, wantOpcode uint16, maxReads int) ([]byte, error) {
	for i := 0; i < maxReads; i++ {
		frameType, wireData, err := conn.ReadMessage()
		if err != nil {
			return nil, err
		}
		if frameType != websocket.BinaryMessage {
			return nil, fmt.Errorf("expected binary frame, got frame type %d", frameType)
		}
		msg, err := protocol.ReadMessage(wireData)
		if err != nil {
			return nil, fmt.Errorf("parse protocol message: %w", err)
		}
		if msg.Opcode == wantOpcode {
			return msg.Data, nil
		}
	}
	return nil, fmt.Errorf("did not receive opcode %d within %d frames", wantOpcode, maxReads)
}

func cleanupFaultTestServers(t *testing.T, servers []*serverProcess) {
	t.Helper()
	for _, server := range servers {
		server.stop(t)
	}
	if t.Failed() {
		for index, server := range servers {
			if server != nil {
				t.Logf("server process %d logs:\n%s", index, server.logs.String())
			}
		}
	}
}
