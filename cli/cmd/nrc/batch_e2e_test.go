package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"github.com/heavyhorst/nrc/cli/pkg/output"
	protocol "github.com/heavyhorst/nrc/protocol-go"
)

func TestGuardedMutationsCLI(t *testing.T) {
	const stamp = "9223372036854775807"
	cases := []struct {
		args   []string
		op     byte
		fields []byte
	}{
		{[]string{"task", "update", "42", "--title", "x", "--description=", "--status", "todo", "--priority", "0", "--assignee", " a ", "--project="}, protocol.TransactionOpTaskPatch, []byte{2, 143, 0, 1, 'x', 0, 0, 1, 0, 0, 1, 'a', 0, 0}},
		{[]string{"task", "delete", "42"}, protocol.TransactionOpTaskDelete, nil},
		{[]string{"asset", "update", "42", "p"}, protocol.TransactionOpAssetPatch, []byte{1, 0, 1, 'p'}},
		{[]string{"asset", "update", "42", "p", ""}, protocol.TransactionOpAssetPatch, []byte{3, 0, 1, 'p', 0, 0, 0, 0, 0, 0, 0}},
		{[]string{"asset", "delete", "42"}, protocol.TransactionOpAssetDelete, nil},
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ws, err := (&websocket.Upgrader{}).Upgrade(w, r, nil)
		if err != nil {
			t.Error(err)
			return
		}
		defer ws.Close()
		_, data, err := ws.ReadMessage()
		if err != nil || len(data) < 62 || binary.BigEndian.Uint16(data) != protocol.C_Operation || binary.BigEndian.Uint16(data[18:]) != protocol.C_ApplyTransaction || binary.BigEndian.Uint64(data[2:]) != 0 {
			t.Errorf("unexpected write: %x (%v)", data, err)
			return
		}
		key := binary.BigEndian.Uint64(data[10:])
		if key == 0 || key > uint64(2*len(cases)) {
			t.Errorf("wrong operation ID: %d", key)
			return
		}
		c := cases[(key-1)/2]
		body := data[20:]
		if binary.BigEndian.Uint16(body[2:]) != 1 || binary.BigEndian.Uint32(body[4:]) != 1 || body[8] != c.op || binary.BigEndian.Uint64(body[26:]) != 42 || binary.BigEndian.Uint64(body[34:]) != 9223372036854775807 || !bytes.Equal(body[42:], c.fields) {
			t.Errorf("wrong transaction: %x", body)
			return
		}
		reply := binary.BigEndian.AppendUint16(nil, protocol.S_TransactionResult)
		if key%2 == 0 {
			reply = append(reply, 1, 1, 0, 0, 0, 1, 0, 0, 0, 0)
		} else {
			reply = append(reply, 1, 0, 0, 0, 0, 1, 255, 255, 0, 1, c.op, 0)
			reply = binary.BigEndian.AppendUint64(reply, 42)
		}
		if err := ws.WriteMessage(websocket.BinaryMessage, reply); err != nil {
			t.Error(err)
		}
	}))
	defer server.Close()
	dir, task := commandCLI(t, "task", "ws"+strings.TrimPrefix(server.URL, "http"))
	for _, value := range []string{"", "0", "-1", "9223372036854775808", "bad"} {
		task("", "invalid_argument", "delete", "42", "--if-updated-at="+value)
	}
	task("", "invalid_argument", "move", "42", "done", "--if-updated-at", stamp)
	task("", "invalid_argument", "update", "42", "--blk", "18446744073709551615", "--if-updated-at", stamp)
	if out := task("", "invalid_argument", "update", "42", "--attach", "file", "--if-updated-at", stamp); !bytes.Contains(out, []byte("--attach")) {
		t.Fatalf("attachment diagnostic: %s", out)
	}
	for i, c := range cases {
		for j := 0; j < 2; j++ {
			args := append(c.args, "--if-updated-at", stamp, "--operation-id", fmt.Sprintf("%032x", 2*i+j+1))
			cmd := exec.Command(filepath.Join(dir, "nrc"), args...)
			var stderr bytes.Buffer
			cmd.Stderr = &stderr
			out, err := cmd.Output()
			if j == 1 {
				if err == nil || len(out) != 0 || !strings.Contains(stderr.String(), `"code":"transaction_rejected"`) {
					t.Fatalf("%v: expected rejection, got %v %s %s", args, err, out, &stderr)
				}
				continue
			}
			var got output.MutationResult
			if err != nil || json.Unmarshal(out, &got) != nil || got.ID != 42 || got.Operation != args[1]+"d" || got.ResourceType != args[0] {
				t.Fatalf("%v: %v %s %s", args, err, out, &stderr)
			}
		}
	}
}

