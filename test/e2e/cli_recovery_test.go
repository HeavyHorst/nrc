//go:build linux

package e2e

import (
	"bytes"
	"context"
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
	"syscall"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	protocol "github.com/heavyhorst/nrc/protocol-go"
)

const recoveryID = "0123456789abcdef0123456789abcdef"

// Read the on-disk entry while the proxy holds the CLI at a request boundary.
func recoverySample(t *testing.T, home, event string, state operationState) []any {
	t.Helper()
	paths, err := filepath.Glob(filepath.Join(home, ".config/nrc/recovery-v1/*", recoveryID+".pending"))
	if err != nil || len(paths) > 1 {
		t.Fatalf("journal paths: %v %v", paths, err)
	}
	var entry struct {
		ID                 [16]byte
		Confirmed, Uploads []json.RawMessage
	}
	if len(paths) == 1 {
		data, err := os.ReadFile(paths[0])
		if err != nil || len(data) <= 32 || sha256.Sum256(data[32:]) != [32]byte(data[:32]) || json.Unmarshal(data[32:], &entry) != nil || fmt.Sprintf("%x", entry.ID) != recoveryID || len(entry.Confirmed)+len(entry.Uploads) != 1 {
			t.Fatal("bad task checkpoint")
		}
	}
	return []any{event, len(paths), len(entry.Confirmed), state.TaskRev, state.Tasks, state.Files, state.Receipts}
}

type recoveryProbe struct {
	command             func(...string) *exec.Cmd
	db, source, uploads string
	writes              chan []byte
	drop                *atomic.Uint32
	dropped             chan []byte
	posts               *atomic.Int32
	attempts            *atomic.Int32
	gate                *atomic.Pointer[retryGate]
	crash               *commitCrash
	tap                 *cliTap
}

type commitCrash struct {
	wait, kill, restart func()
	serverFirst         bool
}

func TestCLIRecovery(t *testing.T) {
	cli := filepath.Join(t.TempDir(), "nrc")
	build := exec.Command("go", "build", "-o", cli, "./cmd/nrc")
	build.Dir = filepath.Join(repoRootFromThisFile(t), "cli")
	if out, err := build.CombinedOutput(); err != nil {
		t.Fatalf("build CLI: %v\n%s", err, out)
	}
	lib := buildCommitFault(t)
	t.Run("other-writes", func(t *testing.T) { checkCLIRecovery(t, cli, lib, 0, 0, nil) })
	if os.Getenv("NRC_OPERATION_TRACE_DIR") != "" {
		t.Run("Combined", func(t *testing.T) {
			var rows [][]int
			for _, cut := range []int{4, 5} {
				for order := 0; order <= 1; order++ {
					for first := 1; first <= 2; first++ {
						t.Run(fmt.Sprintf("cut%d/order%d/first%d", cut, order, first), func(t *testing.T) {
							checkCLIRecovery(t, cli, lib, cut, order, func(p recoveryProbe) {
								rows = append(rows, retryHistory(t, p, first, cut, 1))
							})
						})
					}
				}
			}
			writeOperationTrace(t, "Combined", rows)
		})
		for _, family := range []string{"Assets", "Tickets", "MultiFile", "Retries"} {
			t.Run(family, func(t *testing.T) {
				checkCLIRecovery(t, cli, lib, 0, 0, func(p recoveryProbe) {
					var rows [][]int
					switch family {
					case "Retries":
						rows = checkRetries(t, p)
					case "MultiFile":
						rows = checkMultiFiles(t, p)
					default:
						rows = checkRecords(t, p, family == "Tickets")
					}
					writeOperationTrace(t, family, rows)
				})
			})
		}
	}
	var trace [][]int
	for i, boundary := range []string{"before-upload", "saved", "before-forward", "before-commit", "after-commit", "lost-ack"} {
		for peer, action := range []string{"none", "edit", "delete"} {
			// Keep the two decisive regressions in the normal server matrix.
			if os.Getenv("NRC_OPERATION_TRACE_DIR") == "" && !(i == 2 && peer == 1 || i == 5 && peer == 2) {
				continue
			}
			t.Run(boundary+"/"+action, func(t *testing.T) {
				trace = append(trace, checkCLIRecovery(t, cli, lib, i+1, peer, nil))
			})
		}
	}
	writeOperationTrace(t, "cli-recovery", trace)
}

