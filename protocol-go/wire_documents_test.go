package protocol

import (
	"encoding/binary"
	"fmt"
	"os"
	"path/filepath"
	"testing"
)

// Read the full server frame and check dispatch before handing its body to
// the same payload-only decoder that the Go client calls.
func odinWireBody(t *testing.T, opcode uint16) []byte {
	t.Helper()
	dir := os.Getenv("NRC_WIRE_DIR")
	if dir == "" {
		t.Skip("set NRC_WIRE_DIR to the directory of Odin frames")
	}
	frame, err := os.ReadFile(filepath.Join(dir, fmt.Sprintf("%d.bin", opcode)))
	if err != nil {
		t.Fatal(err)
	}
	if len(frame) < 2 || binary.BigEndian.Uint16(frame) != opcode {
		t.Fatalf("missing or incorrect opcode for %d", opcode)
	}
	t.Cleanup(func() {
		if !t.Failed() && !t.Skipped() {
			if err := os.WriteFile(filepath.Join(dir, fmt.Sprintf("%d.go.checked", opcode)), nil, 0600); err != nil {
				t.Error(err)
			}
		}
	})
	return frame[2:]
}

func TestOdinWireDocuments(t *testing.T) {
	const id = "9007199254740993"
	c, err := DecodeChronicleResponse(odinWireBody(t, S_Chronicle))
	if err != nil || c.CorrelationID != 0x91ab23cd || !c.More || c.Cursor != id || len(c.Entries) != 1 || c.Entries[0].Summary != "Updated café" || c.Entries[0].Generation != id {
		t.Fatalf("chronicle: %+v, %v", c, err)
	}
	v, err := DecodeReviewResponse(odinWireBody(t, S_Review))
	if err != nil || v.CorrelationID != 0x91ab23cd || v.FormID != id || v.Revision != "17" || len(v.Form.Points) != 1 || v.Form.Points[0].Question != "Ready?" {
		t.Fatalf("review: %+v, %v", v, err)
	}
	p, err := DecodeCustomerProjectResponse(odinWireBody(t, S_CustomerProject))
	if err != nil || p.CorrelationID != 0x91ab23cd || len(p.Projects) != 1 || p.Projects[0] != (CustomerProject{ID: id, CompanyID: "42", Title: "Cutover", OpenCount: 3, ActiveCount: 2, DoneCount: 1}) {
		t.Fatalf("project: %+v, %v", p, err)
	}
	// Portal accounts use the Go decoder; this opcode isn't in the JS dispatch.
	r, err := DecodePortalAccountResponse(odinWireBody(t, S_PortalAccount))
	if err != nil {
		t.Fatal(err)
	}
	want := PortalAccount{ID: "9007199254740993", Revision: "9", Login: "alice", Requester: "acct:alice", Name: "Alice", CompanyID: "73", ContactID: "219", Disabled: true}
	if r.CorrelationID != 0x91ab23cd || r.Status != "ok" || len(r.Accounts) != 1 || r.Accounts[0] != want {
		t.Fatalf("unexpected portal account page: %+v", r)
	}
}