func TestAssetBatchAcknowledgements(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ws, err := (&websocket.Upgrader{}).Upgrade(w, r, nil)
		if err != nil {
			t.Error(err)
			return
		}
		defer ws.Close()
		for {
			_, data, err := ws.ReadMessage()
			if err != nil {
				return
			}
			if len(data) < 20 || binary.BigEndian.Uint16(data) != protocol.C_Operation {
				t.Errorf("missing operation envelope: %x", data)
				return
			}
			op, body := binary.BigEndian.Uint16(data[18:]), data[20:]
			var reply []byte
			switch op {
			case protocol.C_CreateAsset, protocol.C_UpdateAsset:
				// An existing agenda was updated. For direct updates, deliberately
				// return the wrong ID. Non-agenda creates must not accept upserts.
				corr := binary.BigEndian.Uint32(body[len(body)-4:])
				reply = binary.BigEndian.AppendUint16(nil, protocol.S_AssetUpdated)
				reply = binary.BigEndian.AppendUint16(reply, protocol.AssetTypeAgenda)
				reply = binary.BigEndian.AppendUint64(reply, 42)
				reply = append(reply, make([]byte, 47)...)
				reply = binary.BigEndian.AppendUint32(reply, corr)
			case protocol.C_CreateEdge:
				if binary.BigEndian.Uint64(body[10:]) != 42 {
					t.Error("wrong agenda reference")
				}
				reply = binary.BigEndian.AppendUint16(nil, protocol.S_OperationReplay)
				reply = binary.BigEndian.AppendUint16(reply, op)
				reply = binary.BigEndian.AppendUint64(reply, 43)
				reply = binary.BigEndian.AppendUint32(reply, 2)
			case protocol.C_ApplyTransaction:
				// Only a patch preserves existing attachments. Check the actual
				// request mask and complete field bytes, including a deliberate clear.
				corr := binary.BigEndian.Uint32(body[4:])
				want := map[uint32][]byte{3: {1, 0, 1, 'p'}, 4: {2, 0, 0, 0, 0, 0, 0, 0}, 5: {3, 0, 1, 'p', 0, 0, 0, 0, 1, 0, 1, 'c'}}
				if len(body) < 43 || binary.BigEndian.Uint16(body[2:]) != 1 || body[8] != protocol.TransactionOpAssetPatch || binary.BigEndian.Uint64(body[26:]) != 42 || !bytes.Equal(body[42:], want[corr]) || uint32(data[17]) != corr {
					t.Errorf("wrong keyed asset patch: %x", data)
					return
				}
				reply = binary.BigEndian.AppendUint16(nil, protocol.S_TransactionResult)
				reply = binary.BigEndian.AppendUint32(append(reply, 1, 0), corr)
				reply = append(reply, 255, 255, 0, 1, protocol.TransactionOpAssetPatch, 0)
				reply = binary.BigEndian.AppendUint64(reply, 42)
			case protocol.C_DeleteAsset:
				reply = binary.BigEndian.AppendUint16(nil, protocol.S_AssetDeleted)
				reply = append(reply, body...)
				reply[len(reply)-1]++ // wrong correlation
			default:
				t.Errorf("unexpected operation %d", op)
				return
			}
			if err := ws.WriteMessage(websocket.BinaryMessage, reply); err != nil {
				t.Error(err)
			}
		}
	}))
	defer server.Close()
	dir, run := commandCLI(t, "batch", "ws"+strings.TrimPrefix(server.URL, "http"))
	run(`{"operation_id":null,"operations":[{"op":"task.create","title":"x"}]}`, "invalid_argument", "apply", "--atomic")
	run(`{"operations":[{"op":"asset.delete","id":42},{"op":"task.create","title":"x","operation_id":null}]}`, "invalid_argument", "apply")
	data := run(`{"operations":[
		{"op":"asset.create","asset_type":4,"ref":"agenda"},
		{"op":"edge.create","source_type":"asset","source_ref":"agenda","target_type":"task","target_id":7,"relation":"references"},
		{"op":"asset.update","id":42,"preview":"p","operation_id":"00000000000000000000000000000003"},
		{"op":"asset.update","id":42,"content":"","operation_id":"00000000000000000000000000000004"},
		{"op":"asset.update","id":42,"preview":"p","content":"c","operation_id":"00000000000000000000000000000005"}
	]}`, "", "apply")
	var got batchEnvelope
	if json.Unmarshal(data, &got) != nil || len(got.Results) != 5 || got.Results[0].ID != 42 || got.Results[4].ID != 42 {
		t.Fatalf("batch: %s", data)
	}
	for _, args := range [][]string{{"create", "x", "--type", "agenda"}, {"create", "x", "--type", "comment"}, {"update", "41", "p"}, {"delete", "42"}} {
		out, err := exec.Command(filepath.Join(dir, "nrc"), append([]string{"asset"}, args...)...).CombinedOutput()
		if args[len(args)-1] == "agenda" {
			if err != nil || !bytes.Contains(out, []byte(`"id":42`)) {
				t.Fatalf("direct agenda: %s", out)
			}
		} else if err == nil || !bytes.Contains(out, []byte("unexpected_response")) {
			t.Fatalf("%v: %s", args, out)
		}
	}
}

