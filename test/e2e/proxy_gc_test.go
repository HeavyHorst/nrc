//go:build linux

package e2e

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	protocol "github.com/heavyhorst/nrc/protocol-go"
)

// Only for a stopped writer (SIGSTOP or exited). Opening the original through
// SQLite, even for SELECT, could recover it before attachment-gc sees it.
func readStoppedPublication(t *testing.T, db, effect string) operationState {
	t.Helper()
	copyDB := filepath.Join(t.TempDir(), "workspace.sqlite3")
	read := func(suffix string) ([]byte, bool) {
		data, err := os.ReadFile(db + suffix)
		if suffix != "" && os.IsNotExist(err) {
			return nil, false
		}
		if err != nil {
			t.Fatal(err)
		}
		return data, true
	}
	for _, suffix := range []string{"", "-wal", "-shm"} {
		before, present := read(suffix)
		defer func() {
			after, exists := read(suffix)
			if present != exists || !bytes.Equal(before, after) {
				t.Fatalf("publication probe changed %s%s", db, suffix)
			}
		}()
		// SQLite must rebuild its own WAL index, not reuse the crashed one.
		if present && suffix != "-shm" {
			if err := os.WriteFile(copyDB+suffix, before, 0600); err != nil {
				t.Fatal(err)
			}
		}
	}
	return readOperationState(t, copyDB, effect)
}

func TestStoppedPublicationPreservesWAL(t *testing.T) {
	db := filepath.Join(t.TempDir(), "workspace.sqlite3")
	// Leave the only receipt in the WAL. A normal connection close would
	// checkpoint it and invalidate the fixture.
	out, err := exec.Command("python3", "-I", "-c", `
import os, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
assert db.execute('PRAGMA journal_mode=WAL').fetchone()==('wal',)
for table in ('tasks','assets','edges','history','task_attachments','asset_attachments'):
    db.execute('CREATE TABLE '+table+'(id,updated_at,file_id)')
db.execute('CREATE TABLE operation_receipts(opcode,operation_id,fingerprint)')
db.execute('PRAGMA wal_checkpoint(TRUNCATE)')
db.execute('INSERT INTO operation_receipts VALUES(1,2,3)')
db.commit()
os._exit(0)
`, db).CombinedOutput()
	if err != nil {
		t.Fatalf("create WAL fixture: %v %s", err, out)
	}
	wal, err := os.ReadFile(db + "-wal")
	if err != nil || len(wal) == 0 {
		t.Fatalf("missing fixture WAL: %v", err)
	}
	if got := readStoppedPublication(t, db, "1"); got.Receipts != 1 {
		t.Fatal("probe missed WAL receipt")
	}
	if after, err := os.ReadFile(db + "-wal"); err != nil || !bytes.Equal(after, wal) {
		t.Fatal("probe changed the original WAL")
	}
}

func TestProxyGC(t *testing.T) {
	if os.Getenv("NRC_PUBLICATION_PROXY") == "" {
		t.Skip("run via test/run_proxy_gc.py")
	}
	cli := filepath.Join(t.TempDir(), "nrc")
	build := exec.Command("go", "build", "-o", cli, "./cmd/nrc")
	build.Dir = filepath.Join(repoRootFromThisFile(t), "cli")
	if out, err := build.CombinedOutput(); err != nil {
		t.Fatalf("build CLI: %v %s", err, out)
	}
	lib := buildCommitFault(t)
	var rows, staging [][]int
	for index, stage := range []string{"temp", "blob", "grant", "race", "before", "after", "grant-temp"} {
		t.Run(stage, func(t *testing.T) {
			cut := index + 1
			if stage == "grant-temp" {
				cut = 2
			} // Blob published, grant not yet visible.
			row, sweep := publicationHistory(t, cli, lib, stage, cut, "")
			if stage != "grant-temp" {
				rows = append(rows, row)
			}
			if sweep != nil {
				staging = append(staging, sweep)
			}
		})
	}
	writeOperationTrace(t, "ProxyGC", rows)
	writeOperationTrace(t, "Staging", staging)
	var retries [][]int
	for i, barrier := range []string{"temp", "blob", "grant"} {
		for j, phase := range []string{"before", "after"} {
			t.Run("storage-retry/"+barrier+"/before/"+phase, func(t *testing.T) {
				row, _ := publicationHistory(t, cli, lib, phase, 5+j, barrier)
				retries = append(retries, append([]int{i + 1, j + 1}, row...))
			})
		}
	}
	writeOperationTrace(t, "StorageRetry", retries)
}

