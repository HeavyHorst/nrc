package e2e

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"github.com/cespare/xxhash/v2"
	"github.com/gorilla/websocket"
	protocol "github.com/heavyhorst/nrc/protocol-go"
)

const operationWorkspace = "operation-recovery"

func operationDB(dir string) string {
	return filepath.Join(dir, "data", "sharded-00000000000000000001", fmt.Sprintf("shard_%03d", xxhash.Sum64String(operationWorkspace)%256), "workspace.sqlite3")
}

func operationWriter(t *testing.T) *websocket.Conn {
	t.Helper()
	c, err := dialNamedFaultCampaignClient(serverPort, operationWorkspace, "writer")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	mustSetReadDeadline(t, c, 30*time.Second)
	return c
}

func sendOperation(t *testing.T, c *websocket.Conn, op uint16, body []byte, key byte) {
	t.Helper()
	if key != 0 {
		var err error
		body, err = protocol.EncodeOperation(op, body, [16]byte{1, 15: key})
		if err != nil {
			t.Fatal(err)
		}
		op = protocol.C_Operation
	}
	if err := sendProtocolMessage(c, op, body); err != nil {
		t.Fatal(err)
	}
}

// Compare full durable rows too: reapplying an update can change updated_at
// without adding history when the old and new user-visible fields match.
type operationState struct {
	Tasks, Assets, Edges, History, Receipts int
	TaskRev, AssetRev                       int64
	Files                                   int
	Rows                                    string
	Identities                              string
}

func readOperationState(t *testing.T, path, effect string) operationState {
	t.Helper()
	out, err := exec.Command("python3", "-c", `
import json, sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.execute('BEGIN')
    tables = ('tasks', 'assets', 'edges', 'history', 'operation_receipts', 'task_attachments', 'asset_attachments')
    rows = [db.execute('SELECT * FROM ' + table + ' ORDER BY 1,2,3').fetchall() for table in tables]
    if db.execute('SELECT ' + sys.argv[2]).fetchone() != (1,):
        raise AssertionError((sys.argv[2], rows))
    rev = lambda table: db.execute('SELECT coalesce(max(updated_at),0) FROM '+table).fetchone()[0]
    identities = [db.execute('SELECT hex(file_id) FROM '+t+' ORDER BY file_id').fetchall() for t in tables[5:]]
    identities.append(db.execute('SELECT opcode,hex(operation_id),hex(fingerprint) FROM operation_receipts ORDER BY operation_id').fetchall())
    print(json.dumps(dict(zip(('Tasks','Assets','Edges','History','Receipts'), map(len, rows)), Rows=repr(rows),
                          TaskRev=rev('tasks'), AssetRev=rev('assets'), Files=len(rows[5])+len(rows[6]),
                          Identities=json.dumps(identities))))
`, path, effect).CombinedOutput()
	if err != nil {
		t.Fatalf("operation state: %v\n%s", err, out)
	}
	var state operationState
	if err := json.Unmarshal(out, &state); err != nil {
		t.Fatal(err)
	}
	return state
}

func writeOperationTrace(t *testing.T, name string, observations any) {
	t.Helper()
	dest := os.Getenv("NRC_OPERATION_TRACE_DIR")
	if dest == "" {
		return
	}
	data, err := json.Marshal(observations)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(dest, 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dest, name+".json"), data, 0600); err != nil {
		t.Fatal(err)
	}
}