func TestOperationReplayCLI(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ws, err := (&websocket.Upgrader{}).Upgrade(w, r, nil)
		if err != nil {
			t.Error(err)
			return
		}
		defer ws.Close()
		for {
			_, data, err := ws.ReadMessage()
			if err != nil {
				return
			}
			if len(data) < 20 || binary.BigEndian.Uint16(data) != protocol.C_Operation || !bytes.Equal(data[2:17], make([]byte, 15)) {
				t.Errorf("unexpected envelope %x", data)
				return
			}
			op := binary.BigEndian.Uint16(data[18:])
			key := data[17]
			id, correlation := uint64(42), uint32(key)
			switch op {
			case protocol.C_CreateAsset:
				if key != 1 || binary.BigEndian.Uint16(data[28:]) != protocol.AssetTypeComment {
					t.Error("wrong comment request")
				}
			case protocol.C_CreateEdge:
				if key != 2 || binary.BigEndian.Uint64(data[30:]) != 42 {
					t.Error("lost replayed source ID")
				}
				id = 43
			case protocol.C_ApplyTransaction:
				if key != 3 || binary.BigEndian.Uint32(data[24:]) != 1 {
					t.Error("wrong transaction key or correlation")
				}
				wire := binary.BigEndian.AppendUint16(nil, protocol.S_TransactionResult)
				wire = append(wire, 1, 0, 0, 0, 0, 1, 255, 255, 0, 1, protocol.TransactionOpTaskCreate, 0)
				if err := ws.WriteMessage(websocket.BinaryMessage, binary.BigEndian.AppendUint64(wire, 44)); err != nil {
					t.Error(err)
				}
				continue
			case protocol.C_DeleteAsset:
				correlation = 0
				switch key {
				case 4:
				case 5:
					correlation++
				case 6:
					op = protocol.C_DeleteTask
				case 7:
					id++
				default:
					t.Errorf("wrong delete ID %d", key)
				}
			default:
				t.Errorf("unexpected inner opcode %d", op)
				return
			}
			wire := binary.BigEndian.AppendUint16(nil, protocol.S_OperationReplay)
			wire = binary.BigEndian.AppendUint16(wire, op)
			wire = binary.BigEndian.AppendUint64(wire, id)
			if err := ws.WriteMessage(websocket.BinaryMessage, binary.BigEndian.AppendUint32(wire, correlation)); err != nil {
				t.Error(err)
			}
		}
	}))
	defer server.Close()
	dir, run := commandCLI(t, "batch", "ws"+strings.TrimPrefix(server.URL, "http"))
	seq := `{"operations":[{"op":"asset.create","asset_type":1,"parent_type":"task","parent_id":7,"content":"hello","ref":"comment","operation_id":"00000000000000000000000000000001"},{"op":"edge.create","source_type":"asset","source_ref":"comment","target_type":"task","target_id":7,"relation":"references","operation_id":"00000000000000000000000000000002"}]}`
	for range 2 {
		var got batchEnvelope
		data := run(seq, "", "apply")
		if json.Unmarshal(data, &got) != nil || len(got.Results) != 2 || !got.Results[0].OK || got.Results[0].ID != 42 || !got.Results[1].OK || got.Results[1].ID != 43 || got.Results[1].Resource != nil {
			t.Fatalf("sequential: %s", data)
		}
	}
	const doc = `{"operations":[{"op":"task.create","title":"x","ref":"a"}]}`
	const key = "00000000000000000000000000000003"
	run(doc, "invalid_argument", "apply", "--operation-id", key)
	for _, data := range [][]byte{run(doc, "", "apply", "--atomic", "--operation-id", key), run(`{"operation_id":"`+key+`",`+doc[1:], "", "apply", "--atomic")} {
		var got batchEnvelope
		if json.Unmarshal(data, &got) != nil || got.Committed == nil || !*got.Committed || got.Refs["a"] != 44 {
			t.Fatalf("atomic: %s", data)
		}
	}
	for key := 4; key <= 7; key++ {
		data, err := exec.Command(filepath.Join(dir, "nrc"), "asset", "delete", "42", "--operation-id", fmt.Sprintf("%032x", key)).CombinedOutput()
		if key == 4 {
			if err != nil || !bytes.Contains(data, []byte(`"operation":"committed"`)) || !bytes.Contains(data, []byte(`"id":42`)) || bytes.Contains(data, []byte(`"resource":`)) {
				t.Fatalf("receipt: %s %v", data, err)
			}
		} else if err == nil || !bytes.Contains(data, []byte("unexpected_response")) {
			t.Fatalf("accepted mismatched replay: %s", data)
		}
	}
}

