package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/gorilla/websocket"
	"github.com/heavyhorst/nrc/cli/pkg/output"
	p "github.com/heavyhorst/nrc/protocol-go"
)

func TestProjectCLI(t *testing.T) {
	var dials, writes atomic.Int32
	upgrader := websocket.Upgrader{}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		dials.Add(1)
		ws, err := upgrader.Upgrade(w, r, nil)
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
			var q p.CustomerProjectRequest
			if len(data) < 6 || binary.BigEndian.Uint16(data) != p.C_CustomerProject || json.Unmarshal(data[2:len(data)-4], &q) != nil {
				t.Errorf("invalid request: %x", data)
				return
			}
			id := binary.BigEndian.Uint32(data[len(data)-4:])
			frame := binary.BigEndian.AppendUint16(nil, p.S_CustomerProject)
			frame = binary.BigEndian.AppendUint32(frame, id)
			body := `{"status":"ok"}`
			switch q.Op {
			case "create":
				writes.Add(1)
				if q.Title == "disconnect" {
					return
				}
				origin := uint16(p.C_CustomerProject)
				if q.Title == "wrong-opcode" {
					origin = p.C_Review
				}
				if q.Title == "wrong-correlation" {
					id++
				}
				frame = binary.BigEndian.AppendUint16(nil, p.S_ErrorResponse)
				frame = binary.BigEndian.AppendUint16(frame, origin)
				frame = binary.BigEndian.AppendUint16(frame, uint16(len(p.DBWorkerOverloaded)))
				frame = append(frame, p.DBWorkerOverloaded...)
				frame = binary.BigEndian.AppendUint32(frame, id)
				body = ""
			case "task_get":
				body = `{"status":"ok","tasks":[{"id":"2","revision":"4","title":"old","status":2,"urgent":true,"tags":["web"],"assignee":"Ana","due_date":"2026-12-20","description":"original"}]}`
			case "task_update":
				writes.Add(1)
				if q.ProjectID != "1" || q.TaskID != "2" || q.IfRevision != "4" || q.Title != "new" || q.Urgent || q.Status != 2 || strings.Join(q.Tags, ",") != "web" || q.Assignee != "Ana" || q.DueDate != "2026-12-20" || q.Description != "original" {
					t.Errorf("incorrect replacement: %+v", q)
				}
				body = `{"status":"ok","id":"2"}`
			}
			if err := ws.WriteMessage(websocket.BinaryMessage, append(frame, body...)); err != nil {
				t.Error(err)
				return
			}
		}
	}))
	defer server.Close()
	_, run := commandCLI(t, "project", "ws"+strings.TrimPrefix(server.URL, "http"))
	run("", "invalid_argument", "task", "update", "1", "2", "--title=new", "--if-revision=")
	if dials.Load() != 0 {
		t.Fatal("empty revision dialed the server")
	}
	for _, title := range []string{"disconnect", "wrong-opcode", "wrong-correlation", "refused"} {
		code := "unexpected_response"
		if title == "refused" {
			code = p.DBWorkerOverloaded
		}
		before := writes.Load()
		var doc output.ErrorDocument
		data := run("", code, "create", "1", title)
		if json.Unmarshal(data, &doc) != nil || doc.Error.Retryable != (title == "refused") || writes.Load() != before+1 {
			t.Fatalf("%s: %s, wrote %d times", title, data, writes.Load()-before)
		}
	}
	before := writes.Load()
	run("", "server_error", "task", "update", "1", "2", "--title=new", "--if-revision=3")
	run("", "", "task", "update", "1", "2", "--title=new", "--urgent=false")
	if writes.Load() != before+1 {
		t.Fatal("expected only one revision-checked update")
	}
	for _, tc := range []struct{ args, key, field string }{
		{"group list 1", "groups", "active_count"}, {"links 1 review", "links", "task_count"},
		{"list", "projects", "company_id"}, {"task list 1", "tasks", "revision"}, {"task comments 1 2", "comments", "author"}, {"task files 1 2", "files", "filename"}, {"task links 1 2", "links", "kind"},
	} {
		args := strings.Fields(tc.args)
		b := run("", "", append(args, "--fields="+tc.field)...)
		if !bytes.Contains(b, []byte(`"`+tc.key+`":[]`)) {
			t.Fatalf("missing empty %s: %s", tc.key, b)
		}
		// status exists on the envelope but not on most rows; use a name absent on both.
		b = run("", "invalid_argument", append(args, "--fields=missing")...)
		if !bytes.Contains(b, []byte("unknown field")) {
			t.Fatalf("expected unknown field: %s", b)
		}
	}
}