func TestGuardedEnvelope(t *testing.T) {
	dir := t.TempDir()
	server := startServerInWorkDirWithEnv(t, dir, nil)
	t.Cleanup(func() { server.killAndWait(t) })
	c := operationWriter(t)
	path := operationDB(dir)
	sendOperation(t, c, protocol.C_CreateTask, protocol.EncodeTaskCreateWithCorrelation(0, "seed", "", 1, 1), 0)
	mustReadUntilOpcode(t, c, protocol.S_TaskCreated, 12)
	sendOperation(t, c, protocol.C_CreateAsset, protocol.EncodeCreateAssetWithCorrelation(0, protocol.AssetTypeDocument, 0, 0, "seed", "original", 2), 0)
	mustReadUntilOpcode(t, c, protocol.S_AssetCreated, 12)
	state := readOperationState(t, path, "1")
	var trace [][]int
	var samples [][]any
	var late []func()
	for _, tc := range []struct {
		op, ack uint16
		effect  string
	}{
		{protocol.C_UpdateTask, protocol.S_TaskUpdated, `EXISTS(SELECT 1 FROM tasks JOIN task_attachments ON id=task_id WHERE title=CAST('edit' AS BLOB) AND file_id=CAST('file-21' AS BLOB))`},
		{protocol.C_MoveTask, protocol.S_TaskMoved, `EXISTS(SELECT 1 FROM tasks WHERE status=2 AND order_index=4)`},
		{protocol.C_UpdateAsset, protocol.S_AssetUpdated, `EXISTS(SELECT 1 FROM assets JOIN asset_attachments ON id=asset_id WHERE payload=CAST('body' AS BLOB) AND file_id=CAST('file-31' AS BLOB))`},
		{protocol.C_DeleteTask, protocol.S_TaskDeleted, `NOT EXISTS(SELECT 1 FROM tasks)`},
		{protocol.C_DeleteAsset, protocol.S_AssetDeleted, `NOT EXISTS(SELECT 1 FROM assets)`},
	} {
		op := tc.op
		revision := func(s operationState) int64 {
			if op < 30 {
				return s.TaskRev
			}
			return s.AssetRev
		}
		guard := revision(state)
		if guard <= 1 {
			t.Fatal("missing revision")
		}
		encode := func(corr uint32) []byte {
			t.Helper()
			files := []protocol.Attachment{{FileId: fmt.Sprintf("file-%d", op), Filename: "notes.txt", Size: 327, MimeType: "text/plain", UploadedAt: int64(corr)}}
			var body []byte
			var err error
			switch op {
			case protocol.C_UpdateTask:
				body = protocol.EncodeTaskUpdateWithAttachmentsAndCorrelation(0, 1, "edit", "", 1, 1, 0, files, corr)
			case protocol.C_MoveTask:
				body = protocol.EncodeTaskMoveWithCorrelation(0, 1, protocol.TaskStatusInProgress, 4, corr)
			case protocol.C_UpdateAsset:
				body, err = protocol.EncodeUpdateAssetWithAttachmentsAndCorrelation(0, 1, "edited", "body", files, corr)
			case protocol.C_DeleteTask:
				body = protocol.EncodeTaskDeleteWithCorrelation(0, 1, corr)
			case protocol.C_DeleteAsset:
				body = protocol.EncodeDeleteAssetWithCorrelation(0, 1, corr)
			}
			if err != nil {
				t.Fatal(err)
			}
			return body
		}
		// Both attempt-local fields (upload time and correlation) are zero in the receipt.
		canonical := fmt.Sprintf("%X", encode(0))
		var sentGuard int64
		send := func(g int64, corr uint32) {
			t.Helper()
			sentGuard = g
			body := encode(corr)
			if g == 0 {
				sendOperation(t, c, op, body, byte(op))
				return
			}
			wire, err := protocol.EncodeGuardedOperation(op, body, [16]byte{1, 15: byte(op)}, g)
			if err != nil {
				t.Fatal(err)
			}
			sendOperation(t, c, protocol.C_Operation, wire, 0)
		}
		observe := func(corr uint32, reply uint16) {
			t.Helper()
			if readOperationState(t, path, "1") != state {
				t.Fatalf("%d/%d: unexpected durable change", op, corr)
			}
			samples = append(samples, []any{op, corr, sentGuard, state.TaskRev, state.AssetRev, json.RawMessage(state.Identities), canonical})
			trace = append(trace, []int{int(op), int(corr), int(reply), state.Tasks, state.Assets, state.Files, state.History, state.Receipts})
		}
		for _, corr := range []uint32{100, 101} {
			candidate := guard + 1
			if corr == 101 {
				candidate = guard - 1
			}
			send(candidate, corr)
			msg := mustReadProtocolMessage(t, c)
			if op < 30 {
				r, err := protocol.DecodeTaskListResponse(msg.Data)
				if msg.Opcode != protocol.S_TaskListResponse || err == nil || r == nil || r.Success || r.ErrorMessage != "Version conflict" || r.CorrelationID != corr {
					t.Fatalf("stale task %d: %+v %v", op, msg, err)
				}
			} else {
				r, err := protocol.DecodeErrorResponse(msg.Data)
				if msg.Opcode != protocol.S_ErrorResponse || err != nil || r.OriginOpcode != op || r.ErrorMessage != "Version conflict" || r.CorrelationID != corr {
					t.Fatalf("stale asset %d: %+v %v", op, msg, err)
				}
			}
			observe(corr, msg.Opcode)
		}
		send(guard, 102)
		data := mustReadUntilOpcode(t, c, tc.ack, 12)
		if len(data) < 4 || binary.BigEndian.Uint32(data[len(data)-4:]) != 102 {
			t.Fatal("wrong correlation")
		}
		next := readOperationState(t, path, tc.effect)
		if next.History != state.History+1 || next.Receipts != state.Receipts+1 || (revision(next) != 0 && revision(next) <= guard) {
			t.Fatalf("%d: %+v", op, next)
		}
		state = next
		observe(102, tc.ack)
		for i, g := range []int64{guard + 1, 0} {
			corr := uint32(103 + i)
			send(g, corr)
			if mustReadErrorResponse(t, c, op, corr).ErrorMessage != "Operation ID already used with different data" {
				t.Fatal("wrong conflict")
			}
			observe(corr, protocol.S_ErrorResponse)
		}
		late = append(late, func() {
			send(guard, 105)
			r, err := protocol.DecodeOperationReplay(mustReadUntilOpcode(t, c, protocol.S_OperationReplay, 12))
			if err != nil || r.Opcode != op || r.CorrelationID != 105 || r.EntityID != 1 {
				t.Fatalf("replay %d: %+v %v", op, r, err)
			}
			observe(105, protocol.S_OperationReplay)
		})
	}
	for _, retry := range late {
		retry()
	}
	writeOperationTrace(t, "envelope", trace)
	writeOperationTrace(t, "envelope-disk", samples)
}

