//go:build linux

package e2e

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
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"

	protocol "github.com/heavyhorst/nrc/protocol-go"
)

func checkMultiFiles(t *testing.T, p recoveryProbe) [][]int {
	var rows [][]int
	for cut := 1; cut <= 4; cut++ {
		for fault := 0; fault <= 2; fault++ {
			if fault == 2 && cut < 3 {
				continue // No confirmed blob to remove yet.
			}
			rows = append(rows, multiFileHistory(t, p, cut, fault))
		}
	}
	return rows
}

func multiFileHistory(t *testing.T, p recoveryProbe, cut, fault int) []int {
	t.Logf("two-file recovery cut=%d fault=%d", cut, fault)
	id := fmt.Sprintf("%032x", 100*cut+fault)
	dir := t.TempDir()
	names := []string{"first.bin", "second.bin"}
	var paths, ids, blobs [2]string
	var bodies [2][]byte
	for i, name := range names {
		paths[i] = filepath.Join(dir, name)
		bodies[i] = []byte("\x00" + id + name + "\xff")
		digest := sha256.Sum256(bodies[i])
		ids[i] = fmt.Sprintf("att_%x", digest[:16])
		blobs[i] = filepath.Join(dir, ids[i])
		if err := os.WriteFile(paths[i], bodies[i], 0600); err != nil {
			t.Fatal(err)
		}
	}

	// The cut request is received in full, but only even cuts publish it.
	// On retry a missing confirmed blob must be restored before the next file.
	target := (cut - 1) / 2
	order := []int{0, 1}[:target+1]
	if target == 0 || fault == 2 {
		order = append(order, 0)
	}
	order = append(order, 1)
	var attempts atomic.Int32
	var posts [2]atomic.Int32
	blocked, release := make(chan struct{}), make(chan struct{})
	measure := cut == 3 && fault != 0 && os.Getenv("NRC_CLI_UPLOAD") != ""
	firstSaved, proceed := make(chan struct{}), make(chan struct{})
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		for i, fileID := range ids {
			if r.Method == http.MethodHead && r.URL.Path == "/files/"+fileID {
				http.ServeFile(w, r, blobs[i])
				return
			}
		}
		if r.Method != http.MethodPost || r.URL.Path != "/upload" || r.URL.Query().Get("workspace") != operationWorkspace {
			t.Errorf("unexpected upload request %s %s", r.Method, r.URL)
			return
		}
		n := int(attempts.Add(1)) - 1
		if n >= len(order) {
			t.Error("extra upload")
			return
		}
		i := order[n]
		p.tap.hit("post"+names[i], nil)
		var reply []byte
		if measure && n != target {
			reply = cliUpload(t, r, dir)
			if reply == nil {
				return
			}
		}
		file, header, err := r.FormFile("file")
		if err != nil {
			t.Error(err)
			return
		}
		defer file.Close()
		data, err := io.ReadAll(file)
		if err != nil || header.Filename != names[i] || !bytes.Equal(data, bodies[i]) {
			t.Errorf("upload %d: want %s, got %s %x (%v)", n, names[i], header.Filename, data, err)
			return
		}
		if n != target || cut%2 == 0 {
			if reply == nil {
				if err := os.WriteFile(blobs[i], data, 0600); err != nil {
					t.Error(err)
					return
				}
			}
			posts[i].Add(1)
			if measure && n == 0 {
				close(firstSaved)
				select {
				case <-proceed:
				case <-release:
					return
				}
			}
			p.tap.hit("saved"+names[i], nil)
		}
		if n == target {
			close(blocked)
			<-release
			return
		}
		w.Header().Set("Content-Type", "application/json")
		if reply != nil {
			w.Write(reply)
			return
		}
		fmt.Fprintf(w, `{"fileId":%q,"filename":%q,"size":%d,"mimeType":"application/octet-stream","uploadedAt":173}`, ids[i], names[i], len(data))
	}))
	defer proxy.Close()
	defer close(release)

	cmd := p.command("task", "create", id, "--attach", strings.Join(paths[:], ","), "--recoverable", "--operation-id", id)
	cfg := filepath.Join(cmd.Dir, ".config", "nrc", "config.yaml")
	config, err := os.ReadFile(cfg)
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(string(config), "\n")
	for i, line := range lines {
		if strings.HasPrefix(line, "proxy_url:") {
			lines[i] = "proxy_url: " + proxy.URL
		}
	}
	if err := os.WriteFile(cfg, []byte(strings.Join(lines, "\n")), 0600); err != nil {
		t.Fatal(err)
	}
	before := readOperationState(t, p.db, "1")
	var log bytes.Buffer
	cmd.Stdout, cmd.Stderr = &log, &log
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case err := <-done:
		t.Fatalf("create exited before cut: %v %s", err, log.String())
	case <-firstSaved:
	case <-blocked:
	}
	// Each upload proxy has its own scope. Remember the directory even after
	// the retry unlinks this operation's pending entry.
	entries, err := filepath.Glob(filepath.Join(filepath.Dir(cfg), "recovery-v1", "*", id+".pending"))
	if err != nil || len(entries) != 1 {
		t.Fatalf("journal entries: %v %v", entries, err)
	}
	var steps [][]any
	var observe func(string, []byte)
	if measure {
		observe = func(event string, frame []byte) {
			pending, saved, lock := cliDiskAt(t, filepath.Dir(entries[0]), id)
			mask := 0
			for i, blob := range blobs {
				data, err := os.ReadFile(blob)
				if os.IsNotExist(err) {
					continue
				}
				if err != nil || !bytes.Equal(data, bodies[i]) {
					t.Fatal("bad active blob")
				}
				mask |= 1 << i
			}
			if event == "ack" && binary.BigEndian.Uint16(frame) != protocol.S_TaskCreated {
				t.Fatal("wrong task ack")
			}
			state := readOperationState(t, p.db, "1")
			steps = append(steps, []any{event, pending, saved, lock, posts[0].Load(), posts[1].Load(), mask, state.Receipts - before.Receipts, state.Files - before.Files})
		}
		observe("storeUpload", nil)
		close(proceed)
		select {
		case err := <-done:
			t.Fatalf("create exited before second POST: %v %s", err, log.String())
		case <-blocked:
		}
		observe("blocked", nil)
	}
	if err := cmd.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err == nil || cmd.ProcessState.Sys().(syscall.WaitStatus).Signal() != syscall.SIGKILL {
		t.Fatalf("expected killed CLI: %v %s", err, log.String())
	}
	if observe != nil {
		observe("killed", nil)
	}

	data, err := os.ReadFile(entries[0])
	var journal struct{ Confirmed, Uploads []struct{ Path string } }
	if err != nil || len(data) <= sha256.Size || json.Unmarshal(data[sha256.Size:], &journal) != nil {
		t.Fatalf("invalid pending journal: %v", err)
	}
	confirmed := len(journal.Confirmed)
	if confirmed != target || len(journal.Uploads) != 2-confirmed {
		t.Fatalf("unexpected checkpoint: %+v", journal)
	}
	for i, file := range append(journal.Confirmed, journal.Uploads...) {
		if file.Path != paths[i] {
			t.Fatalf("checkpoint file %d: %s", i, file.Path)
		}
	}
	list := func() int {
		t.Helper()
		out, err := p.command("recovery", "list").CombinedOutput()
		var rows []struct {
			ID        string `json:"operation_id"`
			Remaining int    `json:"uploads_remaining"`
		}
		if err != nil || json.Unmarshal(out, &rows) != nil || rows == nil || len(rows) == 1 && (rows[0].ID != id || rows[0].Remaining != 2-confirmed) {
			t.Fatalf("recovery list: %v %s", err, out)
		}
		return len(rows)
	}
	checkPending := func() {
		t.Helper()
		if list() != 1 || len(p.writes) != 0 || int(attempts.Load()) != target+1 || readOperationState(t, p.db, "1") != before {
			t.Fatal("expected only a pending operation, with no further uploads or writes")
		}
	}
	checkPending()
	refused := 0
	switch fault {
	case 1:
		changed := bytes.Clone(bodies[confirmed])
		changed[0]++
		if err := os.WriteFile(paths[confirmed], changed, 0600); err != nil {
			t.Fatal(err)
		}
		if observe != nil {
			observe("changed", nil)
		}
		out, err := p.command("recovery", "retry", id).CombinedOutput()
		if err == nil || !bytes.Contains(out, []byte("file changed since upload preparation")) {
			t.Fatalf("changed source not refused: %v %s", err, out)
		}
		checkPending()
		refused++
		if observe != nil {
			observe("refused", nil)
		}
		if err := os.WriteFile(paths[confirmed], bodies[confirmed], 0600); err != nil {
			t.Fatal(err)
		}
	case 2:
		if err := os.Remove(blobs[0]); err != nil {
			t.Fatal(err)
		}
		if observe != nil {
			observe("removed", nil)
		}
	}
	out, err := p.tap.run(p.command("recovery", "retry", id), observe)
	if observe != nil {
		observe("exit", nil)
		writeOperationTrace(t, fmt.Sprintf("MultiFile%dSteps", fault), steps)
	}
	var result struct {
		Operation string
		ID        uint64
		Details   struct {
			ID string `json:"operation_id"`
		}
	}
	if err != nil || json.Unmarshal(out, &result) != nil || result.Operation != "committed" || result.ID <= 1 || result.Details.ID != id || len(p.writes) != 1 {
		t.Fatalf("retry: %v %s writes=%d", err, out, len(p.writes))
	}
	wire := <-p.writes
	if len(wire) < 18 || binary.BigEndian.Uint16(wire) != protocol.C_CreateTask || fmt.Sprintf("%x", wire[len(wire)-16:]) != id {
		t.Fatalf("wrong create operation: %x", wire)
	}
	effect := fmt.Sprintf(`EXISTS(SELECT 1 FROM operation_receipts r JOIN tasks t ON t.id=substr(r.result,1,8)
		JOIN task_attachments a ON a.task_id=t.id AND a.ordinal=0
		JOIN task_attachments b ON b.task_id=t.id AND b.ordinal=1
		WHERE r.operation_id=x'%s' AND r.opcode=%d AND t.id=x'%016x' AND t.title=CAST('%s' AS BLOB)
		AND hex(r.result)=hex(t.id)||printf('%%016X%%04X%%04X',t.created_at,t.order_index,length(t.created_by))
		||hex(t.created_by)||printf('%%016X%%016X',a.uploaded_at,b.uploaded_at))`, id, protocol.C_CreateTask, result.ID, id)
	for i, name := range names {
		if got, err := os.ReadFile(blobs[i]); err != nil || !bytes.Equal(got, bodies[i]) {
			t.Fatalf("wrong final blob %s: %x %v", name, got, err)
		}
		effect += fmt.Sprintf(` AND EXISTS(SELECT 1 FROM task_attachments WHERE task_id=x'%016x' AND ordinal=%d
			AND file_id=CAST('%s' AS BLOB) AND filename=CAST('%s' AS BLOB) AND size=x'%016x'
			AND mime_type=CAST('application/octet-stream' AS BLOB) AND uploaded_at>0)`, result.ID, i, ids[i], name, len(bodies[i]))
	}
	final := readOperationState(t, p.db, effect)
	pending := list()
	receipts, attachments := final.Receipts-before.Receipts, final.Files-before.Files
	if pending != 0 || receipts != 1 || attachments != 2 || final.Tasks != before.Tasks+1 || final.History != before.History+1 || int(attempts.Load()) != len(order) {
		t.Fatalf("retry: pending=%d receipts=%d attachments=%d tasks=%d attempts=%d", pending, receipts, attachments, final.Tasks-before.Tasks, attempts.Load())
	}
	return []int{cut, fault, confirmed, int(posts[0].Load()), int(posts[1].Load()), receipts, attachments, pending, refused}
}
