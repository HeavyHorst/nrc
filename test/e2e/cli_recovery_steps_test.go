//go:build linux

package e2e

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"sync/atomic"
	"syscall"
	"testing"
)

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