func TestGuardedCommit(t *testing.T) {
	lib := buildCommitFault(t)
	for _, phase := range []string{"before", "after"} {
		t.Run(phase, func(t *testing.T) {
			dir := t.TempDir()
			path := operationDB(dir)
			arm, reached := filepath.Join(dir, "arm"), filepath.Join(dir, "reached")
			server := startServerInWorkDirWithEnv(t, dir, map[string]string{
				"NRC_THREAD_COUNT": "1", "LD_PRELOAD": lib, "NRC_TEST_COMMIT_KIND": "task",
				"NRC_TEST_COMMIT_DB": path, "NRC_TEST_COMMIT_ARM": arm, "NRC_TEST_COMMIT_REACHED": reached,
			})
			t.Cleanup(func() { server.killAndWait(t) })
			c := operationWriter(t)
			sendOperation(t, c, protocol.C_CreateTask, protocol.EncodeTaskCreateWithCorrelation(0, "seed", "", 1, 1), 0)
			mustReadUntilOpcode(t, c, protocol.S_TaskCreated, 12)
			seed := readOperationState(t, path, "1")
			send := func(corr uint32) {
				body := protocol.EncodeTaskUpdateWithCorrelation(0, 1, "commit candidate", "", 255, 255, 0, corr)
				wire, err := protocol.EncodeGuardedOperation(protocol.C_UpdateTask, body, [16]byte{9}, seed.TaskRev)
				if err != nil {
					t.Fatal(err)
				}
				sendOperation(t, c, protocol.C_Operation, wire, 0)
			}
			if err := os.WriteFile(arm, []byte(phase), 0600); err != nil {
				t.Fatal(err)
			}
			send(2)
			waitForCommitBoundary(t, reached, phase)
			server.killAndWait(t)
			if msg, err := readFaultCampaignMessage(c); !websocket.IsCloseError(err, websocket.CloseAbnormalClosure) {
				t.Fatalf("expected lost ACK: %+v %v", msg, err)
			}
			server = startServerInWorkDirWithEnv(t, dir, nil)
			c = operationWriter(t)
			peer, err := dialNamedFaultCampaignClient(serverPort, operationWorkspace, "observer")
			if err != nil {
				t.Fatal(err)
			}
			defer peer.Close()
			mustSetReadDeadline(t, peer, 10*time.Second)
			mustSubscribeWorkspaceData(t, peer)
			recovered := readOperationState(t, path, "1")
			send(3)
			msg := mustReadProtocolMessage(t, c)
			final := readOperationState(t, path, `EXISTS(SELECT 1 FROM tasks WHERE title=CAST('commit candidate' AS BLOB))`)
			if final.History != 2 || final.Receipts != 1 || final.TaskRev <= seed.TaskRev {
				t.Fatalf("final: %+v", final)
			}
			if phase == "before" {
				if recovered != seed || msg.Opcode != protocol.S_TaskUpdated || mustReadProtocolMessage(t, peer).Opcode != protocol.S_TaskUpdated {
					t.Fatal("expected one new update")
				}
			} else {
				r, err := protocol.DecodeOperationReplay(msg.Data)
				if recovered != final || msg.Opcode != protocol.S_OperationReplay || err != nil || r.CorrelationID != 3 || r.Opcode != protocol.C_UpdateTask || r.EntityID != 1 {
					t.Fatalf("unexpected replay: %+v %v", msg, err)
				}
			}
			// A subsequent broadcast fences the peer stream without a sleep.
			sendOperation(t, c, protocol.C_CreateTask, protocol.EncodeTaskCreateWithCorrelation(0, "barrier", "", 1, 4), 0)
			if got := mustReadProtocolMessage(t, peer); got.Opcode != protocol.S_TaskCreated {
				t.Fatalf("extra event before barrier: %+v", got)
			}
			writeOperationTrace(t, "guarded-"+phase, []int{recovered.History, recovered.Receipts, int(msg.Opcode), final.History, final.Receipts})
		})
	}
}

