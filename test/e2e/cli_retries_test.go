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
	"syscall"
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

func waitRecoveryStop(t *testing.T, cmd *exec.Cmd) {
	t.Helper()
	path := fmt.Sprintf("/proc/%d/status", cmd.Process.Pid)
	// The collector can still be starting alongside other live campaigns.
	deadline := time.Now().Add(20 * time.Second)
	for {
		status, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		if bytes.Contains(status, []byte("\nState:\tT (stopped)")) {
			return
		}
		if bytes.Contains(status, []byte("\nState:\tZ")) || time.Now().After(deadline) {
			t.Fatalf("process %d did not stop: %s", cmd.Process.Pid, status)
		}
		time.Sleep(time.Millisecond)
	}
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
	blob := filepath.Join(p.uploads, fileID, fileID)
	create := p.command("file", "upload", p.source, "--recoverable", "--operation-id", id)
	retry := func() *exec.Cmd { return p.command("recovery", "retry", id) }
	var original []byte
	var entity uint64
	var committed operationState
	order := 0
	checkDB := func() int {
		t.Helper()
		if entity == 0 && committed == (operationState{}) {
			if readOperationState(t, p.db, "1") != seed {
				t.Fatal("write before forwarding")
			}
			return 0
		}
		predicate := fmt.Sprintf(`EXISTS(SELECT 1 FROM operation_receipts r JOIN assets a ON a.id=r.result
			JOIN asset_attachments f ON f.asset_id=a.id WHERE r.operation_id=x'%s' AND r.opcode=%d
			AND EXISTS(SELECT 1 FROM history WHERE entity_kind=2 AND entity_id=a.id)
			AND (%d=0 OR a.id=x'%016x') AND a.asset_type=%d AND f.ordinal=0 AND f.file_id=CAST('%s' AS BLOB)
			AND f.filename=CAST('fixture.bin' AS BLOB) AND f.size=x'%016x')`, id, protocol.C_CreateAsset, entity, entity, protocol.AssetTypeFile, fileID, len(body))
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
	var steps [][]any
	measure := first == 2 && (p.crash == nil && copies == 0 && (second == 1 || second == 3) || p.crash != nil && !p.crash.serverFirst)
	sample := func(event string, cmd *exec.Cmd) {
		if !measure {
			return
		}
		pending, saved, locked := cliDisk(t, cmd.Dir, id)
		active := 0
		if data, err := os.ReadFile(blob); err == nil && bytes.Equal(data, body) {
			active = 1
		} else if !os.IsNotExist(err) {
			t.Fatal("bad active File")
		}
		row := []any{event, pending, saved, locked, p.posts.Load() - startPosts, active, busy}
		if event != "serverKilled" { // Do not reopen SQLite ahead of server restart.
			state := readOperationState(t, p.db, "1")
			row = append(row, state.Receipts-seed.Receipts, state.Files-seed.Files)
		}
		steps = append(steps, row)
	}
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
		if at >= 4 {
			p.crash.wait()
			sample(map[int]string{4: "precommit", 5: "committed"}[at], cmd)
			if p.crash.serverFirst {
				// The CLI must not consume EOF and exit normally before its kill.
				if err := cmd.Process.Signal(syscall.SIGSTOP); err != nil {
					t.Fatal(err)
				}
				waitRecoveryStop(t, cmd)
				p.crash.kill()
				order = 1
			}
		} else {
			select {
			case response = <-g.arrived:
			case err := <-done:
				t.Fatalf("exited before cut %d: %v %s", at, err, log.String())
			}
			sample(map[int]string{1: "post", 2: "wire", 3: "ack"}[at], cmd)
			if cmd != create {
				checkLocked(cmd, false)
				sample("busy", cmd)
			}
		}
		if err := cmd.Process.Kill(); err != nil {
			t.Fatal(err)
		}
		if err := <-done; err == nil || cmd.ProcessState.Sys().(syscall.WaitStatus).Signal() != syscall.SIGKILL {
			t.Fatal("CLI was not killed")
		}
		_, saved := journal(cmd.Dir)
		sample("cliKilled", cmd)
		if at >= 4 {
			if order == 0 {
				p.crash.kill()
				sample("serverKilled", cmd)
			}
			p.crash.restart()
			state := readOperationState(t, p.db, "1")
			if state != seed {
				committed = state
			}
		}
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
		evidence := cliSweep(t, blob, body, create.Dir, id, p.db, seed)
		removed = 1
		sample("removed", create)
		if measure {
			steps[len(steps)-1] = append(steps[len(steps)-1], evidence)
		}
	}
	saved2, receipt2 := interrupt(retry(), second)
	if p.crash != nil && (receipt2 != second-4 || saved2 != 1) {
		t.Fatalf("cut %d: reopened receipts=%d, confirmed uploads=%d", second, receipt2, saved2)
	}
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
		sample("reopened", create)
		sample("copy", other)
	}
	g := &retryGate{2, make(chan []byte, 2), make(chan struct{}), true}
	p.gate.Store(g)
	defer func() {
		if held := p.gate.Swap(nil); held != nil {
			close(held.release)
		}
	}()
	logs := make([]bytes.Buffer, len(commands))
	var firstWire, firstAck *retryGate
	// For the sampled two-home run, identify each client without changing its
	// frame. Still hold both writes before forwarding and both replies before
	// cleanup. Other schedules retain their original unconstrained race.
	if measure && copies == 1 {
		firstWire = &retryGate{2, make(chan []byte, 1), make(chan struct{}), true}
		firstAck = &retryGate{3, make(chan []byte, 1), make(chan struct{}), true}
		p.gate.Store(firstWire)
	}
	var owner *retryGate
	if measure && copies == 0 {
		owner = &retryGate{6, make(chan []byte, 1), make(chan struct{}), false}
		p.gate.Store(owner)
	}
	waitFrame := func(gate *retryGate) []byte {
		select {
		case frame := <-gate.arrived:
			return frame
		case <-time.After(10 * time.Second):
			t.Fatal("retry rendezvous timed out")
			return nil
		}
	}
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
		if owner != nil {
			waitFrame(owner)
			sample("owner", cmd)
			p.gate.Store(g)
			close(owner.release)
		}
		if firstWire != nil && i == 0 {
			if !bytes.Equal(waitFrame(firstWire), original) || !bytes.Equal(<-p.writes, original) {
				t.Fatal("different first request")
			}
			p.gate.Store(g)
			checkLocked(cmd, true)
			sample("submit0", cmd)
		}
	}
	for i := range commands {
		if firstWire != nil && i == 0 {
			continue
		}
		if !bytes.Equal(waitFrame(g), original) || !bytes.Equal(<-p.writes, original) {
			t.Fatal("different final request")
		}
		if firstWire == nil {
			sample("submit0", commands[i])
		}
	}
	for i, cmd := range commands {
		if firstWire != nil && i == 0 {
			continue
		}
		checkLocked(cmd, true)
		if firstWire != nil {
			sample("submit1", cmd)
		} else {
			sample("probe", cmd)
		}
	}
	checkDB()
	acks := &retryGate{3, make(chan []byte, 2), make(chan struct{}), true}
	observeAck := func(frame []byte, cmd *exec.Cmd) {
		if !measure {
			return
		}
		switch binary.BigEndian.Uint16(frame) {
		case protocol.S_AssetCreated:
			a, err := protocol.DecodeAssetCreated(frame[2:])
			if err != nil || a.Asset.AssetID == 0 {
				t.Fatal("invalid fresh File ACK")
			}
			entity = a.Asset.AssetID
			sample("fresh", cmd)
		case protocol.S_OperationReplay:
			r, err := protocol.DecodeOperationReplay(frame[2:])
			if err != nil || r.EntityID == 0 || r.Opcode != protocol.C_CreateAsset || entity != 0 && entity != r.EntityID {
				t.Fatal("invalid File replay")
			}
			entity = r.EntityID
			sample("replay", cmd)
		default:
			t.Fatal("unexpected File ACK")
		}
		checkDB()
	}
	if firstWire != nil {
		p.gate.Store(firstAck)
		firstWire.drop = false
		close(firstWire.release)
		observeAck(waitFrame(firstAck), commands[0])
	}
	p.gate.Store(acks)
	g.drop = false
	close(g.release)
	for i, cmd := range commands {
		if firstWire != nil && i == 0 {
			continue
		}
		observeAck(waitFrame(acks), cmd)
	}
	if firstAck == nil {
		for _, cmd := range commands {
			checkLocked(cmd, true)
			sample("probe", cmd)
		}
		p.gate.Store(nil)
		acks.drop = false
		close(acks.release)
	}
	fresh, replays, pending := 0, 0, 0
	for i, cmd := range commands {
		if firstAck != nil {
			checkLocked(cmd, true)
			gate := firstAck
			if i == 1 {
				gate = acks
				p.gate.Store(nil)
			}
			gate.drop = false
			close(gate.release)
		}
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
		sample(fmt.Sprintf("exit%d", i), cmd)
	}
	if measure {
		writeOperationTrace(t, fmt.Sprintf("Retry%dSteps", second), steps)
	}
	if data, err := os.ReadFile(blob); err != nil || !bytes.Equal(data, body) || len(p.writes) != 0 {
		t.Fatal("bad final upload or extra write")
	}
	if p.crash != nil {
		return []int{second, order, first, saved1, posts1, saved2, receipt2, posts2, busy, int(p.posts.Load() - startPosts), fresh, replays, pending, checkDB()}
	}
	return []int{first, copies, second, saved1, receipt1, posts1, saved2, receipt2, posts2, removed, busy, int(p.posts.Load() - startPosts), fresh, replays, pending, checkDB()}
}
