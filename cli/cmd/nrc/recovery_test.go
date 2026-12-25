package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/gorilla/websocket"
	"github.com/heavyhorst/nrc/cli/pkg/config"
	protocol "github.com/heavyhorst/nrc/protocol-go"
)

func TestRecoveryCommands(t *testing.T) {
	const id = "0123456789abcdef0123456789abcdef"
	scope := strings.Repeat("a", 64)
	var posts, writes atomic.Int32
	var missing atomic.Bool
	frames := make(chan []byte, 4)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodHead && strings.HasPrefix(r.URL.Path, "/files/att_") {
			w.Header().Set("Content-Length", "3")
			return
		}
		if r.URL.Path == "/upload" {
			if r.Header.Get("X-NRC-If-Recovery-Scope") != scope {
				t.Error("missing upload precondition")
			}
			f, h, err := r.FormFile("file")
			if err != nil {
				t.Error(err)
				return
			}
			defer f.Close()
			data, err := io.ReadAll(f)
			if err != nil {
				t.Error(err)
				return
			}
			if posts.Add(1) == 2 {
				http.Error(w, "interrupted", 503)
				return
			}
			digest := sha256.Sum256(data)
			fmt.Fprintf(w, `{"fileId":"att_%x","filename":%q,"size":%d,"mimeType":"application/octet-stream","uploadedAt":13}`, digest[:16], h.Filename, len(data))
			return
		}
		header := http.Header{}
		if !missing.Load() {
			header.Set("X-NRC-Recovery-Scope", scope)
		}
		ws, err := (&websocket.Upgrader{}).Upgrade(w, r, header)
		if err != nil {
			t.Error(err)
			return
		}
		defer ws.Close()
		_, data, err := ws.ReadMessage()
		if err != nil {
			return
		}
		if len(data) < 20 || binary.BigEndian.Uint16(data) != protocol.C_Operation || binary.BigEndian.Uint16(data[18:]) != protocol.C_CreateAsset {
			t.Errorf("unexpected write %x", data)
			return
		}
		frames <- data
		n := writes.Add(1)
		if n == 1 {
			return
		} // No confirmation for the first note creation.
		ack := binary.BigEndian.AppendUint16(nil, protocol.S_OperationReplay)
		ack = binary.BigEndian.AppendUint16(ack, protocol.C_CreateAsset)
		ack = binary.BigEndian.AppendUint64(ack, 42)
		corr := uint32(0)
		if n == 4 {
			corr = 1
		} // File upload uses correlation 1. Reject 0 first.
		if err := ws.WriteMessage(websocket.BinaryMessage, binary.BigEndian.AppendUint32(ack, corr)); err != nil {
			t.Error(err)
		}
	}))
	defer server.Close()
	home, list := commandCLI(t, "recovery", "ws"+strings.TrimPrefix(server.URL, "http"))
	run := func(ok bool, args ...string) {
		t.Helper()
		out, err := exec.Command(filepath.Join(home, "nrc"), args...).CombinedOutput()
		if (err == nil) != ok || !json.Valid(out) {
			t.Fatalf("%q: %v %s", args, err, out)
		}
	}
	first, second := filepath.Join(home, "one"), filepath.Join(home, "two")
	write := func(path, value string) {
		t.Helper()
		if err := os.WriteFile(path, []byte(value), 0600); err != nil {
			t.Fatal(err)
		}
	}
	write(first, "one")
	write(second, "two")
	create := []string{"note", "create", "test", "--attach", first + "," + second, "--recoverable", "--operation-id", id}
	missing.Store(true)
	run(false, create...)
	if posts.Load() != 0 {
		t.Fatal("uploaded without a scope")
	}
	missing.Store(false)
	run(false, create...)
	if posts.Load() != 2 || writes.Load() != 0 {
		t.Fatal("did not stop at the second file")
	}
	paths, err := filepath.Glob(filepath.Join(home, ".config", "nrc", "recovery-v1", "*", "*.pending"))
	if err != nil || len(paths) != 1 {
		t.Fatal(paths, err)
	}
	bad := strings.Repeat("f", 32)
	write(filepath.Join(filepath.Dir(paths[0]), bad+".pending"), "truncated")
	if got := list("", "", "list"); !bytes.Contains(got, []byte(id)) || !bytes.Contains(got, []byte("unreadable recovery entry")) {
		t.Fatalf("corruption hid pending write: %s", got)
	}
	run(false, "recovery", "retry", bad)
	run(true, "recovery", "discard", bad)
	run(false, create...)
	if posts.Load() != 2 {
		t.Fatal("overwrote pending request")
	}
	cfg, err := config.Load()
	if err != nil {
		t.Fatal(err)
	}
	for _, kind := range []string{"server", "workspace", "proxy"} {
		other := *cfg
		switch kind {
		case "server":
			other.Server += "other/"
			other.ProxyURL = cfg.GetProxyURL()
		case "workspace":
			other.WorkspaceID += "-other"
		case "proxy":
			other.ProxyURL = cfg.GetProxyURL() + "other"
		}
		if err := other.Save(); err != nil {
			t.Fatal(err)
		}
		if got := list("", "", "list"); string(bytes.TrimSpace(got)) != "[]" {
			t.Fatalf("exposed %s: %s", kind, got)
		}
		run(false, "recovery", "retry", id)
		run(false, "recovery", "discard", id)
	}
	if err := cfg.Save(); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(first); err != nil {
		t.Fatal(err)
	}
	write(second, "TWO")
	run(false, "recovery", "retry", id)
	if posts.Load() != 2 || writes.Load() != 0 {
		t.Fatal("sent modified file")
	}
	write(second, "two")
	run(false, "recovery", "retry", id)
	if posts.Load() != 3 || writes.Load() != 1 {
		t.Fatal("did not resume unconfirmed file")
	}
	run(true, "recovery", "retry", id)
	if posts.Load() != 3 || writes.Load() != 2 || !bytes.Equal(<-frames, <-frames) {
		t.Fatal("changed note operation after restart")
	}
	if got := list("", "", "list"); string(bytes.TrimSpace(got)) != "[]" {
		t.Fatal("note still pending")
	}
	run(false, "file", "upload", second, "--recoverable")
	var pending []struct {
		ID string `json:"operation_id"`
	}
	if err := json.Unmarshal(list("", "", "list"), &pending); err != nil || len(pending) != 1 {
		t.Fatal("unmatched receipt cleared file operation")
	}
	run(true, "recovery", "retry", pending[0].ID)
	if posts.Load() != 4 || writes.Load() != 4 || !bytes.Equal(<-frames, <-frames) {
		t.Fatal("changed file operation after restart")
	}
	if got := list("", "", "list"); string(bytes.TrimSpace(got)) != "[]" {
		t.Fatal("file still pending")
	}
}