func TestOperationCrashAtCommitBoundary(t *testing.T) {
	lib := buildCommitFault(t)
	for _, tc := range []struct {
		name, phase                                                string
		key                                                        byte
		recovered, recoveredReceipts, final, finalReceipts, replay int
	}{
		{"before", "before", 1, 0, 0, 1, 1, 0},
		{"after", "after", 1, 1, 1, 1, 1, 1},
		{"legacy", "after", 0, 1, 0, 2, 0, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			path := operationDB(dir)
			arm, reached := filepath.Join(dir, "arm"), filepath.Join(dir, "reached")
			env := map[string]string{
				"NRC_THREAD_COUNT": "1", "LD_PRELOAD": lib, "NRC_TEST_COMMIT_KIND": "operation",
				"NRC_TEST_COMMIT_DB": path, "NRC_TEST_COMMIT_ARM": arm, "NRC_TEST_COMMIT_REACHED": reached,
			}
			trace := tc.name == "after" && os.Getenv("NRC_OPERATION_TRACE_DIR") != ""
			lookup := filepath.Join(dir, "lookup.so")
			log := filepath.Join(dir, "lookup.jsonl")
			if trace {
				build := exec.Command("cc", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror", "-o", lookup,
					filepath.Join(repoRootFromThisFile(t), "test/model_check/asset_recovery/lookup.c"), "-ldl", "-lsqlite3")
				if out, err := build.CombinedOutput(); err != nil {
					t.Fatalf("lookup probe: %v\n%s", err, out)
				}
				env["LD_PRELOAD"] += ":" + lookup
				env["NRC_LOOKUP_TRACE"] = log
			}
			server := startServerInWorkDirWithEnv(t, dir, env)
			t.Cleanup(func() { server.killAndWait(t) })
			c := operationWriter(t)
			preview := mustNotePreviewJSON(t, "commit candidate", "")
			create := func(correlation uint32) {
				sendOperation(t, c, protocol.C_CreateAsset, protocol.EncodeCreateAssetWithCorrelation(0, protocol.AssetTypeNote, protocol.ParentTypeNone, 0, preview, "operation candidate", correlation), tc.key)
			}
			if err := os.WriteFile(arm, []byte(tc.phase), 0600); err != nil {
				t.Fatal(err)
			}
			create(101)
			waitForCommitBoundary(t, reached, tc.phase)
			var committed operationState
			if trace {
				committed = readOperationState(t, path, "1")
			}
			server.killAndWait(t)
			if msg, err := readFaultCampaignMessage(c); !websocket.IsCloseError(err, websocket.CloseAbnormalClosure) {
				t.Fatalf("expected lost reply at COMMIT, got %+v, %v", msg, err)
			}
			restart := map[string]string{"NRC_THREAD_COUNT": "1"}
			if trace {
				restart["LD_PRELOAD"], restart["NRC_LOOKUP_TRACE"] = lookup, log
			}
			server = startServerInWorkDirWithEnv(t, dir, restart)
			c = operationWriter(t)
			const effect = `NOT EXISTS (SELECT 1 FROM assets WHERE asset_type<>5 OR parent_type<>0 OR payload<>CAST('operation candidate' AS BLOB))`
			recovered := readOperationState(t, path, effect)
			if recovered.Assets != tc.recovered || recovered.History != tc.recovered || recovered.Receipts != tc.recoveredReceipts {
				t.Fatalf("recovered: %+v", recovered)
			}
			create(102)
			msg := mustReadProtocolMessage(t, c)
			var id uint64
			replay := 0
			switch msg.Opcode {
			case protocol.S_OperationReplay:
				r, err := protocol.DecodeOperationReplay(msg.Data)
				if err != nil || r.Opcode != protocol.C_CreateAsset || r.CorrelationID != 102 {
					t.Fatalf("replay: %+v, %v", r, err)
				}
				id, replay = r.EntityID, 1
			case protocol.S_AssetCreated:
				r, err := protocol.DecodeAssetCreated(msg.Data)
				if err != nil || r.CorrelationID != 102 || r.Asset.Preview != preview {
					t.Fatalf("create: %+v, %v", r, err)
				}
				id = r.Asset.AssetID
			default:
				t.Fatalf("unexpected reply: %+v", msg)
			}
			final := readOperationState(t, path, effect)
			if replay != tc.replay || id != uint64(tc.final) || final.Assets != tc.final || final.History != tc.final || final.Receipts != tc.finalReceipts || (replay == 1 && recovered != final) {
				t.Fatalf("id=%d replay=%d final=%+v", id, replay, final)
			}
			if trace {
				data, err := os.ReadFile(log)
				if err != nil || committed != recovered {
					t.Fatalf("lookup log: %v, committed=%+v recovered=%+v", err, committed, recovered)
				}
				var miss, hit []int
				decoder := json.NewDecoder(bytes.NewReader(data))
				if decoder.Decode(&miss) != nil || decoder.Decode(&hit) != nil || decoder.Decode(new(any)) != io.EOF {
					t.Fatalf("expected two receipt lookups, got %s", data)
				}
				writeOperationTrace(t, "steps", [][]int{miss, {committed.Assets, committed.History, committed.Receipts},
					{recovered.Assets, recovered.Receipts, recovered.History}, hit, {final.Assets, final.History, final.Receipts}, {replay, int(id)}})
			}
			writeOperationTrace(t, tc.name, map[string]int{
				"recovered": recovered.Assets, "recovered_receipts": recovered.Receipts,
				"final": final.Assets, "final_receipts": final.Receipts, "history": final.History,
				"id": int(id), "replay": replay,
			})
		})
	}
}

