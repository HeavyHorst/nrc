//go:build linux

package e2e

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"maps"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"sync/atomic"
	"syscall"
	"testing"

	protocol "github.com/heavyhorst/nrc/protocol-go"
)

// The CLI has exited and the HTTP fixture is idle. Only its disposable,
// single-content store is passed to the sweep, never the server workdir.
func cliSweep(t *testing.T, blob string, body []byte, home, id, db string, seed operationState) []map[string]string {
	t.Helper()
	digest := sha256.Sum256(body)
	file := fmt.Sprintf("att_%x", digest[:16])
	root := filepath.Dir(blob)
	if filepath.Base(root) != file || filepath.Base(blob) != file {
		t.Fatal("wrong offline store")
	}
	check := fmt.Sprintf(`NOT EXISTS(SELECT 1 FROM operation_receipts WHERE operation_id=x'%s')
		AND NOT EXISTS(SELECT 1 FROM (SELECT file_id FROM task_attachments UNION ALL SELECT file_id FROM asset_attachments
		UNION ALL SELECT file_id FROM customer_project_files) WHERE file_id=CAST('%s' AS BLOB))`, id, file)
	snapshot := func(want map[string]string) map[string]string {
		state := readOperationState(t, db, check)
		paths, err := filepath.Glob(filepath.Join(home, ".config/nrc/recovery-v1/*", id+".pending"))
		if err != nil || len(paths) != 1 {
			t.Fatalf("offline journal paths: %v %v", paths, err)
		}
		// The foreign-scope refusal can leave another scope's lock behind.
		pending, saved, locked := cliDiskAt(t, filepath.Dir(paths[0]), id)
		if state != seed || pending != 1 || saved != 1 || locked != 0 {
			t.Fatal("offline sweep needs an unchanged database and unlocked checkpoint")
		}
		data, err := os.ReadFile(paths[0])
		var entry struct {
			ID        [16]byte
			Uploads   []json.RawMessage
			Confirmed []struct {
				Digest     [32]byte
				Attachment protocol.Attachment
			}
		}
		if err != nil || len(data) <= 32 || sha256.Sum256(data[32:]) != [32]byte(data[:32]) || json.Unmarshal(data[32:], &entry) != nil || fmt.Sprintf("%x", entry.ID) != id || len(entry.Uploads) != 0 || len(entry.Confirmed) != 1 {
			t.Fatal("invalid GC checkpoint")
		}
		confirmed := entry.Confirmed[0]
		if confirmed.Digest != digest || confirmed.Attachment.FileId != file || confirmed.Attachment.Size != uint64(len(body)) {
			t.Fatal("GC candidate differs from confirmed upload")
		}
		files := map[string]string{}
		err = filepath.WalkDir(root, func(path string, d os.DirEntry, err error) error {
			if err != nil || d.IsDir() {
				return err
			}
			if !d.Type().IsRegular() {
				return fmt.Errorf("unexpected GC entry %s", path)
			}
			data, err := os.ReadFile(path)
			files[path[len(root)+1:]] = fmt.Sprintf("%x", data)
			return err
		})
		if err != nil || !maps.Equal(files, want) {
			t.Fatalf("unexpected GC store: %v %v", files, err)
		}
		files["operation"] = fmt.Sprintf("%x", entry.ID)
		files["confirmed"] = confirmed.Attachment.FileId
		files["journal"] = fmt.Sprintf("%x", sha256.Sum256(data))
		files["database"] = fmt.Sprintf("%x", sha256.Sum256([]byte(state.Rows)))
		return files
	}
	before := snapshot(map[string]string{file: fmt.Sprintf("%x", body)})
	cmd := exec.CommandContext(t.Context(), os.Getenv("NRC_CLI_GC"), "0", "-", "young")
	cmd.Dir = root
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("attachment_gc_sweep: %v %s", err, out)
	}
	const batch = ".quarantine/batch-1800000000000000000/"
	manifest := fmt.Sprintf("nrc-attachment-quarantine-v1\ncreated_unix_ns=1800000000000000000\n%s\t%d\n", file, len(body))
	after := snapshot(map[string]string{batch + file: before[file], batch + "manifest.v1": fmt.Sprintf("%x", manifest), batch + "complete": "6f6b0a"})
	if before["journal"] != after["journal"] {
		t.Fatal("GC changed the saved request")
	}
	return []map[string]string{before, after}
}

