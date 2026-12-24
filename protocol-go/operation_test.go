package protocol

import (
	"bytes"
	"encoding/binary"
	"testing"
)

func TestGuardedOperation(t *testing.T) {
	id := [16]byte{0: 1, 15: 2}
	body := []byte{5, 6}
	for _, op := range []uint16{20, 21, 22, 23, 24, 27, 30, 31, 32, 33, 40, 41, 81, 0xffff} {
		got, err := EncodeGuardedOperation(op, body, id, 0x0102030405060708)
		if !(op >= 21 && op <= 23 || op == 31 || op == 32) {
			if err == nil {
				t.Errorf("accepted guarded opcode %d", op)
			}
			continue
		}
		want := append(id[:], 255, 255, 1, 2, 3, 4, 5, 6, 7, 8, 0, byte(op), 5, 6)
		if err != nil || !bytes.Equal(got, want) {
			t.Errorf("opcode %d: %x, %v", op, got, err)
		}
		legacy, err := EncodeOperation(op, body, id)
		if err != nil || !bytes.Equal(legacy, append(id[:], 0, byte(op), 5, 6)) {
			t.Errorf("legacy opcode %d: %x, %v", op, legacy, err)
		}
	}
	for _, stamp := range []int64{0, -1} {
		if _, err := EncodeGuardedOperation(21, body, id, stamp); err == nil {
			t.Errorf("accepted timestamp %d", stamp)
		}
	}
	if _, err := EncodeGuardedOperation(21, body, [16]byte{}, 1); err == nil {
		t.Fatal("accepted zero ID")
	}
	large := make([]byte, MaxProtocolPayloadSize-29)
	if _, err := EncodeGuardedOperation(21, large, id, 1); err == nil {
		t.Fatal("accepted oversized operation")
	}
	if got, err := EncodeGuardedOperation(21, large[:len(large)-1], id, 1); err != nil || len(got) != MaxProtocolPayloadSize-2 {
		t.Fatalf("maximum guarded operation length=%d err=%v", len(got), err)
	}
}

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