func checkCLIRecovery(t *testing.T, cli, lib string, cut, peer int, probe func(recoveryProbe)) []int {
	dir := t.TempDir()
	db := operationDB(dir)
	arm, reached := filepath.Join(dir, "arm"), filepath.Join(dir, "reached")
	var env map[string]string
	phase := map[int]string{4: "before", 5: "after"}[cut]
	if phase != "" {
		env = map[string]string{"NRC_THREAD_COUNT": "1", "LD_PRELOAD": lib, "NRC_TEST_COMMIT_KIND": "receipt",
			"NRC_TEST_COMMIT_DB": db, "NRC_TEST_COMMIT_ARM": arm, "NRC_TEST_COMMIT_REACHED": reached}
	}
	server := startServerInWorkDirWithEnv(t, dir, env)
	t.Cleanup(func() { server.killAndWait(t) })
	c := operationWriter(t)
	sendOperation(t, c, protocol.C_CreateTask, protocol.EncodeTaskCreateWithCorrelation(0, "seed", "", 1, 1), 0)
	mustReadUntilOpcode(t, c, protocol.S_TaskCreated, 12)
	seed := readOperationState(t, db, "1")
	if phase != "" {
		if err := os.WriteFile(arm, []byte("1"+phase), 0600); err != nil {
			t.Fatal(err)
		}
	}

	const filename = "fixture.bin"
	body := []byte("\x00CLI recovery\xff")
	digest := sha256.Sum256(body)
	fileID := fmt.Sprintf("att_%x", digest[:16])
	// Each simulated proxy store contains one upload, never the server's
	// database, the CLI source, or a previous retry history's live File.
	uploads := t.TempDir()
	blob := filepath.Join(uploads, fileID, fileID)
	source := filepath.Join(dir, filename)
	if err := os.WriteFile(source, body, 0600); err != nil {
		t.Fatal(err)
	}
	// Stop exactly once. Never let a blocked request through after killing
	// the CLI, even if the HTTP server has already buffered its entire body.
	blocked := make(chan struct{})
	barrier, release := context.WithCancel(t.Context())
	var stopped atomic.Bool
	stop := func(at int) bool {
		if cut != at || !stopped.CompareAndSwap(false, true) {
			return false
		}
		close(blocked)
		<-barrier.Done()
		return true
	}
	var posts, attempts, changedHandshakes atomic.Int32
	measure := cut == 6 && peer == 1 && probe == nil && os.Getenv("NRC_OPERATION_TRACE_DIR") != ""
	boundaries := make(chan string)
	proceed := make(chan struct{})
	hold := func(event string) {
		if !measure || stopped.Load() {
			return
		}
		select {
		case boundaries <- event:
			select {
			case <-proceed:
			case <-barrier.Done():
			}
		case <-barrier.Done():
		}
	}
	var changedScope atomic.Bool
	var dropAck atomic.Uint32
	var gate atomic.Pointer[retryGate]
	var tap cliTap
	dropped := make(chan []byte, 1)
	writes := make(chan []byte, 4)
	token, err := buildProxyStyleJWT("writer", time.Now())
	if err != nil {
		t.Fatal(err)
	}
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, fileID := body, fileID
		if gate.Load() != nil && (r.Method == http.MethodHead || r.Method == http.MethodPost) {
			// Each repeated-crash history has its own content ID, so removing
			// an unreferenced upload cannot affect an earlier File.
			data, err := os.ReadFile(source)
			if err != nil {
				t.Error(err)
				return
			}
			digest := sha256.Sum256(data)
			body, fileID = data, fmt.Sprintf("att_%x", digest[:16])
		}
		store := filepath.Join(uploads, fileID)
		if r.Method == http.MethodHead && r.URL.Path == "/files/"+fileID {
			tap.hit("head", nil)
			if gate.Load().hold(6, nil) {
				return
			}
			http.ServeFile(w, r, filepath.Join(store, fileID))
			return
		}
		if r.Method == http.MethodPost && r.URL.Path == "/upload" && r.URL.Query().Get("workspace") == operationWorkspace {
			attempts.Add(1)
			if stop(1) {
				return
			}
			if err := os.MkdirAll(store, 0700); err != nil {
				t.Error(err)
				return
			}
			var reply []byte
			if measure && os.Getenv("NRC_CLI_UPLOAD") != "" {
				reply = cliUpload(t, r, store)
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
			if err != nil || header.Filename != filename || !bytes.Equal(data, body) {
				t.Errorf("unexpected upload %q: %x (%v)", header.Filename, data, err)
				return
			}
			if reply == nil {
				if err := os.WriteFile(filepath.Join(store, fileID), data, 0600); err != nil {
					t.Error(err)
					return
				}
			}
			posts.Add(1)
			if reply != nil {
				hold("storeUpload")
			} else {
				hold("published")
			}
			if stop(2) || gate.Load().hold(1, nil) {
				return
			}
			w.Header().Set("Content-Type", "application/json")
			if reply != nil {
				w.Write(reply)
				return
			}
			fmt.Fprintf(w, `{"fileId":%q,"filename":%q,"size":%d,"mimeType":"application/octet-stream","uploadedAt":173}`, fileID, filename, len(data))
			return
		}
		if r.URL.Path != "/"+operationWorkspace || !websocket.IsWebSocketUpgrade(r) {
			t.Errorf("unexpected proxy request %s %s", r.Method, r.URL)
			return
		}
		up, _, err := websocket.DefaultDialer.Dial(wsURLForWorkspace(operationWorkspace), http.Header{"X-NRC-Auth": {token}})
		if err != nil {
			t.Error(err)
			return
		}
		defer up.Close()
		scope := strings.Repeat("a", 64)
		changed := changedScope.Load()
		if changed {
			scope = strings.Repeat("b", 64)
			changedHandshakes.Add(1)
		}
		down, err := (&websocket.Upgrader{}).Upgrade(w, r, http.Header{"X-NRC-Recovery-Scope": {scope}})
		if err != nil {
			t.Error(err)
			return
		}
		defer down.Close()
		go func() {
			defer down.Close()
			for {
				kind, data, err := up.ReadMessage()
				if err != nil || (len(data) >= 2 && binary.BigEndian.Uint16(data) == protocol.S_TaskUpdated && stop(6)) {
					return
				}
				if len(data) >= 2 {
					switch binary.BigEndian.Uint16(data) {
					case protocol.S_AssetCreated, protocol.S_AssetUpdated, protocol.S_TaskCreated, protocol.S_OperationReplay:
						tap.hit("ack", data)
					}
				}
				if cut == 0 && len(data) >= 2 && dropAck.CompareAndSwap(uint32(binary.BigEndian.Uint16(data)), 0) {
					dropped <- data[2:]
					return
				}
				if len(data) >= 2 {
					switch binary.BigEndian.Uint16(data) {
					case protocol.S_AssetCreated, protocol.S_OperationReplay:
						if gate.Load().hold(3, data) {
							return
						}
					}
				}
				if down.WriteMessage(kind, data) != nil {
					return
				}
			}
		}()
		for {
			kind, data, err := down.ReadMessage()
			if err != nil {
				return
			}
			if changed || len(data) < 2 || binary.BigEndian.Uint16(data) == protocol.C_UpdateTask {
				t.Errorf("unexpected request (changed scope=%t): %x", changed, data)
				return
			}
			if gate.Load() != nil && binary.BigEndian.Uint16(data) != protocol.C_Operation {
				t.Errorf("unexpected File retry opcode %d", binary.BigEndian.Uint16(data))
				return
			}
			if binary.BigEndian.Uint16(data) == protocol.C_Operation || binary.BigEndian.Uint16(data) == protocol.C_CreateTask {
				select {
				case writes <- data:
				default:
					t.Error("excess recovery writes")
					return
				}
				hold("request")
				tap.hit("wire", data)
				if stop(3) || gate.Load().hold(2, data) || (cut == 0 && dropAck.CompareAndSwap(uint32(protocol.C_Operation), 0)) {
					return
				}
			}
			if up.WriteMessage(kind, data) != nil {
				return
			}
		}
	}))
	defer proxy.Close()
	defer release()
	home := t.TempDir()
	cfg := filepath.Join(home, ".config", "nrc")
	if err := os.MkdirAll(cfg, 0700); err != nil {
		t.Fatal(err)
	}
	config := fmt.Sprintf("server: ws%s/\nworkspace_id: %s\nproxy_url: %s\n", strings.TrimPrefix(proxy.URL, "http"), operationWorkspace, proxy.URL)
	if err := os.WriteFile(filepath.Join(cfg, "config.yaml"), []byte(config), 0600); err != nil {
		t.Fatal(err)
	}
	command := func(args ...string) *exec.Cmd {
		ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
		t.Cleanup(cancel)
		cmd := exec.CommandContext(ctx, cli, args...)
		cmd.Dir, cmd.Env = home, []string{"HOME=" + home}
		return cmd
	}
	if probe != nil {
		p := recoveryProbe{command, db, source, uploads, writes, &dropAck, dropped, &posts, &attempts, &gate, nil, &tap}
		if phase != "" {
			p.crash = &commitCrash{
				serverFirst: peer == 1,
				wait: func() {
					waitForCommitBoundary(t, reached, phase)
					waitRecoveryStop(t, server.cmd)
				},
				kill: func() {
					server.killAndWait(t)
					if server.cmd.ProcessState.Sys().(syscall.WaitStatus).Signal() != syscall.SIGKILL {
						t.Fatal("server was not killed")
					}
				},
				restart: func() { server = startServerInWorkDirWithEnv(t, dir, nil) },
			}
		}
		probe(p)
		return nil
	}
	if cut == 0 {
		ticketID := checkOtherWrites(t, command, db, source, writes, dropped, &dropAck)
		// Lost before forwarding: the parent changes and the upload disappears.
		dropAck.Store(uint32(protocol.C_Operation))
		out, err := command("ticket", "reply", ticketID, "--public", "--body", "stale", "--attach", source, "--recoverable", "--operation-id", recoveryID).CombinedOutput()
		if err == nil || dropAck.Load() != 0 || len(writes) != 1 {
			t.Fatalf("did not interrupt public reply: %v %s", err, out)
		}
		original := <-writes
		if out, err := command("ticket", "update", ticketID, "--title", "changed").CombinedOutput(); err != nil {
			t.Fatalf("edit ticket: %v %s", err, out)
		}
		if len(writes) != 1 || bytes.Equal(original, <-writes) {
			t.Fatal("expected a separate ticket update transaction")
		}
		if err := os.Remove(blob); err != nil {
			t.Fatal(err)
		}
		published := posts.Load()
		out, err = command("recovery", "retry", recoveryID).CombinedOutput()
		if err == nil || !bytes.Contains(out, []byte("Asset parent version conflict")) || posts.Load() != published || len(writes) != 1 || !bytes.Equal(original, <-writes) {
			t.Fatalf("obsolete reply: %v %s", err, out)
		}
		return nil
	}
	cmd := command("task", "attach", "1", source, "--recoverable", "--operation-id", recoveryID)
	var log bytes.Buffer
	cmd.Stdout, cmd.Stderr = &log, &log
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	var samples [][]any
	if measure {
		for len(samples) < 2 {
			select {
			case event := <-boundaries:
				row := recoverySample(t, home, event, readOperationState(t, db, "1"))
				if event == "published" || event == "storeUpload" {
					got, err := os.ReadFile(blob)
					if err != nil || !bytes.Equal(got, body) {
						t.Fatal("unreadable publication")
					}
					row = append(row, posts.Load(), len(got))
				}
				samples = append(samples, row)
				proceed <- struct{}{}
			case err := <-done:
				t.Fatalf("attach exited before sample: %v %s", err, log.String())
			}
		}
	}
	if phase != "" {
		waitForCommitBoundary(t, reached, phase)
	} else {
		select {
		case <-blocked:
		case err := <-done:
			t.Fatalf("attach exited before cut: %v\n%s", err, log.String())
		}
	}
	if measure {
		samples = append(samples, recoverySample(t, home, "heldAck", readOperationState(t, db, "1")))
	}
	if cut == 3 && peer == 1 {
		for _, action := range []string{"retry", "discard"} {
			out, err := command("recovery", action, recoveryID).CombinedOutput()
			if err == nil || !bytes.Contains(out, []byte("cannot lock recovery journal")) {
				t.Fatalf("concurrent %s bypassed journal lock: %v %s", action, err, out)
			}
		}
	}
	if err := cmd.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err == nil || cmd.ProcessState.Sys().(syscall.WaitStatus).Signal() != syscall.SIGKILL {
		t.Fatalf("expected killed CLI, got %v: %s", err, log.String())
	}
	release()
	if phase != "" {
		server.killAndWait(t)
		server = startServerInWorkDirWithEnv(t, dir, nil)
		c = operationWriter(t)
	}
	attachment := fmt.Sprintf(`EXISTS(SELECT 1 FROM task_attachments WHERE task_id=x'0000000000000001'
		AND file_id=CAST('%s' AS BLOB) AND filename=CAST('%s' AS BLOB) AND size=x'%016x'
		AND mime_type=CAST('application/octet-stream' AS BLOB) AND uploaded_at>0)`, fileID, filename, len(body))
	committed := cut >= 5
	before := readOperationState(t, db, "1")
	if measure {
		samples = append(samples, recoverySample(t, home, "killed", before))
	}
	if committed {
		if before.Receipts != 1 || before.Files != 1 || before.History != 2 || before != readOperationState(t, db, attachment) {
			t.Fatalf("missing committed attachment: %+v", before)
		}
	} else if before != seed {
		t.Fatalf("premature mutation: %+v", before)
	}
	var original []byte
	if cut >= 3 {
		if len(writes) != 1 || posts.Load() != 1 {
			t.Fatalf("expected one upload and one original frame, got %d and %d", posts.Load(), len(writes))
		}
		original = <-writes
		if err := os.Remove(source); err != nil {
			t.Fatal(err)
		}
	}
	list := func() int {
		t.Helper()
		out, err := command("recovery", "list").CombinedOutput()
		var rows []struct {
			ID string `json:"operation_id"`
		}
		if err != nil || json.Unmarshal(out, &rows) != nil || rows == nil || (len(rows) == 1 && rows[0].ID != recoveryID) {
			t.Fatalf("recovery list: %v %s", err, out)
		}
		return len(rows)
	}
	if list() != 1 {
		t.Fatal("missing pending operation after kill")
	}
	var quarantine [][]any
	if cut == 3 && peer == 0 && os.Getenv("NRC_OPERATION_TRACE_DIR") != "" {
		quarantine = append(quarantine, recoverySample(t, home, "crash", before))
		// Discard directly from the crash state, not after a failed retry.
		copyHome := t.TempDir()
		if err := os.CopyFS(copyHome, os.DirFS(home)); err != nil {
			t.Fatal(err)
		}
		discard := command("recovery", "discard", recoveryID)
		discard.Dir, discard.Env = copyHome, []string{"HOME=" + copyHome}
		offline := [][]any{recoverySample(t, copyHome, "crash", before)}
		if out, err := discard.CombinedOutput(); err != nil {
			t.Fatalf("discard: %v %s", err, out)
		}
		offline = append(offline, recoverySample(t, copyHome, "discard", readOperationState(t, db, "1")))
		writeOperationTrace(t, "offline", offline)
	}
	if peer == 0 && (cut == 1 || cut == 3) || cut == 5 && peer == 2 {
		prior := attempts.Load()
		changedScope.Store(true)
		out, err := command("recovery", "retry", recoveryID).CombinedOutput()
		changedScope.Store(false)
		if err == nil || changedHandshakes.Load() == 0 || attempts.Load() != prior || len(writes) != 0 || list() != 1 || readOperationState(t, db, "1") != before {
			t.Fatalf("changed scope must refuse before sending: %v %s", err, out)
		}
		if quarantine != nil {
			refused := recoverySample(t, home, "refused", readOperationState(t, db, "1"))
			quarantine = append(quarantine, append(refused, changedHandshakes.Load(), attempts.Load()-prior))
		}
	}
	afterPeer := before
	switch peer {
	case 1:
		sendOperation(t, c, protocol.C_UpdateTask, protocol.EncodeTaskUpdateWithCorrelation(0, 1, "peer", "", 255, 255, 0, 2), 0)
		mustReadUntilOpcode(t, c, protocol.S_TaskUpdated, 12)
		afterPeer = readOperationState(t, db, `EXISTS(SELECT 1 FROM tasks WHERE title=CAST('peer' AS BLOB))`)
	case 2:
		sendOperation(t, c, protocol.C_DeleteTask, protocol.EncodeTaskDeleteWithCorrelation(0, 1, 2), 0)
		mustReadUntilOpcode(t, c, protocol.S_TaskDeleted, 12)
		afterPeer = readOperationState(t, db, `NOT EXISTS(SELECT 1 FROM tasks)`)
	}
	if measure {
		samples = append(samples, recoverySample(t, home, "edited", afterPeer))
	}
	removed := 0
	if (cut == 3 && peer == 0) || (cut == 5 && peer == 2) {
		if quarantine != nil {
			evidence := cliSweep(t, blob, body, home, recoveryID, db, seed)
			after := recoverySample(t, home, "quarantine", readOperationState(t, db, "1"))
			writeOperationTrace(t, "quarantine", append(quarantine, append(after, evidence)))
		} else if err := os.Remove(blob); err != nil {
			t.Fatal(err)
		}
		removed = 1
		if !committed {
			out, err := command("recovery", "retry", recoveryID).CombinedOutput()
			if err == nil || !bytes.Contains(out, []byte("saved upload missing")) || len(writes) != 0 || list() != 1 || readOperationState(t, db, "1") != afterPeer {
				t.Fatalf("committed missing file: %v %s", err, out)
			}
			if err := os.WriteFile(source, body, 0600); err != nil {
				t.Fatal(err)
			}
		}
	}
	var retrySample func(string, []byte)
	if measure {
		retrySample = func(event string, frame []byte) {
			_, _, locked := cliDisk(t, home, recoveryID)
			if locked != 1 {
				t.Fatal("unlocked task retry")
			}
			if event == "ack" {
				r, err := protocol.DecodeOperationReplay(frame[2:])
				if binary.BigEndian.Uint16(frame) != protocol.S_OperationReplay || err != nil || r.Opcode != protocol.C_UpdateTask || r.EntityID != 1 {
					t.Fatal("wrong task replay")
				}
			}
			samples = append(samples, recoverySample(t, home, event, readOperationState(t, db, "1")))
		}
	}
	out, err := tap.run(command("recovery", "retry", recoveryID), retrySample)
	if measure {
		samples = append(samples, recoverySample(t, home, "returned", readOperationState(t, db, "1")))
		writeOperationTrace(t, "journal", samples)
	}
	pending := list()
	final := readOperationState(t, db, "1")
	var result struct {
		Operation string
		Resource  string `json:"resource_type"`
		ID        uint64
		Details   struct {
			Replayed    *bool
			OperationID string `json:"operation_id"`
		}
		Error struct{ Code, Message string }
	}
	if e := json.Unmarshal(out, &result); e != nil {
		t.Fatalf("retry response: %s: %v", out, e)
	}
	outcome := 0
	if err == nil && result.Operation == "committed" && result.ID == 1 && result.Resource == "task" && result.Details.OperationID == recoveryID && result.Details.Replayed != nil {
		outcome = 1
		if *result.Details.Replayed {
			outcome = 2
		}
	} else if err != nil && result.Error.Code == "recovery_failed" {
		switch result.Error.Message {
		case "server error: Version conflict":
			outcome = 3
		case "server error: Task not found":
			outcome = 4
		}
	}
	if peer != 0 && !committed {
		if outcome != peer+2 || pending != 1 || final != afterPeer || final.Receipts != 0 || final.Files != 0 {
			t.Fatalf("stale retry: %v %s pending=%d %+v", err, out, pending, final)
		}
		if out, err := command("recovery", "discard", recoveryID).CombinedOutput(); err != nil || list() != 0 {
			t.Fatalf("discard: %v %s", err, out)
		}
	} else {
		if outcome != 1+before.Receipts || pending != 0 || final.Receipts != 1 {
			t.Fatalf("retry: %v %s pending=%d %+v", err, out, pending, final)
		}
		if committed {
			if final != afterPeer {
				t.Fatalf("replay changed durable rows: %+v", final)
			}
		} else if final.History != 2 || final != readOperationState(t, db, attachment) {
			t.Fatalf("missing attachment: %+v", final)
		}
		if (peer != 2 && (final.Tasks != 1 || final.Files != 1)) || (peer == 2 && (final.Tasks != 0 || final.Files != 0)) {
			t.Fatalf("wrong task state: %+v", final)
		}
	}
	if len(writes) != 1 {
		t.Fatalf("expected exactly one retry frame, got %d", len(writes))
	}
	wire := <-writes
	if len(wire) < 30 || fmt.Sprintf("%x", wire[2:18]) != recoveryID || binary.BigEndian.Uint16(wire[18:]) != 0xffff || binary.BigEndian.Uint64(wire[20:]) != uint64(seed.TaskRev) || binary.BigEndian.Uint16(wire[28:]) != protocol.C_UpdateTask || (original != nil && !bytes.Equal(original, wire)) {
		t.Fatalf("retry changed guarded request: original=%x retry=%x", original, wire)
	}
	saved := int(posts.Load())
	if saved != 1 && !(cut == 2 && saved == 2) && !(removed == 1 && !committed && saved == 2) {
		t.Fatalf("unexpected successful upload count: %d", saved)
	}
	if final.Files > 0 {
		if got, err := os.ReadFile(blob); err != nil || !bytes.Equal(got, body) {
			t.Fatal("attachment bytes unavailable")
		}
	}
	return []int{cut, peer, before.Receipts, final.Receipts, final.Tasks, final.Files, saved, pending, outcome, int(changedHandshakes.Load()), removed}
}