// Run storeUpload from the frozen proxy package on precisely the request
// inspected by the barrier. The ordinary E2E matrix retains its tiny fixture.
func cliUpload(t *testing.T, r *http.Request, dir string) []byte {
	data, err := io.ReadAll(r.Body)
	if err != nil {
		t.Error(err)
		return nil
	}
	r.Body = io.NopCloser(bytes.NewReader(data))
	cmd := exec.CommandContext(r.Context(), os.Getenv("NRC_CLI_UPLOAD"), "-test.run=^TestCLIUpload$")
	cmd.Dir, cmd.Stdin = dir, bytes.NewReader(data)
	cmd.Env = []string{"CLI_WORKSPACE=" + operationWorkspace, "CLI_CONTENT_TYPE=" + r.Header.Get("Content-Type")}
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Errorf("storeUpload: %v %s", err, out)
		return nil
	}
	reply, err := os.ReadFile(filepath.Join(dir, "upload.json"))
	if err != nil {
		t.Error(err)
	}
	return reply
}

// Block the transport until the test goroutine has inspected the journal and
// SQLite. Never run a Fatal assertion on an HTTP handler goroutine.
type cliTap struct {
	hook atomic.Pointer[func(string, []byte)]
}

func (tap *cliTap) hit(event string, frame []byte) {
	if hook := tap.hook.Load(); hook != nil {
		(*hook)(event, frame)
	}
}

func (tap *cliTap) run(cmd *exec.Cmd, sample func(string, []byte)) ([]byte, error) {
	if sample == nil {
		return cmd.CombinedOutput()
	}
	events := make(chan func())
	stop := make(chan struct{})
	hook := func(event string, frame []byte) {
		release := make(chan struct{})
		select {
		case events <- func() { defer close(release); sample(event, frame) }:
			<-release
		case <-stop:
		}
	}
	tap.hook.Store(&hook)
	defer close(stop)
	defer tap.hook.Store(nil)
	done := make(chan struct{})
	var out []byte
	var err error
	go func() { out, err = cmd.CombinedOutput(); close(done) }()
	for {
		select {
		case f := <-events:
			f()
		case <-done:
			return out, err
		}
	}
}

// Probe the same directory flock as runPending, including after unlink. A
// missing lock file is not evidence that the kernel released a killed owner.
func cliDisk(t *testing.T, home, id string) (pending, saved, locked int) {
	t.Helper()
	locks, err := filepath.Glob(filepath.Join(home, ".config/nrc/recovery-v1/*/lock"))
	if err != nil || len(locks) != 1 {
		t.Fatalf("journal locks: %v %v", locks, err)
	}
	return cliDiskAt(t, filepath.Dir(locks[0]), id)
}

func cliDiskAt(t *testing.T, dir, id string) (pending, saved, locked int) {
	t.Helper()
	f, err := os.OpenFile(filepath.Join(dir, "lock"), os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err == syscall.EWOULDBLOCK {
		locked = 1
	} else if err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(filepath.Join(dir, id+".pending"))
	if os.IsNotExist(err) {
		return 0, 0, locked
	}
	var entry struct {
		ID        [16]byte
		Confirmed []json.RawMessage
	}
	if err != nil || len(data) <= 32 || sha256.Sum256(data[32:]) != [32]byte(data[:32]) || json.Unmarshal(data[32:], &entry) != nil || fmt.Sprintf("%x", entry.ID) != id {
		t.Fatalf("invalid pending journal for %s", id)
	}
	return 1, len(entry.Confirmed), locked
}