// Uses the disposable server from test/customer-workspace-dev.mjs.
func TestAtomicNoteContentPreviewEndToEnd(t *testing.T) {
	url := os.Getenv("NRC_CUSTOMER_CLI_TEST_URL")
	if url == "" {
		t.Skip("requires disposable customer fixture")
	}
	dir := t.TempDir()
	binary := filepath.Join(dir, "nrc")
	if b, err := exec.Command("go", "build", "-o", binary, ".").CombinedOutput(); err != nil {
		t.Fatalf("build: %v %s", err, b)
	}
	configDir := filepath.Join(dir, ".config", "nrc")
	if err := os.MkdirAll(configDir, 0700); err != nil {
		t.Fatal(err)
	}
	config := fmt.Sprintf("server: %q\nworkspace_id: cli-batch-%d\n", strings.TrimRight(url, "/")+"/", time.Now().UnixNano())
	if err := os.WriteFile(filepath.Join(configDir, "config.yaml"), []byte(config), 0600); err != nil {
		t.Fatal(err)
	}
	run := func(args ...string) map[string]json.RawMessage {
		t.Helper()
		cmd := exec.Command(binary, args...)
		cmd.Env = append(os.Environ(), "HOME="+dir)
		b, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("%v: %v %s", args, err, b)
		}
		var result map[string]json.RawMessage
		if err := json.Unmarshal(b, &result); err != nil {
			t.Fatalf("decode: %v %s", err, b)
		}
		return result
	}
	for _, format := range []string{"markdown", "html"} {
		t.Run(format, func(t *testing.T) {
			created := run("note", "create", "Stable title", "--content", "Old text", "--format", format, "--project", "test/project", "--tag", "search")
			id := string(created["id"])
			content := "New body"
			if format == "html" {
				content = "<p>New <b>body</b></p>"
			}
			for _, tc := range []struct{ op, content, explicit, want string }{
				{"note.update", content, "", "New body"},
				{"note.update", "", "", ""},
				{"note.update", "Custom body", `{"title":"Custom","teaser":"Intentional preview"}`, "Intentional preview"},
				{"asset.update", "Raw body", "", "Intentional preview"},
			} {
				before := run("note", "get", id, "--related=false")
				op := map[string]any{"op": tc.op, "id": json.RawMessage(id), "content": tc.content, "if_updated_at": before["updated_at"]}
				if tc.explicit != "" {
					op["preview"] = tc.explicit
				}
				b, err := json.Marshal(map[string]any{"operations": []any{op}})
				if err != nil {
					t.Fatal(err)
				}
				path := filepath.Join(dir, "batch.json")
				if err := os.WriteFile(path, b, 0600); err != nil {
					t.Fatal(err)
				}
				result := run("batch", "apply", "--atomic", "--input", path)
				if string(result["committed"]) != "true" {
					t.Fatalf("not committed: %s", result)
				}
				asset := run("asset", "get", id)
				var preview string
				if err := json.Unmarshal(asset["preview"], &preview); err != nil {
					t.Fatal(err)
				}
				var meta notePreview
				if err := json.Unmarshal([]byte(preview), &meta); err != nil || meta.Teaser != tc.want {
					t.Fatalf("preview = %s, want teaser %q: %v", preview, tc.want, err)
				}
				if tc.want != "Intentional preview" && (meta.Title != "Stable title" || meta.Project != "test/project" || meta.Format != format || strings.Join(meta.Tags, ",") != "search") {
					t.Fatalf("metadata lost: %s", preview)
				}
				after := run("note", "get", id, "--related=false")
				var got string
				if err := json.Unmarshal(after["content"], &got); err != nil || got != tc.content {
					t.Fatalf("content = %q, want %q: %v", got, tc.content, err)
				}
			}
		})
	}
}