func TestOperationRetriesAndConflicts(t *testing.T) {
	t.Run("acknowledged", func(t *testing.T) { checkOperationRetries(t, false) })
	if os.Getenv("NRC_OPERATION_TRACE_DIR") != "" {
		t.Run("lost_replies", func(t *testing.T) { checkOperationRetries(t, true) })
	}
}

func checkOperationRetries(t *testing.T, crash bool) {
	dir := t.TempDir()
	path := operationDB(dir)
	arm, reached := filepath.Join(dir, "arm"), filepath.Join(dir, "reached")
	var env map[string]string
	if crash {
		env = map[string]string{"NRC_THREAD_COUNT": "1", "LD_PRELOAD": buildCommitFault(t), "NRC_TEST_COMMIT_KIND": "receipt",
			"NRC_TEST_COMMIT_DB": path, "NRC_TEST_COMMIT_ARM": arm, "NRC_TEST_COMMIT_REACHED": reached}
	}
	server := startServerInWorkDirWithEnv(t, dir, env)
	t.Cleanup(func() { server.killAndWait(t) })
	c := operationWriter(t)
	loseReply := func(op uint16, body []byte, key byte) {
		t.Helper()
		if err := os.WriteFile(arm, []byte(fmt.Sprintf("%dafter", key)), 0600); err != nil {
			t.Fatal(err)
		}
		sendOperation(t, c, op, body, key)
		waitForCommitBoundary(t, reached, "after")
		server.killAndWait(t)
		if msg, err := readFaultCampaignMessage(c); !websocket.IsCloseError(err, websocket.CloseAbnormalClosure) {
			t.Fatalf("opcode %d: expected lost reply, got %+v, %v", op, msg, err)
		}
		if err := os.Remove(reached); err != nil {
			t.Fatal(err)
		}
		server = startServerInWorkDirWithEnv(t, dir, env)
		c = operationWriter(t)
	}
	encode := func(body []byte, err error) []byte {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
		return body
	}
	// One keyed transaction seeds both a target and a live alternative for
	// each delete. A changed delete cannot fail merely because its target is gone.
	task := func(title string) []byte {
		return encode(protocol.EncodeTransactionTaskCreate(protocol.TransactionTaskCreate{Title: title, BlockedBy: protocol.Existing(protocol.TransactionEntityTask, 0)}))
	}
	batch := func(corr uint32, title string) []byte {
		note := encode(protocol.EncodeTransactionAssetCreate(protocol.TransactionAssetCreate{AssetType: protocol.AssetTypeNote, Preview: []byte(mustNotePreviewJSON(t, title, ""))}))
		edge := encode(protocol.EncodeTransactionEdgeCreate(protocol.TransactionEdgeCreate{Source: protocol.CreatedBy(protocol.TransactionEntityTask, 0), Target: protocol.CreatedBy(protocol.TransactionEntityAsset, 2), Relation: protocol.RelationRelatedTo}))
		return encode(protocol.EncodeApplyTransaction(corr, []protocol.TransactionOperation{
			{Type: protocol.TransactionOpTaskCreate, Body: task("control")},
			{Type: protocol.TransactionOpTaskCreate, Body: task("target")},
			{Type: protocol.TransactionOpAssetCreate, Body: note},
			{Type: protocol.TransactionOpEdgeCreate, Body: edge},
		}))
	}
	want := []protocol.TransactionOperationResult{
		{Type: protocol.TransactionOpTaskCreate, EntityID: 1}, {Type: protocol.TransactionOpTaskCreate, EntityID: 2},
		{Type: protocol.TransactionOpAssetCreate, EntityID: 1}, {Type: protocol.TransactionOpEdgeCreate, EntityID: 1},
	}
	var committed operationState
	var observations [][]int
	observe := func(op uint16, state operationState, ids ...int) {
		if crash {
			observations = append(observations, append([]int{int(op), state.Tasks, state.Assets, state.Edges, state.History, state.Receipts}, ids...))
		}
	}
	// A rejection after staging the first write must leave the key available.
	missing := encode(protocol.EncodeTransactionDelete(protocol.TransactionDelete{Entity: protocol.Existing(protocol.TransactionEntityTask, 99)}, protocol.TransactionEntityTask))
	rejected := encode(protocol.EncodeApplyTransaction(100, []protocol.TransactionOperation{
		{Type: protocol.TransactionOpTaskCreate, Body: task("rolled back")},
		{Type: protocol.TransactionOpTaskDelete, Body: missing},
	}))
	sendOperation(t, c, protocol.C_ApplyTransaction, rejected, 1)
	failure, err := protocol.DecodeTransactionResult(mustReadUntilOpcode(t, c, protocol.S_TransactionResult, 12))
	if err != nil || failure.CorrelationID != 100 || failure.Status != protocol.TransactionStatusRejected || failure.FailedOperation != 1 {
		t.Fatalf("rejection: %+v, %v", failure, err)
	}
	if got := readOperationState(t, path, "1"); got.Receipts != 0 || got.Tasks != 0 || got.History != 0 {
		t.Fatalf("rejected batch persisted: %+v", got)
	}
	if crash {
		loseReply(protocol.C_ApplyTransaction, batch(99, "control"), 1)
		committed = readOperationState(t, path, "1")
		observe(protocol.C_ApplyTransaction, committed)
	}
	for _, corr := range []uint32{101, 102} {
		sendOperation(t, c, protocol.C_ApplyTransaction, batch(corr, "control"), 1)
		r, err := protocol.DecodeTransactionResult(mustReadUntilOpcode(t, c, protocol.S_TransactionResult, 12))
		if err != nil || r.CorrelationID != corr || r.Status != protocol.TransactionStatusCommitted || r.FailedOperation != protocol.TransactionFailedNone || !slices.Equal(r.Results, want) {
			t.Fatalf("transaction %d: %+v, %v", corr, r, err)
		}
		state := readOperationState(t, path, `EXISTS (SELECT 1 FROM edges JOIN tasks ON tasks.id=source_id JOIN assets ON assets.id=target_id WHERE title=CAST('control' AS BLOB) AND asset_type=5)`)
		if state.Tasks != 2 || state.Assets != 1 || state.Edges != 1 || state.History != 4 || state.Receipts != 1 || ((crash || corr == 102) && state != committed) {
			t.Fatalf("transaction state: %+v", state)
		}
		ids := make([]int, len(r.Results))
		for i, item := range r.Results {
			ids[i] = int(item.EntityID)
		}
		observe(protocol.C_ApplyTransaction, state, ids...)
		committed = state
	}
	sendOperation(t, c, protocol.C_ApplyTransaction, batch(103, "changed"), 1)
	mustReadErrorResponse(t, c, protocol.C_ApplyTransaction, 103)
	if got := readOperationState(t, path, "1"); got != committed {
		t.Fatalf("conflict changed transaction state: %+v", got)
	}

	// Each step creates or mutates entity 2 in its domain, leaving entity 1 intact.
	step := func(op, reply uint16, body func(uint32) []byte, conflict []byte, effect string, tasks, assets, edges int) {
		t.Helper()
		key := byte(committed.Receipts + 1)
		if crash {
			loseReply(op, body(201), key)
		} else {
			sendOperation(t, c, op, body(201), key)
			data := mustReadUntilOpcode(t, c, reply, 12)
			if len(data) < 4 || binary.BigEndian.Uint32(data[len(data)-4:]) != 201 {
				t.Fatalf("opcode %d: wrong initial correlation: %x", op, data)
			}
		}
		state := readOperationState(t, path, effect)
		if state.Tasks != tasks || state.Assets != assets || state.Edges != edges || state.History != committed.History+1 || state.Receipts != committed.Receipts+1 {
			t.Fatalf("opcode %d: %+v", op, state)
		}
		observe(op, state)
		sendOperation(t, c, op, body(202), key)
		r, err := protocol.DecodeOperationReplay(mustReadUntilOpcode(t, c, protocol.S_OperationReplay, 12))
		if err != nil || r.Opcode != op || r.EntityID != 2 || r.CorrelationID != 202 {
			t.Fatalf("opcode %d replay: %+v, %v", op, r, err)
		}
		if crash {
			observe(r.Opcode, readOperationState(t, path, effect), int(r.EntityID))
		}
		sendOperation(t, c, op, conflict, key)
		mustReadErrorResponse(t, c, op, 203)
		if got := readOperationState(t, path, effect); got != state {
			t.Fatalf("opcode %d: replay or conflict changed state: %+v", op, got)
		}
		committed = state
	}
	comment := func(corr uint32, text string) []byte {
		return protocol.EncodeCreateAssetWithCorrelation(0, protocol.AssetTypeComment, protocol.ParentTypeTask, 2, "comment", text, corr)
	}
	step(protocol.C_CreateAsset, protocol.S_AssetCreated, func(c uint32) []byte { return comment(c, "first") }, comment(203, "other"),
		`EXISTS (SELECT 1 FROM assets WHERE asset_type=1 AND parent_type=1 AND id=parent_id AND payload=CAST('first' AS BLOB))`, 2, 2, 1)
	edge := func(corr uint32, target uint64) []byte {
		return protocol.EncodeCreateEdgeWithCorrelation(0, protocol.TargetTypeTask, 2, protocol.TargetTypeAsset, target, protocol.RelationRelatedTo, corr)
	}
	step(protocol.C_CreateEdge, protocol.S_EdgeCreated, func(c uint32) []byte { return edge(c, 2) }, edge(203, 1),
		`EXISTS (SELECT 1 FROM edges WHERE id=x'0000000000000002' AND source_id=id AND target_id=id)`, 2, 2, 2)
	step(protocol.C_DeleteEdge, protocol.S_EdgeDeleted, func(c uint32) []byte { return protocol.EncodeDeleteEdgeWithCorrelation(0, 2, c) }, protocol.EncodeDeleteEdgeWithCorrelation(0, 1, 203),
		`NOT EXISTS (SELECT 1 FROM edges WHERE id=x'0000000000000002')`, 2, 2, 1)
	update := func(corr uint32, text string) []byte {
		return protocol.EncodeUpdateAssetWithCorrelation(0, 2, "comment", text, corr)
	}
	step(protocol.C_UpdateAsset, protocol.S_AssetUpdated, func(c uint32) []byte { return update(c, "edited") }, update(203, "other"),
		`EXISTS (SELECT 1 FROM assets WHERE id=x'0000000000000002' AND payload=CAST('edited' AS BLOB))`, 2, 2, 1)
	step(protocol.C_DeleteAsset, protocol.S_AssetDeleted, func(c uint32) []byte { return protocol.EncodeDeleteAssetWithCorrelation(0, 2, c) }, protocol.EncodeDeleteAssetWithCorrelation(0, 1, 203),
		`NOT EXISTS (SELECT 1 FROM assets WHERE id=x'0000000000000002')`, 2, 1, 1)
	edit := func(corr uint32, title string) []byte {
		return protocol.EncodeTaskUpdateWithCorrelation(0, 2, title, "", int32(protocol.TaskStatusTodo), 1, 0, corr)
	}
	step(protocol.C_UpdateTask, protocol.S_TaskUpdated, func(c uint32) []byte { return edit(c, "updated") }, edit(203, "other"),
		`EXISTS (SELECT 1 FROM tasks WHERE id=x'0000000000000002' AND title=CAST('updated' AS BLOB) AND status=1)`, 2, 1, 1)
	step(protocol.C_MoveTask, protocol.S_TaskMoved, func(c uint32) []byte {
		return protocol.EncodeTaskMoveWithCorrelation(0, 2, protocol.TaskStatusInProgress, 1, c)
	}, protocol.EncodeTaskMoveWithCorrelation(0, 2, protocol.TaskStatusDone, 1, 203),
		`EXISTS (SELECT 1 FROM tasks WHERE id=x'0000000000000002' AND status=2 AND order_index=1)`, 2, 1, 1)
	step(protocol.C_DeleteTask, protocol.S_TaskDeleted, func(c uint32) []byte { return protocol.EncodeTaskDeleteWithCorrelation(0, 2, c) }, protocol.EncodeTaskDeleteWithCorrelation(0, 1, 203),
		`NOT EXISTS (SELECT 1 FROM tasks WHERE id=x'0000000000000002')`, 1, 1, 1)
	// Both the comment and its parent are gone. Do not execute the creation again.
	sendOperation(t, c, protocol.C_CreateAsset, comment(301, "first"), 2)
	replay, err := protocol.DecodeOperationReplay(mustReadUntilOpcode(t, c, protocol.S_OperationReplay, 12))
	if err != nil || replay.EntityID != 2 || replay.CorrelationID != 301 || readOperationState(t, path, "1") != committed {
		t.Fatalf("late replay: %+v, %v", replay, err)
	}
	if crash {
		observe(replay.Opcode, readOperationState(t, path, "1"), int(replay.EntityID))
		writeOperationTrace(t, "writes", observations)
	}
	// A second batch patches the surviving note and deletes its edge. A retry
	// must preserve the original result even though the edge no longer exists.
	patch := encode(protocol.EncodeTransactionAssetPatch(protocol.TransactionAssetPatch{
		Asset: protocol.Existing(protocol.TransactionEntityAsset, 1), Present: 2, Payload: []byte("edited"), PayloadRawLen: 6,
	}))
	del := encode(protocol.EncodeTransactionDelete(protocol.TransactionDelete{Entity: protocol.Existing(protocol.TransactionEntityEdge, 1)}, protocol.TransactionEntityEdge))
	changes := []protocol.TransactionOperation{{Type: protocol.TransactionOpAssetPatch, Body: patch}, {Type: protocol.TransactionOpEdgeDelete, Body: del}}
	for _, corr := range []uint32{401, 402} {
		sendOperation(t, c, protocol.C_ApplyTransaction, encode(protocol.EncodeApplyTransaction(corr, changes)), 10)
		result, err := protocol.DecodeTransactionResult(mustReadUntilOpcode(t, c, protocol.S_TransactionResult, 12))
		if err != nil || result.CorrelationID != corr || result.Status != protocol.TransactionStatusCommitted || len(result.Results) != len(changes) {
			t.Fatalf("patch/delete: %+v, %v", result, err)
		}
		for i, item := range result.Results {
			if item.Type != changes[i].Type || item.EntityID != 1 {
				t.Fatalf("result %d: %+v", i, item)
			}
		}
		state := readOperationState(t, path, `EXISTS (SELECT 1 FROM assets WHERE id=x'0000000000000001' AND payload=CAST('edited' AS BLOB))`)
		if state.Edges != 0 || state.Receipts != 10 || (corr == 402 && state != committed) {
			t.Fatalf("patch/delete state: %+v", state)
		}
		committed = state
	}
}

