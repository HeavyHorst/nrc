package protocol

import (
	"encoding/binary"
	"fmt"
)

func operationReplayOpcode(opcode uint16) bool {
	switch opcode {
	case C_UpdateTask, C_DeleteTask, C_MoveTask, C_CreateAsset, C_UpdateAsset, C_DeleteAsset, C_CreateEdge, C_DeleteEdge:
		return true
	}
	return false
}

// EncodeOperation wraps an existing request body. The returned body excludes C_Operation.
func EncodeOperation(opcode uint16, body []byte, id [16]byte) ([]byte, error) {
	if opcode != C_ApplyTransaction && !operationReplayOpcode(opcode) {
		return nil, fmt.Errorf("cannot wrap opcode %d", opcode)
	}
	if id == [16]byte{} {
		return nil, fmt.Errorf("operation ID must not be all zero")
	}
	if len(body) > MaxProtocolPayloadSize-20 {
		return nil, fmt.Errorf("operation exceeds maximum payload size")
	}
	out := make([]byte, 18+len(body))
	copy(out, id[:])
	binary.BigEndian.PutUint16(out[16:], opcode)
	copy(out[18:], body)
	return out, nil
}

type OperationReplay struct {
	Opcode        uint16
	EntityID      uint64
	CorrelationID uint32
}

// DecodeOperationReplay reads the body after S_OperationReplay. Transactions
// replay with S_TransactionResult instead.
func DecodeOperationReplay(body []byte) (*OperationReplay, error) {
	if len(body) != 14 {
		return nil, fmt.Errorf("invalid operation replay length %d", len(body))
	}
	op := binary.BigEndian.Uint16(body)
	if !operationReplayOpcode(op) {
		return nil, fmt.Errorf("invalid replay opcode %d", op)
	}
	return &OperationReplay{
		Opcode:        op,
		EntityID:      binary.BigEndian.Uint64(body[2:]),
		CorrelationID: binary.BigEndian.Uint32(body[10:]),
	}, nil
}