// Distinct response layouts not covered by the guarded task model.
func checkOtherWrites(t *testing.T, command func(...string) *exec.Cmd, db, source string, writes, dropped chan []byte, drop *atomic.Uint32) string {
	t.Helper()
	n := 0
	replay := func(ack uint16, resource string, args ...string) string {
		t.Helper()
		n++
		id := fmt.Sprintf("%032x", n)
		drop.Store(uint32(ack))
		out, err := command(append(args, "--recoverable", "--operation-id", id)...).CombinedOutput()
		if err == nil || drop.Load() != 0 || len(writes) != 1 {
			t.Fatalf("did not lose %v ACK: %v %s", args, err, out)
		}
		original := <-writes
		payload := <-dropped
		var want uint64
		switch ack {
		case protocol.S_TaskCreated:
			got, err := protocol.DecodeTaskCreated(payload)
			if err != nil {
				t.Fatal(err)
			}
			want = got.Task.ID
		case protocol.S_AssetCreated:
			got, err := protocol.DecodeAssetCreated(payload)
			if err != nil {
				t.Fatal(err)
			}
			want = got.Asset.AssetID
		case protocol.S_AssetUpdated:
			got, err := protocol.DecodeAssetUpdated(payload)
			if err != nil {
				t.Fatal(err)
			}
			want = got.Asset.AssetID
		}
		before := readOperationState(t, db, "1")
		out, err = command("recovery", "retry", id).CombinedOutput()
		var r struct {
			ID       uint64
			Resource string `json:"resource_type"`
			Details  struct{ Replayed *bool }
		}
		if err != nil || json.Unmarshal(out, &r) != nil || r.Resource != resource || r.ID == 0 || r.ID != want || len(writes) != 1 || !bytes.Equal(original, <-writes) {
			t.Fatalf("retry %v: %v %s", args, err, out)
		}
		if ack == protocol.S_TaskCreated && r.Details.Replayed != nil || ack != protocol.S_TaskCreated && (r.Details.Replayed == nil || !*r.Details.Replayed) {
			t.Fatalf("unexpected receipt: %s", out)
		}
		if before.Receipts != n || readOperationState(t, db, "1") != before {
			t.Fatalf("retry changed %s rows", resource)
		}
		return fmt.Sprint(r.ID)
	}
	replay(protocol.S_TaskCreated, "task", "task", "create", "recover", "--attach", source)
	note := replay(protocol.S_AssetCreated, "note", "note", "create", "seed", "--content", "first")
	if got := replay(protocol.S_AssetUpdated, "note", "note", "update", note, "--content", "second", "--attach", source); got != note {
		t.Fatal("wrong note ID")
	}
	replay(protocol.S_AssetCreated, "file", "file", "upload", source)
	ticket := replay(protocol.S_AssetCreated, "ticket", "ticket", "create", "--title", "test", "--requester", "user@example.test", "--body", "body")
	for _, action := range []string{"reply", "internal-note"} {
		args := []string{"ticket", action, ticket, "--body", "entry"}
		if action == "reply" {
			args = append(args, "--public")
		}
		if got := replay(protocol.S_AssetCreated, "ticket_entry", args...); got == ticket {
			t.Fatal("returned parent ticket ID")
		}
	}
	if out, err := command("recovery", "list").CombinedOutput(); err != nil || string(bytes.TrimSpace(out)) != "[]" {
		t.Fatalf("unresolved writes: %v %s", err, out)
	}
	return ticket
}
