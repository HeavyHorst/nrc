//go:build linux

package e2e

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"

	protocol "github.com/heavyhorst/nrc/protocol-go"
)

// Stop at HTTP save, before forwarding, or after the server has replied.
// A killed client's buffered frame must never be forwarded on release.
type retryGate struct {
	at      int
	arrived chan []byte
	release chan struct{}
	drop    bool
}

func (g *retryGate) hold(at int, data []byte) bool {
	if g == nil || g.at != at {
		return false
	}
	select {
	case g.arrived <- data:
	case <-g.release:
	}
	<-g.release
	return g.drop
}

func checkRetries(t *testing.T, p recoveryProbe) [][]int {
	var rows [][]int
	for first := 1; first <= 3; first++ {
		for second := 1; second <= 3; second++ {
			if first == 3 && second == 1 { // Never remove a referenced blob.
				continue
			}
			for copies := 0; copies <= 1; copies++ {
				rows = append(rows, retryHistory(t, p, first, second, copies))
			}
		}
	}
	return rows
}

func retryHistory(t *testing.T, p recoveryProbe, first, second, copies int) []int {
	id := fmt.Sprintf("%032x", 100*first+10*second+copies)
	t.Logf("retry cuts %d,%d independent copies=%d", first, second, copies)
	seed := readOperationState(t, p.db, "1")
	startPosts := p.posts.Load()
	body := []byte("File " + id)
	if err := os.WriteFile(p.source, body, 0600); err != nil {
		t.Fatal(err)
	}
	digest := sha256.Sum256(body)
	fileID := fmt.Sprintf("att_%x", digest[:16])
	blob := filepath.Join(filepath.Dir(p.source), fileID)
	create := p.command("file", "upload", p.source, "--recoverable", "--operation-id", id)
	retry := func() *exec.Cmd { return p.command("recovery", "retry", id) }
	var original []byte
	var entity uint64
	var committed operationState
	checkDB := func() int {
		t.Helper()
		if entity == 0 {
			if readOperationState(t, p.db, "1") != seed {
				t.Fatal("write before forwarding")
			}
			return 0
		}
		predicate := fmt.Sprintf(`EXISTS(SELECT 1 FROM operation_receipts r JOIN assets a ON a.id=r.result
			JOIN asset_attachments f ON f.asset_id=a.id WHERE r.operation_id=x'%s' AND r.opcode=%d
			AND EXISTS(SELECT 1 FROM history WHERE entity_kind=2 AND entity_id=a.id)
			AND a.id=x'%016x' AND a.asset_type=%d AND f.ordinal=0 AND f.file_id=CAST('%s' AS BLOB)
			AND f.filename=CAST('fixture.bin' AS BLOB) AND f.size=x'%016x')`, id, protocol.C_CreateAsset, entity, protocol.AssetTypeFile, fileID, len(body))
		state := readOperationState(t, p.db, predicate)
		if state.Assets != seed.Assets+1 || state.Files != seed.Files+1 || state.History != seed.History+1 || state.Receipts != seed.Receipts+1 {
			t.Fatal("expected a single File commit")
		}
		if committed != (operationState{}) && state != committed {
			t.Fatal("replay changed SQLite rows")
		}
		committed = state
		return state.Receipts - seed.Receipts
	}
	journal := func(home string) ([]byte, int) {
		t.Helper()
		paths, err := filepath.Glob(filepath.Join(home, ".config/nrc/recovery-v1/*", id+".pending"))
		if err != nil || len(paths) != 1 {
			t.Fatalf("missing journal: %v %v", paths, err)
		}
		data, err := os.ReadFile(paths[0])
		var j struct {
			ID                 [16]byte
			Request            protocol.Message
			Confirmed, Uploads []json.RawMessage
		}
		if err != nil || len(data) <= 32 || sha256.Sum256(data[32:]) != [32]byte(data[:32]) || json.Unmarshal(data[32:], &j) != nil || fmt.Sprintf("%x", j.ID) != id || j.Request.Opcode != protocol.C_CreateAsset || len(j.Confirmed)+len(j.Uploads) != 1 {
			t.Fatal("bad checkpoint")
		}
		frame, err := protocol.EncodeOperation(j.Request.Opcode, j.Request.Data, j.ID)
		if err != nil {
			t.Fatal(err)
		}
		if original == nil {
			original = binary.BigEndian.AppendUint16(nil, protocol.C_Operation)
			original = append(original, frame...)
		}
		if !bytes.Equal(original[2:], frame) {
			t.Fatal("request changed across crashes")
		}
		return data, len(j.Confirmed)
	}
	busy := 0
	checkLocked := func(owner *exec.Cmd, final bool) {
		t.Helper()
		before, saved := journal(owner.Dir)
		if final && saved != 1 {
			t.Fatal("final request sent without durable upload checkpoint")
		}
		attempts, writes := p.attempts.Load(), len(p.writes)
		contender := retry()
		contender.Dir, contender.Env = owner.Dir, owner.Env
		out, err := contender.CombinedOutput()
		var failure struct {
			Error struct{ Code, Message string }
		}
		after, _ := journal(owner.Dir)
		if err == nil || json.Unmarshal(out, &failure) != nil || failure.Error.Code != "recovery_failed" || !bytes.HasPrefix([]byte(failure.Error.Message), []byte("cannot lock recovery journal:")) || !bytes.Equal(before, after) || attempts != p.attempts.Load() || writes != len(p.writes) {
			t.Fatalf("competing retry crossed journal lock: %v %s", err, out)
		}
		busy++
	}
	interrupt := func(cmd *exec.Cmd, at int) (int, int) {
		t.Helper()
		g := &retryGate{at, make(chan []byte, 1), make(chan struct{}), true}
		p.gate.Store(g)
		defer close(g.release)
		defer p.gate.Store(nil)
		var log bytes.Buffer
		cmd.Stdout, cmd.Stderr = &log, &log
		if err := cmd.Start(); err != nil {
			t.Fatal(err)
		}
		done := make(chan error, 1)
		go func() { done <- cmd.Wait(); close(done) }()
		defer func() {
			select {
			case <-done:
			default:
				cmd.Process.Kill()
				<-done
			}
		}()
		var response []byte
		select {
		case response = <-g.arrived:
		case err := <-done:
			t.Fatalf("exited before cut %d: %v %s", at, err, log.String())
		}
		if cmd != create {
			checkLocked(cmd, false)
		}
		if err := cmd.Process.Kill(); err != nil {
			t.Fatal(err)
		}
		if err := <-done; err == nil || cmd.ProcessState.ExitCode() != -1 {
			t.Fatal("CLI was not killed")
		}
		_, saved := journal(cmd.Dir)
		if at >= 2 && (len(p.writes) != 1 || !bytes.Equal(original, <-p.writes)) || len(p.writes) != 0 {
			t.Fatal("unexpected recovery frame")
		}
		if at == 3 {
			if entity == 0 {
				a, err := protocol.DecodeAssetCreated(response[2:])
				if binary.BigEndian.Uint16(response) != protocol.S_AssetCreated || err != nil || a.Asset.AssetID == 0 {
					t.Fatal("missing File ACK")
				}
				entity = a.Asset.AssetID
			} else {
				r, err := protocol.DecodeOperationReplay(response[2:])
				if binary.BigEndian.Uint16(response) != protocol.S_OperationReplay || err != nil || r.EntityID != entity || r.Opcode != protocol.C_CreateAsset {
					t.Fatal("wrong replay ACK")
				}
			}
		}
		return saved, checkDB()
	}
	if saved, receipt := interrupt(create, 1); saved != 0 || receipt != 0 {
		t.Fatal("premature checkpoint")
	}
	saved1, receipt1 := interrupt(retry(), first)
	posts1 := int(p.posts.Load() - startPosts)
	removed := 0
	if first == 2 && second == 1 {
		if err := os.Remove(blob); err != nil {
			t.Fatal(err)
		}
		removed = 1
	}
	saved2, receipt2 := interrupt(retry(), second)
	posts2 := int(p.posts.Load() - startPosts)
	// Independent homes cannot coordinate via flock. Neither frame may reach
	// SQLite until both processes have submitted the same operation.
	commands := []*exec.Cmd{retry()}
	if copies == 1 {
		other := retry()
		other.Dir = t.TempDir()
		if err := os.CopyFS(other.Dir, os.DirFS(create.Dir)); err != nil {
			t.Fatal(err)
		}
		other.Env = []string{"HOME=" + other.Dir}
		commands = append(commands, other)
	}
	g := &retryGate{2, make(chan []byte, 2), make(chan struct{}), true}
	p.gate.Store(g)
	defer func() {
		if held := p.gate.Swap(nil); held != nil {
			close(held.release)
		}
	}()
	logs := make([]bytes.Buffer, len(commands))
	for i, cmd := range commands {
		cmd.Stdout, cmd.Stderr = &logs[i], &logs[i]
		if err := cmd.Start(); err != nil {
			t.Fatal(err)
		}
		defer func() {
			if cmd.ProcessState == nil {
				cmd.Process.Kill()
				cmd.Wait()
			}
		}()
	}
	for range commands {
		select {
		case frame := <-g.arrived:
			if !bytes.Equal(frame, original) || !bytes.Equal(<-p.writes, original) {
				t.Fatal("different final request")
			}
		case <-time.After(10 * time.Second):
			t.Fatal("retry rendezvous timed out")
		}
	}
	for _, cmd := range commands {
		checkLocked(cmd, true)
	}
	checkDB()
	acks := &retryGate{3, make(chan []byte, 2), make(chan struct{}), true}
	p.gate.Store(acks)
	g.drop = false
	close(g.release)
	for range commands {
		select {
		case <-acks.arrived:
		case <-time.After(10 * time.Second):
			t.Fatal("final acknowledgement timed out")
		}
	}
	for _, cmd := range commands {
		checkLocked(cmd, true)
	}
	p.gate.Store(nil)
	acks.drop = false
	close(acks.release)
	fresh, replays, pending := 0, 0, 0
	for i, cmd := range commands {
		var result struct {
			Operation string
			ID        uint64
			Resource  string `json:"resource_type"`
			Details   struct {
				Replayed *bool
				ID       string `json:"operation_id"`
			}
		}
		if err := cmd.Wait(); err != nil || json.Unmarshal(logs[i].Bytes(), &result) != nil || result.Operation != "committed" || result.Resource != "file" || result.Details.ID != id || result.Details.Replayed == nil || result.ID == 0 || entity != 0 && result.ID != entity {
			t.Fatalf("retry %d: %v %s", i, err, logs[i].String())
		}
		entity = result.ID
		if *result.Details.Replayed {
			replays++
		} else {
			fresh++
		}
		entries, err := filepath.Glob(filepath.Join(cmd.Dir, ".config/nrc/recovery-v1/*/*.pending"))
		if err != nil {
			t.Fatal(err)
		}
		pending += len(entries)
	}
	if data, err := os.ReadFile(blob); err != nil || !bytes.Equal(data, body) || len(p.writes) != 0 {
		t.Fatal("bad final upload or extra write")
	}
	return []int{first, copies, second, saved1, receipt1, posts1, saved2, receipt2, posts2, removed, busy, int(p.posts.Load() - startPosts), fresh, replays, pending, checkDB()}
}
