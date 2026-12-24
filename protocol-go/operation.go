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
	return encodeOperation(opcode, body, id, 0)
}

// EncodeGuardedOperation requires the target's exact updated_at at commit.
// The returned body excludes C_Operation, just like EncodeOperation.
func EncodeGuardedOperation(opcode uint16, body []byte, id [16]byte, ifUpdatedAt int64) ([]byte, error) {
	switch opcode {
	case C_UpdateTask, C_DeleteTask, C_MoveTask, C_UpdateAsset, C_DeleteAsset:
	default:
		return nil, fmt.Errorf("cannot guard opcode %d", opcode)
	}
	if ifUpdatedAt <= 0 {
		return nil, fmt.Errorf("if_updated_at must be positive")
	}
	return encodeOperation(opcode, body, id, ifUpdatedAt)
}

func encodeOperation(opcode uint16, body []byte, id [16]byte, ifUpdatedAt int64) ([]byte, error) {
	if id == [16]byte{} {
		return nil, fmt.Errorf("operation ID must not be all zero")
	}
	header := 18 // ID and inner opcode
	if ifUpdatedAt != 0 {
		header += 10
	}
	if len(body) > MaxProtocolPayloadSize-2-header {
		return nil, fmt.Errorf("operation exceeds maximum payload size")
	}
	out := make([]byte, 0, header+len(body))
	out = append(out, id[:]...)
	if ifUpdatedAt != 0 {
		out = binary.BigEndian.AppendUint16(out, 0xffff)
		out = binary.BigEndian.AppendUint64(out, uint64(ifUpdatedAt))
	}
	out = binary.BigEndian.AppendUint16(out, opcode)
	return append(out, body...), nil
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
