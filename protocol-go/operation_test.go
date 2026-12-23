package protocol

import (
	"encoding/binary"
	"testing"
)

func TestOperationBounds(t *testing.T) {
	id := [16]byte{15: 1}
	body := make([]byte, MaxProtocolPayloadSize-19)
	if _, err := EncodeOperation(22, body, id); err == nil {
		t.Fatal("accepted oversized operation")
	}
	if got, err := EncodeOperation(22, body[:len(body)-1], id); err != nil || len(got) != MaxProtocolPayloadSize-2 {
		t.Fatalf("maximum operation length=%d err=%v", len(got), err)
	}
	if _, err := EncodeOperation(22, body[:20], [16]byte{}); err == nil {
		t.Fatal("accepted zero operation ID")
	}
	for _, op := range []uint16{20, 21, 22, 23, 24, 27, 28, 30, 31, 32, 33, 40, 41, 42, 81, 186, 0xffff} {
		allowed := op >= 21 && op <= 23 || op >= 30 && op <= 32 || op == 40 || op == 41
		if _, err := EncodeOperation(op, body[:20], id); (err == nil) != (allowed || op == 27) {
			t.Errorf("operation opcode %d: %v", op, err)
		}
		binary.BigEndian.PutUint16(body, op)
		binary.BigEndian.PutUint64(body[2:], 1)
		if _, err := DecodeOperationReplay(body[:14]); (err == nil) != allowed {
			t.Errorf("replay opcode %d: %v", op, err)
		}
	}
}