func publicationHistory(t *testing.T, cli, lib, stage string, cut int, barrier string) ([]int, []int) {
	dir := t.TempDir()
	files, source, db := filepath.Join(dir, "files"), filepath.Join(dir, "fixture.bin"), operationDB(dir)
	if err := os.Mkdir(files, 0700); err != nil {
		t.Fatal(err)
	}
	body := []byte("shared content\x00\xff")
	digest := sha256.Sum256(body)
	fileID := fmt.Sprintf("att_%x", digest[:16])
	blob := filepath.Join(files, fileID)
	grant := filepath.Join(files, ".workspace-access", fileID, fmt.Sprintf("%x", sha256.Sum256([]byte(operationWorkspace))))
	write := func(path string, data []byte) {
		if err := os.WriteFile(path, data, 0600); err != nil {
			t.Fatal(err)
		}
	}
	write(source, body)
	read := func(path string) []byte {
		data, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		return data
	}
	present := func(path string, want []byte) int {
		if _, err := os.Stat(path); os.IsNotExist(err) {
			return 0
		}
		if !bytes.Equal(read(path), want) {
			t.Fatalf("invalid contents: %s", path)
		}
		return 1
	}
	glob := func(parts ...string) []string {
		paths, err := filepath.Glob(filepath.Join(parts...))
		if err != nil {
			t.Fatal(err)
		}
		return paths
	}
	arm, reached := filepath.Join(dir, "arm"), filepath.Join(dir, "reached")
	var env map[string]string
	if cut >= 5 {
		env = map[string]string{"LD_PRELOAD": lib, "NRC_THREAD_COUNT": "1", "NRC_TEST_COMMIT_KIND": "receipt", "NRC_TEST_COMMIT_DB": db, "NRC_TEST_COMMIT_ARM": arm, "NRC_TEST_COMMIT_REACHED": reached}
	}
	server := startServerInWorkDirWithEnv(t, dir, env)
	t.Cleanup(func() { server.killAndWait(t) })
	c := operationWriter(t)
	sendOperation(t, c, protocol.C_CreateTask, protocol.EncodeTaskCreateWithCorrelation(0, "seed", "", 1, 1), 0)
	mustReadUntilOpcode(t, c, protocol.S_TaskCreated, 12)
	seed := readOperationState(t, db, "1")
	if cut >= 5 && barrier == "" {
		write(arm, []byte("1"+stage))
	}
	port, err := allocateServerPort()
	if err != nil {
		t.Fatal(err)
	}
	addr := fmt.Sprintf("127.0.0.1:%d", port)
	start := func(cmd *exec.Cmd) *bytes.Buffer {
		var log bytes.Buffer
		cmd.Stdout, cmd.Stderr = &log, &log
		if err := cmd.Start(); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() {
			if cmd.ProcessState == nil {
				cmd.Process.Kill()
				cmd.Wait()
			}
		})
		return &log
	}
	kill := func(cmd *exec.Cmd) {
		if err := cmd.Process.Kill(); err != nil {
			t.Fatal(err)
		}
		if err := cmd.Wait(); err == nil || cmd.ProcessState.Sys().(syscall.WaitStatus).Signal() != syscall.SIGKILL {
			t.Fatalf("expected SIGKILL: %v", err)
		}
	}
	direct := cut >= 5 && barrier == ""
	measuring := barrier != ""
	syncPath := filepath.Join(dir, "sync-status")
	gate := func(cmd *exec.Cmd, env string) io.WriteCloser {
		cmd.Env = append(cmd.Env, env)
		pipe, err := cmd.StdinPipe()
		if err != nil {
			t.Fatal(err)
		}
		return pipe
	}
	var publication, submission io.WriteCloser
	launch := func(barrier string) *exec.Cmd {
		cmd := exec.Command(os.Getenv("NRC_PUBLICATION_PROXY"), "-test.run=^TestPublicationProxy$")
		cmd.Dir = dir
		cmd.Env = []string{"NRC_JWT_SECRET=" + e2eJWTSecret, "CUT=" + barrier, "LISTEN=" + addr, fmt.Sprintf("BACKEND=http://127.0.0.1:%d", serverPort)}
		if measuring {
			cmd.Env = append(cmd.Env, "SYNC_BLOB="+filepath.Join("files", fileID), "SYNC_GRANT="+strings.TrimPrefix(grant, dir+"/"))
		}
		if direct && barrier != "" || measuring && (barrier == "temp" || barrier == "blob" || barrier == "grant") {
			publication = gate(cmd, "MEASURE=1")
		}
		log := start(cmd)
		deadline := time.Now().Add(5 * time.Second)
		for {
			conn, err := net.DialTimeout("tcp", addr, 100*time.Millisecond)
			if err == nil {
				conn.Close()
				return cmd
			}
			if time.Now().After(deadline) {
				cmd.Process.Kill()
				cmd.Wait()
				t.Fatalf("proxy startup: %s", log)
			}
			time.Sleep(10 * time.Millisecond)
		}
	}
	initial := stage
	if barrier != "" {
		initial = barrier
	}
	proxy := launch(initial)
	collector := func(args ...string) *exec.Cmd {
		cmd := exec.Command(buildServerBinaryOnce(t), append([]string{"attachment-gc", "--attachments-dir", files}, args...)...)
		cmd.Dir = dir
		return cmd
	}
	gc := func(refusal string, args ...string) {
		cmd := collector(append([]string{"--apply"}, args...)...)
		out, err := cmd.CombinedOutput()
		if (err != nil) != (refusal != "") || !strings.Contains(string(out), refusal) || (refusal == "" && !bytes.Contains(out, []byte("attachment-gc APPLY:"))) {
			t.Fatalf("GC expected %q: %v %s", refusal, err, out)
		}
	}
	command := func(home string, args ...string) *exec.Cmd {
		cfg := filepath.Join(home, ".config/nrc")
		if err := os.MkdirAll(cfg, 0700); err != nil {
			t.Fatal(err)
		}
		write(filepath.Join(cfg, "config.yaml"), []byte(fmt.Sprintf("server: ws://%s/\nworkspace_id: %s\nproxy_url: http://%s\n", addr, operationWorkspace, addr)))
		ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
		t.Cleanup(cancel)
		cmd := exec.CommandContext(ctx, cli, args...)
		cmd.Dir, cmd.Env = home, []string{"HOME=" + home}
		return cmd
	}
	ids := []string{recoveryID}
	if stage == "race" {
		ids = append(ids, "abcdef0123456789abcdef0123456789")
	}
	waitReady := func(name string) {
		deadline := time.Now().Add(10 * time.Second)
		for {
			_, err := os.Stat(filepath.Join(dir, name+".ready"))
			if err == nil {
				return
			}
			if !os.IsNotExist(err) || time.Now().After(deadline) {
				t.Fatalf("waiting for %s: %v", name, err)
			}
			time.Sleep(10 * time.Millisecond)
		}
	}
	var clients []*exec.Cmd
	var logs []*bytes.Buffer
	for i, id := range ids {
		cmd := command(t.TempDir(), "file", "upload", source, "--recoverable", "--operation-id", id)
		if direct {
			submission = gate(cmd, "MEASURE_PENDING="+filepath.Join(dir, "checkpoint.ready"))
		}
		clients = append(clients, cmd)
		logs = append(logs, start(cmd))
		if stage == "race" {
			waitReady(fmt.Sprintf("temp%d", i+1))
		}
	}
	home := clients[0].Dir
	journal := func(home string) []string { return glob(home, ".config/nrc/recovery-v1/*/*.pending") }
	readPending := func(home, id string) (int, []byte) {
		paths := journal(home)
		if len(paths) != 1 || filepath.Base(paths[0]) != id+".pending" {
			t.Fatal(paths)
		}
		data := read(paths[0])
		var entry struct{ Confirmed, Uploads []json.RawMessage }
		if len(data) <= 32 || sha256.Sum256(data[32:]) != [32]byte(data[:32]) || json.Unmarshal(data[32:], &entry) != nil || len(entry.Confirmed)+len(entry.Uploads) != 1 {
			t.Fatal("bad pending journal")
		}
		return len(entry.Confirmed), data
	}
	checkpoint := func() (int, []byte) { return readPending(home, recoveryID) }
	retry := func() *exec.Cmd { return command(home, "recovery", "retry", recoveryID) }
	posts := func() int { return len(read(filepath.Join(dir, "posts"))) }
	locks, blocked, replayed, confirmed, refusals := 0, 0, 0, 0, 0
	var syncLog []byte
	var samples [][]int
	sample := func(action int) {
		if !direct && !measuring && stage != "race" {
			return
		}
		staged, copies := glob(files, ".upload-[0-9]*"), glob(files, ".quarantine/batch-*", fileID)
		for _, path := range append(staged, copies...) {
			if present(path, body) != 1 {
				t.Fatal(path)
			}
		}
		pending, saved, pendingMask := 0, 0, 0
		for i, cmd := range clients {
			if len(journal(cmd.Dir)) != 0 {
				n, _ := readPending(cmd.Dir, ids[i])
				pending++
				pendingMask |= 1 << i
				saved += n
			}
		}
		alive := func(cmd *exec.Cmd) int {
			if cmd.ProcessState != nil {
				return 0
			}
			if err := cmd.Process.Signal(syscall.Signal(0)); err != nil {
				t.Fatal(err)
			}
			return 1
		}
		var state operationState
		if server.exited || action == 5 || action == 6 && direct || action == 17 || action == 21 {
			state = readStoppedPublication(t, db, "1")
		} else {
			state = readOperationState(t, db, "1")
		}
		row := []int{action, len(staged), present(blob, body), present(grant, []byte(operationWorkspace)),
			pending, saved, posts(), state.Receipts, state.Files, len(copies), locks, blocked, replayed, alive(server.cmd), alive(proxy)}
		if measuring {
			status, err := os.ReadFile(syncPath)
			if err != nil && !os.IsNotExist(err) {
				t.Fatal(err)
			}
			if !bytes.HasPrefix(status, syncLog) {
				t.Fatal("sync log truncated")
			}
			code, err := strconv.Atoi("0" + string(status[len(syncLog):]))
			if err != nil {
				t.Fatal(err)
			}
			syncLog = status
			stagedReceipt := 0
			if !server.exited && action != 5 && present(reached, []byte("before:0")) == 1 {
				stagedReceipt = 1
			}
			row = append(row, code, stagedReceipt, refusals)
		}
		if stage == "race" {
			mask := 0
			for i, id := range ids {
				if strings.Contains(state.Identities, strings.ToUpper(id)) {
					mask |= 1 << i
				}
			}
			row = append(row, pendingMask, mask)
		}
		samples = append(samples, row)
	}
	release := func(pipe io.WriteCloser, name string, action int) {
		waitReady(name)
		sample(action)
		if _, err := pipe.Write([]byte{1}); err != nil {
			t.Fatal(err)
		}
	}
	if direct {
		release(publication, "temp", 1)
		release(publication, "blob", 2)
		release(publication, "grant", 3)
		release(submission, "checkpoint", 4)
	}
	if measuring {
		for i, name := range []string{"temp", "blob", "grant"} {
			release(publication, name, i+1)
			if name == barrier {
				break
			}
		}
	}
	crashCommit := func(client *exec.Cmd, phase string) {
		waitForCommitBoundary(t, reached, "before")
		waitRecoveryStop(t, server.cmd)
		if measuring {
			if locks == 0 {
				sample(17) // Published, receipt staged on the writer.
			} else {
				sample(21) // HEAD sync succeeded, receipt staged again.
			}
		}
		if phase == "after" {
			if err := server.cmd.Process.Signal(syscall.SIGCONT); err != nil {
				t.Fatal(err)
			}
			waitForCommitBoundary(t, reached, phase)
			waitRecoveryStop(t, server.cmd)
			sample(5)
		}
		kill(client)
		if direct {
			sample(6)
		}
		gc("requires exclusive storage access")
		locks++
		server.killAndWait(t)
		if server.cmd.ProcessState.Sys().(syscall.WaitStatus).Signal() != syscall.SIGKILL {
			t.Fatal("server not killed")
		}
		sample(7)
		gc("Attachment store is in use")
		locks++
		kill(proxy)
		sample(8)
	}
	var prefix []int
	var saved []byte
	client := clients[0]
	if barrier != "" {
		// Lose the HTTP acknowledgement, then lose the first recovery inside
		// the receipt transaction. Only a rollback guarantees another COMMIT.
		waitRecoveryStop(t, proxy)
		kill(client)
		kill(proxy)
		server.killAndWait(t)
		sample(16)
		temps := glob(files, ".upload-*")
		for _, path := range temps {
			present(path, body)
		}
		active, marked := present(blob, body), present(grant, []byte(operationWorkspace))
		initialSaved, _ := checkpoint()
		if (barrier == "temp") != (len(temps) == 1) || (barrier != "temp") != (active == 1) || (barrier == "grant") != (marked == 1) || initialSaved != 0 || posts() != 1 {
			t.Fatalf("wrong publication cut: %s", barrier)
		}
		prefix = []int{len(temps), active, marked, initialSaved}
		server = startServerInWorkDirWithEnv(t, dir, env)
		if readOperationState(t, db, "1") != seed {
			t.Fatal("write before upload acknowledgement")
		}
		proxy = launch("")
		write(arm, []byte("1before"))
		client = retry()
		start(client)
		crashCommit(client, "before")
		confirmed, saved = checkpoint()
		if confirmed != 1 || posts() != 2 || present(blob, body) != 1 || present(grant, []byte(operationWorkspace)) != 1 {
			t.Fatal("first recovery did not checkpoint publication")
		}
		gc("")
		sample(9)
		server = startServerInWorkDirWithEnv(t, dir, env)
		first := readOperationState(t, db, "1")
		copies := glob(files, ".quarantine/batch-*", fileID)
		if first != seed || present(blob, body) != 0 || len(copies) != 1 || present(copies[0], body) != 1 {
			t.Fatal("first rollback or quarantine failed")
		}
		prefix = append(prefix, confirmed, posts(), first.Receipts, len(copies))
		if err := os.Remove(reached); err != nil {
			t.Fatal(err)
		}
		// Lose the replacement after rename, while only its name is visible.
		proxy = launch("renamed")
		sample(10)
		client = retry()
		start(client)
		waitRecoveryStop(t, proxy)
		kill(client)
		kill(proxy)
		visible := present(blob, body)
		sample(18)
		for _, fault := range []string{"confirm-file", "confirm-directory"} {
			proxy = launch(fault)
			out, err := retry().CombinedOutput()
			if err == nil || !bytes.Contains(out, []byte("checking saved upload: 500")) || readOperationState(t, db, "1") != seed {
				t.Fatalf("%s: unsynced replacement accepted: %v %s", fault, err, out)
			}
			kill(proxy)
			count, data := checkpoint()
			if count != 1 || !bytes.Equal(data, saved) || posts() != 3 {
				t.Fatalf("%s: failed durability check changed the journal or republished", fault)
			}
			confirmed = count
			refusals++
			sample(18 + refusals)
		}
		prefix = append(prefix, visible, posts(), confirmed, refusals)
		proxy = launch("")
		write(arm, []byte("1"+stage))
		client = retry()
		start(client)
	}
	var entities []uint64
	if stage == "race" {
		sample(1)
		for i, cmd := range clients {
			// Both complete temps exist. Release just one publisher at a time
			// through rename, workspace grant, CLI acknowledgement and cleanup.
			for j, name := range []string{"temp", "blob", "grant"} {
				key := fmt.Sprintf("%s%d", name, i+1)
				waitReady(key)
				if j > 0 {
					sample(j + 1)
				}
				write(filepath.Join(dir, key+".release"), nil)
			}
			var result struct{ ID uint64 }
			if err := cmd.Wait(); err != nil || json.Unmarshal(logs[i].Bytes(), &result) != nil || result.ID == 0 {
				t.Fatalf("publisher: %v %s", err, logs[i])
			}
			entities = append(entities, result.ID)
			sample(16)
		}
		if entities[0] == entities[1] {
			t.Fatal("distinct File operations collapsed")
		}
		sample(6)
		sample(10)
	} else {
		if cut <= 3 {
			waitRecoveryStop(t, proxy)
			kill(proxy)
			if err := clients[0].Wait(); err == nil || !strings.Contains(logs[0].String(), "recovery_failed") {
				t.Fatalf("lost HTTP response: %v %s", err, logs[0])
			}
		} else {
			crashCommit(client, stage)
		}
		var data []byte
		confirmed, data = checkpoint()
		if barrier != "" && (!bytes.Equal(data, saved) || posts() != 3) {
			t.Fatal("second recovery changed the checkpoint or failed to republish")
		}
	}
	active, marked := present(blob, body), present(grant, []byte(operationWorkspace))
	temps := glob(files, ".upload-[0-9]*") // Exclude the staging GC directory .upload-quarantine.
	markers := glob(filepath.Dir(grant), ".upload-*")
	if (stage == "grant-temp" && len(markers) != 1) || (stage != "grant-temp" && len(markers) != 0) {
		t.Fatal(markers)
	}
	for _, path := range temps {
		present(path, body)
	}
	if (cut == 1) != (len(temps) == 1) || (cut >= 2) != (active == 1) || (cut >= 3) != (marked == 1) || (cut >= 5) != (confirmed == 1) {
		t.Fatalf("wrong cut %d: temporary=%d active=%d grant=%d confirmed=%d", cut, len(temps), active, marked, confirmed)
	}
	if cut >= 5 {
		gc("")
		sample(9)
		if measuring {
			if err := os.Remove(reached); err != nil {
				t.Fatal(err)
			}
		}
		server = startServerInWorkDirWithEnv(t, dir, nil)
	}
	quarantine := glob(files, ".quarantine/batch-*", fileID)
	for _, path := range quarantine {
		present(path, body)
	}
	remaining := present(blob, body)
	before := readOperationState(t, db, "1")
	if cut < 4 || cut == 5 {
		if before != seed {
			t.Fatal("unexpected early write")
		}
	}
	if stage != "race" {
		proxy = launch("")
		sample(10)
		if cut >= 5 {
			if err := os.Remove(source); err != nil {
				t.Fatal(err)
			}
		}
		if stage == "before" {
			_, prior := checkpoint()
			attempts := posts()
			out, err := retry().CombinedOutput()
			count, data := checkpoint()
			if err == nil || !bytes.Contains(out, []byte("saved upload missing")) || count != 1 || !bytes.Equal(prior, data) || posts() != attempts || readOperationState(t, db, "1") != seed {
				t.Fatalf("missing source: %v %s", err, out)
			}
			blocked++
			sample(11)
			write(source, body)
		}
		cmd := retry()
		if cut == 5 {
			submission = gate(cmd, "MEASURE_PENDING="+filepath.Join(dir, "replacement.ready"))
		}
		log := start(cmd)
		if cut == 5 {
			release(submission, "replacement", 12)
		}
		err := cmd.Wait()
		out := log.Bytes()
		var result struct {
			ID        uint64
			Operation string
			Details   struct {
				Replayed *bool
				ID       string `json:"operation_id"`
			}
		}
		if err != nil || json.Unmarshal(out, &result) != nil || result.ID == 0 || result.Operation != "committed" || result.Details.ID != recoveryID || result.Details.Replayed == nil {
			t.Fatalf("retry: %v %s", err, out)
		}
		if *result.Details.Replayed {
			replayed++
		}
		entities = append(entities, result.ID)
	}
	pending := 0
	for _, cmd := range clients {
		pending += len(journal(cmd.Dir))
	}
	var predicates []string
	for i, id := range ids {
		predicates = append(predicates, fmt.Sprintf(`EXISTS(SELECT 1 FROM operation_receipts r JOIN assets a ON r.result=a.id JOIN asset_attachments f ON f.asset_id=a.id WHERE r.operation_id=x'%s' AND r.opcode=%d AND a.id=x'%016x' AND a.asset_type=%d AND f.ordinal=0 AND f.file_id=CAST('%s' AS BLOB) AND f.size=x'%016x' AND EXISTS(SELECT 1 FROM history WHERE entity_kind=2 AND entity_id=a.id))`, id, protocol.C_CreateAsset, entities[i], protocol.AssetTypeFile, fileID, len(body)))
	}
	state := readOperationState(t, db, strings.Join(predicates, " AND "))
	if state.Assets != len(ids) || state.Files != len(ids) || state.History != seed.History+len(ids) || state.Receipts != len(ids) || (cut == 6 && state != before) {
		t.Fatalf("invalid File effects: %+v", state)
	}
	if present(blob, body) != 1 || present(grant, []byte(operationWorkspace)) != 1 || pending != 0 {
		t.Fatal("incomplete recovery before final GC")
	}
	if stage != "race" {
		sample(13)
	}
	server.killAndWait(t)
	kill(proxy)
	if !measuring {
		sample(14)
	}
	var sweep []int
	if stage == "temp" || stage == "grant-temp" {
		paths, payload, scope := temps, body, "blob"
		if stage == "grant-temp" {
			paths, payload, scope = markers, []byte(operationWorkspace), fileID
		}
		path := paths[0]
		control := filepath.Join(filepath.Dir(path), ".upload-keep")
		write(control, []byte("keep"))
		// Leave work for the restarted collector, regardless of directory order.
		other := filepath.Join(filepath.Dir(path), ".upload-0")
		if other == path {
			other = filepath.Join(filepath.Dir(path), ".upload-1")
		}
		partial := []byte("partial")
		write(other, partial)
		sources := func() int { return present(path, payload) + 2*present(other, partial) }
		sweep = []int{cut, active, sources()}
		var first string
		var readings [][]int
		eligible := 0
		observe := func(step int) {
			copies := glob(files, ".upload-quarantine", "*")
			mask := 0
			for _, copy := range copies {
				switch {
				case strings.HasSuffix(copy, "-"+scope+filepath.Base(path)) && present(copy, payload) == 1 && mask&1 == 0:
					mask |= 1
				case strings.HasSuffix(copy, "-"+scope+filepath.Base(other)) && present(copy, partial) == 1 && mask&2 == 0:
					mask |= 2
				default:
					t.Fatal(copy)
				}
			}
			if len(copies) == 1 && first == "" {
				first = copies[0]
			}
			if len(copies) == 2 && copies[0] != first && copies[1] != first {
				t.Fatal("retry reset retention")
			}
			if present(blob, body) != 1 || present(grant, []byte(operationWorkspace)) != 1 || present(control, []byte("keep")) != 1 {
				t.Fatal("sweep changed published or unrelated data")
			}
			src := sources()
			readings = append(readings, []int{step, src, mask, eligible})
			if step != 1 && step != 3 && step != 6 {
				sweep = append(sweep, src, mask)
			}
		}
		observe(1)
		if out, err := collector().CombinedOutput(); err != nil || !bytes.Contains(out, []byte("upload staging: quarantine=2 ")) {
			t.Fatalf("dry run: %v %s", err, out)
		}
		observe(2)
		cmd := collector("--apply")
		cmd.Env = append(os.Environ(), "NRC_STOP_STAGING=1")
		start(cmd)
		waitRecoveryStop(t, cmd)
		observe(3)
		kill(cmd)
		observe(4)
		gc("")
		observe(5)
		if out, err := collector("--retention-days", "0").CombinedOutput(); err != nil || !bytes.Contains(out, []byte(" expire=2\n")) {
			t.Fatalf("expiry preview: %v %s", err, out)
		}
		eligible = 1
		observe(6)
		for i := range 2 {
			gc("", "--retention-days", "0")
			observe(7 + i)
		}
		writeOperationTrace(t, fmt.Sprintf("staging%d", cut), readings)
	} else {
		gc("")
	}
	if state != readStoppedPublication(t, db, strings.Join(predicates, " AND ")) {
		t.Fatal("offline sweep changed File records")
	}
	if direct || stage == "race" {
		sample(15)
		writeOperationTrace(t, fmt.Sprintf("publication%d", cut), samples)
	}
	if measuring {
		writeOperationTrace(t, fmt.Sprintf("retry-%s-%s", barrier, stage), samples)
	}
	proxy = launch("")
	resp, err := (&http.Client{Timeout: 5 * time.Second}).Get("http://" + addr + "/files/" + fileID)
	if err != nil {
		t.Fatal(err)
	}
	data, err := io.ReadAll(resp.Body)
	resp.Body.Close()
	if err != nil || resp.StatusCode != 200 || !bytes.Equal(data, body) || len(glob(files, "att_*")) != 1 {
		t.Fatalf("download after GC: %v %s", err, resp.Status)
	}
	kill(proxy)
	if barrier != "" {
		if remaining != cut-5 || len(quarantine) != 2-remaining || before.Receipts != remaining || replayed != remaining || posts() != 4-remaining || present(grant, []byte(operationWorkspace)) != 1 {
			t.Fatal("unexpected repeated recovery outcome")
		}
		return append(prefix, confirmed, locks, remaining, len(quarantine), before.Receipts, blocked, posts(), replayed, state.Receipts, pending, present(blob, body)), nil
	}
	return []int{cut, len(ids), len(temps), active, marked, confirmed, locks, remaining, len(quarantine), before.Receipts, blocked, posts(), replayed, state.Receipts, pending, present(blob, body)}, sweep
}