func TestOperationPipelinedAndScoped(t *testing.T) {
	dir := t.TempDir()
	server := startServerInWorkDir(t, dir)
	t.Cleanup(func() { server.stop(t) })
	c := operationWriter(t)
	observer, err := dialNamedFaultCampaignClient(serverPort, operationWorkspace, "observer")
	if err != nil {
		t.Fatal(err)
	}
	defer observer.Close()
	mustSubscribeWorkspaceData(t, observer)
	preview := mustNotePreviewJSON(t, "same key", "")
	create := func(c *websocket.Conn, corr uint32) {
		attachment := protocol.Attachment{FileId: "file-73", Filename: "notes.txt", Size: 327, MimeType: "text/plain", UploadedAt: int64(corr)}
		body, err := protocol.EncodeCreateAssetWithAttachmentsAndCorrelation(0, protocol.AssetTypeNote, protocol.ParentTypeNone, 0, preview, "body", []protocol.Attachment{attachment}, corr)
		if err != nil {
			t.Fatal(err)
		}
		sendOperation(t, c, protocol.C_CreateAsset, body, 7)
	}
	create(c, 41)
	create(c, 42)
	first, err := protocol.DecodeAssetCreated(mustReadUntilOpcode(t, c, protocol.S_AssetCreated, 4))
	if err != nil || first.Asset.AssetID != 1 || first.CorrelationID != 41 {
		t.Fatalf("first: %+v, %v", first, err)
	}
	second, err := protocol.DecodeOperationReplay(mustReadUntilOpcode(t, c, protocol.S_OperationReplay, 4))
	if err != nil || second.EntityID != 1 || second.CorrelationID != 42 {
		t.Fatalf("second: %+v, %v", second, err)
	}
	sendOperation(t, c, protocol.C_DeleteAsset, protocol.EncodeDeleteAssetWithCorrelation(0, 1, 43), 7)
	mustReadErrorResponse(t, c, protocol.C_DeleteAsset, 43)
	other, err := dialNamedFaultCampaignClient(serverPort, operationWorkspace, "other")
	if err != nil {
		t.Fatal(err)
	}
	defer other.Close()
	create(other, 44)
	third, err := protocol.DecodeAssetCreated(mustReadUntilOpcode(t, other, protocol.S_AssetCreated, 4))
	if err != nil || third.Asset.AssetID != 2 || third.CorrelationID != 44 {
		t.Fatalf("other principal: %+v, %v", third, err)
	}
	// The second principal's create is the ordering barrier for the replay.
	for _, id := range []uint64{1, 2} {
		msg := mustReadProtocolMessage(t, observer)
		event, err := protocol.DecodeAssetCreated(msg.Data)
		if msg.Opcode != protocol.S_AssetCreated || err != nil || event.Asset.AssetID != id || event.CorrelationID != 0 {
			t.Fatalf("expected broadcast for asset %d, got %+v (%v)", id, msg, err)
		}
	}
	if got := readOperationState(t, operationDB(dir), `count(DISTINCT principal)=2 FROM operation_receipts`); got.Receipts != 2 || got.Assets != 2 || got.History != 2 {
		t.Fatalf("expected one write per principal: %+v", got)
	}
	// Sequential CLI asset.update uses one patch, not a full replacement.
	patch, err := protocol.EncodeTransactionAssetPatch(protocol.TransactionAssetPatch{
		Asset: protocol.Existing(protocol.TransactionEntityAsset, 1), Present: 2, Payload: []byte("new"), PayloadRawLen: 3,
	})
	if err != nil {
		t.Fatal(err)
	}
	for _, corr := range []uint32{45, 46} {
		body, err := protocol.EncodeApplyTransaction(corr, []protocol.TransactionOperation{{Type: protocol.TransactionOpAssetPatch, Body: patch}})
		if err != nil {
			t.Fatal(err)
		}
		sendOperation(t, c, protocol.C_ApplyTransaction, body, 8)
		ack, err := protocol.DecodeTransactionResult(mustReadUntilOpcode(t, c, protocol.S_TransactionResult, 4))
		if err != nil || ack.CorrelationID != corr || ack.Status != protocol.TransactionStatusCommitted {
			t.Fatalf("patch: %+v, %v", ack, err)
		}
		got := readOperationState(t, operationDB(dir), `count(*)=1 FROM assets a JOIN asset_attachments f ON f.asset_id=a.id WHERE a.id=x'0000000000000001' AND a.payload=CAST('new' AS BLOB) AND f.file_id=CAST('file-73' AS BLOB) AND f.uploaded_at=41`)
		if got.Receipts != 3 || got.History != 3 {
			t.Fatalf("patch duplicated: %+v", got)
		}
	}
}
