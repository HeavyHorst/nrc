//go:build linux

package e2e

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"testing"

	protocol "github.com/heavyhorst/nrc/protocol-go"
)

func checkRecords(t *testing.T, p recoveryProbe, ticket bool) [][]int {
	var rows [][]int
	for kind := 1; kind <= 3; kind++ {
		for cut := 1; cut <= 2; cut++ {
			for peer := 0; peer <= 2; peer++ {
				if peer != 0 && (kind == 1 || kind == 3 && !ticket) {
					continue
				}
				if !t.Run(fmt.Sprintf("kind%d/cut%d/peer%d", kind, cut, peer), func(t *testing.T) {
					rows = append(rows, checkRecordRetry(t, p, ticket, kind, cut, peer))
				}) {
					return rows // The shared journal may still contain the failed write.
				}
			}
		}
	}
	return rows
}

func checkRecordRetry(t *testing.T, p recoveryProbe, ticket bool, kind, cut, peer int) []int {
	id := fmt.Sprintf("%032x", kind*100+cut*10+peer)
	run := func(args ...string) []byte {
		t.Helper()
		out, err := p.command(args...).CombinedOutput()
		if err != nil {
			t.Fatalf("%v: %v %s", args, err, out)
		}
		return out
	}
	wire := func() []byte {
		t.Helper()
		if len(p.writes) != 1 {
			t.Fatalf("expected one write, got %d", len(p.writes))
		}
		return <-p.writes
	}
	pending := func() int {
		t.Helper()
		out := run("recovery", "list")
		var list []struct {
			ID string `json:"operation_id"`
		}
		if json.Unmarshal(out, &list) != nil || list == nil || len(list) > 1 || len(list) == 1 && list[0].ID != id {
			t.Fatalf("unexpected recovery list: %s", out)
		}
		return len(list)
	}

	entry, update := ticket && kind != 1, !ticket && kind == 2
	resource, targetType := "note", protocol.AssetTypeNote
	args := []string{"note", "create", "seed", "--content", "first"}
	if ticket {
		resource, targetType = "ticket", protocol.AssetTypeTicket
		args = []string{"ticket", "create", "--title", "seed", "--requester", "user@example.test", "--body", "body"}
	} else if kind == 3 {
		resource, targetType = "file", protocol.AssetTypeFile
		args = []string{"file", "upload", p.source}
	}
	var target uint64
	var edit, remove []string
	op, ack := protocol.C_CreateAsset, protocol.S_AssetCreated
	if entry || update {
		out := run(args...)
		var seed struct{ ID uint64 }
		if json.Unmarshal(out, &seed) != nil || seed.ID == 0 {
			t.Fatalf("seed: %s", out)
		}
		wire()
		target = seed.ID
		key := fmt.Sprint(target)
		remove = []string{resource, "delete", key}
		if entry {
			resource = "ticket_entry"
			edit = []string{"ticket", "update", key, "--requester", "peer@example.test"}
			args = []string{"ticket", "internal-note", key, "--body", "entry"}
			if kind == 2 {
				args = []string{"ticket", "reply", key, "--public", "--body", "entry"}
			}
		} else {
			op, ack = protocol.C_UpdateAsset, protocol.S_AssetUpdated
			edit = []string{"note", "update", key, "--content", "peer"}
			args = []string{"note", "update", key, "--content", "second"}
		}
	}
	seed := readOperationState(t, p.db, "1")
	posts := p.posts.Load()
	if cut == 1 {
		p.drop.Store(uint32(protocol.C_Operation))
	} else {
		p.drop.Store(uint32(ack))
	}
	initial := p.command(append(args, "--recoverable", "--operation-id", id)...)
	var steps [][]any
	var observe func(string, []byte)
	if kind == 2 && cut == 2 && peer == 1 {
		observe = func(event string, frame []byte) {
			pending, saved, lock := cliDisk(t, initial.Dir, id)
			state := readOperationState(t, p.db, fmt.Sprintf("EXISTS(SELECT 1 FROM assets WHERE id=x'%016x')", target))
			var ids [][]json.RawMessage
			if json.Unmarshal([]byte(state.Identities), &ids) != nil {
				t.Fatal("bad receipt inventory")
			}
			count := 0
			for _, row := range ids[2] {
				var r []any
				if json.Unmarshal(row, &r) != nil {
					t.Fatal("bad receipt")
				}
				if r[1] == strings.ToUpper(id) {
					count++
				}
			}
			if event == "ack" {
				switch binary.BigEndian.Uint16(frame) {
				case ack:
					event = "fresh"
				case protocol.S_OperationReplay:
					r, err := protocol.DecodeOperationReplay(frame[2:])
					if err != nil || r.Opcode != op || r.EntityID == 0 {
						t.Fatal("wrong replay")
					}
					event = "replay"
				}
			}
			steps = append(steps, []any{event, pending, saved, lock, count, state.Assets - seed.Assets, state.AssetRev})
		}
	}
	out, err := p.tap.run(initial, observe)
	if err == nil || p.drop.Load() != 0 || pending() != 1 {
		t.Fatalf("did not interrupt %v: %v %s", args, err, out)
	}
	original := wire()
	be := binary.BigEndian
	if len(original) < 40 || be.Uint16(original) != protocol.C_Operation || fmt.Sprintf("%x", original[2:18]) != id {
		t.Fatalf("wrong operation: %x", original)
	}
	if update {
		if be.Uint16(original[18:]) != 0xffff || be.Uint64(original[20:]) != uint64(seed.AssetRev) || be.Uint16(original[28:]) != op {
			t.Fatalf("wrong note guard: %x", original)
		}
	} else if be.Uint16(original[18:]) != op || entry && (be.Uint64(original[32:]) != target || kind == 2 && be.Uint64(original[len(original)-8:]) != uint64(seed.AssetRev)) {
		t.Fatalf("wrong create or parent guard: %x", original)
	}
	// Check the first commit while the record still exists. A peer can erase
	// both the payload and its read projection before the receipt is replayed.
	committed := func(entity uint64, previous operationState) operationState {
		t.Helper()
		effect := fmt.Sprintf(`EXISTS(SELECT 1 FROM operation_receipts WHERE operation_id=x'%s' AND opcode=%d AND result=x'%016x')`, id, op, entity)
		created := 1
		switch resource {
		case "note":
			text := "first"
			if update {
				created, text = 0, "second"
				effect += fmt.Sprintf(` AND EXISTS(SELECT 1 FROM assets WHERE id=x'%016x' AND updated_at>%d)`, entity, seed.AssetRev)
			}
			effect += fmt.Sprintf(` AND EXISTS(SELECT 1 FROM assets WHERE id=x'%016x' AND payload=CAST('%s' AS BLOB))`, entity, text)
		case "file":
			data, err := os.ReadFile(p.source)
			if err != nil {
				t.Fatal(err)
			}
			digest := sha256.Sum256(data)
			effect += fmt.Sprintf(` AND EXISTS(SELECT 1 FROM asset_attachments WHERE asset_id=x'%016x' AND ordinal=0
				AND filename=CAST('fixture.bin' AS BLOB) AND file_id=CAST('att_%x' AS BLOB) AND size=x'%016x'
				AND mime_type=CAST('application/octet-stream' AS BLOB) AND uploaded_at>0)`, entity, digest[:16], len(data))
		case "ticket":
			effect += fmt.Sprintf(` AND EXISTS(SELECT 1 FROM assets WHERE id=x'%016x' AND payload=CAST('body' AS BLOB))`, entity)
		case "ticket_entry":
			effect += entryPredicate(entity, target, kind)
		}
		state := readOperationState(t, p.db, effect)
		if state.Assets != previous.Assets+created || state.History != previous.History+1 || state.Receipts != previous.Receipts+1 {
			t.Fatal("expected exactly one committed command and history event")
		}
		return state
	}
	var acknowledged uint64
	before := seed
	if cut == 2 {
		payload := <-p.dropped
		if update {
			got, err := protocol.DecodeAssetUpdated(payload)
			if err != nil {
				t.Fatal(err)
			}
			acknowledged = got.Asset.AssetID
		} else {
			got, err := protocol.DecodeAssetCreated(payload)
			if err != nil {
				t.Fatal(err)
			}
			acknowledged = got.Asset.AssetID
		}
		if acknowledged == 0 || update && acknowledged != target || entry && acknowledged == target {
			t.Fatalf("wrong acknowledgment ID %d for target %d", acknowledged, target)
		}
		before = committed(acknowledged, seed)
	} else {
		before = readOperationState(t, p.db, "1")
	}
	prior := before.Receipts - seed.Receipts
	if prior != cut-1 || cut == 1 && before != seed {
		t.Fatalf("unexpected state at cut: %+v", before)
	}
	if observe != nil {
		observe("lost", nil)
	}
	after := before
	if peer != 0 {
		if peer == 1 {
			run(edit...)
		} else {
			run(remove...)
		}
		if bytes.Equal(wire(), original) {
			t.Fatal("peer sent original write")
		}
		predicate := fmt.Sprintf("NOT EXISTS(SELECT 1 FROM assets WHERE id=x'%016x')", target)
		if peer == 1 {
			predicate = fmt.Sprintf("EXISTS(SELECT 1 FROM assets WHERE id=x'%016x' AND updated_at>%d)", target, before.AssetRev)
			if ticket {
				predicate += fmt.Sprintf(` AND (SELECT json_extract(CAST(preview AS TEXT),'$.requester') FROM assets WHERE id=x'%016x')='peer@example.test'`, target)
			} else {
				predicate += fmt.Sprintf(` AND EXISTS(SELECT 1 FROM assets WHERE id=x'%016x' AND payload=CAST('peer' AS BLOB))`, target)
			}
		}
		after = readOperationState(t, p.db, predicate)
	}
	if observe != nil {
		observe("edited", nil)
	}
	out, err = p.tap.run(p.command("recovery", "retry", id), observe)
	if observe != nil {
		observe("exit", nil)
		name := "Assets"
		if ticket {
			name = "Tickets"
		}
		writeOperationTrace(t, name+"Steps", steps)
	}
	if !bytes.Equal(original, wire()) {
		t.Fatal("retry changed the operation bytes")
	}
	var result struct {
		Operation string
		Resource  string `json:"resource_type"`
		ID        uint64
		Details   struct {
			Replayed *bool
			ID       string `json:"operation_id"`
		}
		Error struct{ Code, Message string }
	}
	if json.Unmarshal(out, &result) != nil {
		t.Fatalf("retry: %v %s", err, out)
	}
	left := pending()
	outcome := 1
	wantError := ""
	if cut == 2 {
		outcome = 2
	} else if peer != 0 {
		switch {
		case entry && kind == 2:
			outcome, wantError = 3, "server error: Asset parent version conflict"
		case entry && peer == 2:
			outcome, wantError = 4, "server error: Asset parent not found"
		case update && peer == 1:
			outcome, wantError = 3, "server error: Version conflict"
		case update:
			outcome, wantError = 4, "server error: Asset not found"
		}
	}
	receipt := fmt.Sprintf("operation_id=x'%s'", id)
	if wantError != "" {
		if err == nil || result.Error.Code != "recovery_failed" || result.Error.Message != wantError || left != 1 {
			t.Fatalf("want %q and pending journal, got %v %s pending=%d", wantError, err, out, left)
		}
		receipt = "NOT EXISTS(SELECT 1 FROM operation_receipts WHERE " + receipt + ")"
	} else {
		if err != nil || result.Operation != "committed" || result.Resource != resource || result.Details.ID != id || result.Details.Replayed == nil || *result.Details.Replayed != (cut == 2) || left != 0 || result.ID == 0 || cut == 2 && result.ID != acknowledged || update && result.ID != target {
			t.Fatalf("unexpected retry: %v %s pending=%d", err, out, left)
		}
		if target == 0 {
			target = result.ID
		}
		receipt = fmt.Sprintf("EXISTS(SELECT 1 FROM operation_receipts WHERE %s AND opcode=%d AND result=x'%016x')", receipt, op, result.ID)
	}
	live, child := 1, 0
	if peer == 2 {
		live = 0
	}
	if entry && wantError == "" {
		child = live
	}
	effect := fmt.Sprintf("%s AND (SELECT count(*) FROM assets WHERE id=x'%016x' AND asset_type=%d)=%d", receipt, target, targetType, live)
	if ticket {
		requester := "user@example.test"
		if peer == 1 {
			requester = "peer@example.test"
		}
		effect += fmt.Sprintf(` AND (SELECT count(*) FROM ticket_metadata WHERE asset_id=x'%016x' AND requester=CAST('%s' AS BLOB))=%d`, target, requester, live)
	}
	if entry {
		effect += fmt.Sprintf(" AND (SELECT count(*) FROM assets WHERE parent_id=x'%016x' AND asset_type=%d)=%d", target, protocol.AssetTypeTicketEntry, child)
		effect += fmt.Sprintf(` AND (SELECT count(*) FROM ticket_entry_metadata WHERE ticket_id=x'%016x')=%d`, target, child)
		if child == 1 {
			effect += entryPredicate(result.ID, target, kind)
		}
	}
	if outcome == 1 {
		committed(result.ID, after)
	}
	final := readOperationState(t, p.db, effect)
	receipts := prior + final.Receipts - after.Receipts
	if outcome != 1 && final != after || outcome == 1 && (receipts != 1 || final.History <= after.History) {
		t.Fatalf("unexpected durable change: after peer=%+v final=%+v", after, final)
	}
	if !ticket {
		child = final.Files - seed.Files
		if resource == "file" && (p.posts.Load() != posts+1 || child != 1) || resource == "note" && child != 0 {
			t.Fatal("unexpected attachment count")
		}
	}
	if left != 0 {
		run("recovery", "discard", id)
		if pending() != 0 {
			t.Fatal("discard left a pending write")
		}
	}
	return []int{cut, peer, kind, prior, receipts, live, outcome, left, child}
}

func entryPredicate(entity, parent uint64, kind int) string {
	name, recipient := "internal_note", "IS NULL"
	if kind == 2 {
		name, recipient = "public_reply", "='user@example.test'"
	}
	return fmt.Sprintf(` AND EXISTS(SELECT 1 FROM assets a JOIN ticket_entry_metadata e ON a.workspace=e.workspace AND a.id=e.asset_id
		WHERE a.id=x'%016x' AND a.parent_id=x'%016x' AND a.payload=CAST('entry' AS BLOB)
		AND e.ticket_id=a.parent_id AND e.kind=CAST('%s' AS BLOB) AND json_extract(CAST(a.preview AS TEXT),'$.kind')='%s'
		AND json_extract(CAST(a.preview AS TEXT),'$.recipient') %s)`, entity, parent, name, name, recipient)
}
