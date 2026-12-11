package protocol

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"io"
)

// MaxProtocolPayloadSize includes the opcode but excludes the WebSocket frame header.
// It mirrors MAX_PROTOCOL_PAYLOAD_SIZE in protocol/types.odin.
const MaxProtocolPayloadSize = 131072

// Message represents a protocol message with a uint16 opcode.
type Message struct {
	Opcode uint16
	Data   []byte
}

// Write encodes a message to binary. Format: opcode(2) + data
func (m *Message) Write() ([]byte, error) {
	buf := bytes.NewBuffer(nil)
	binary.Write(buf, binary.BigEndian, m.Opcode)
	buf.Write(m.Data)
	return buf.Bytes(), nil
}

// ReadMessage decodes a message from binary. Format: opcode(2) + data
func ReadMessage(data []byte) (*Message, error) {
	if len(data) < 2 {
		return nil, fmt.Errorf("message too short (need 2 bytes for opcode, got %d)", len(data))
	}
	opcode := binary.BigEndian.Uint16(data[0:2])
	return &Message{
		Opcode: opcode,
		Data:   data[2:],
	}, nil
}

// maxRecordPreallocation caps count-derived slice capacities. A malformed frame
// can claim up to 65535 records while carrying almost no bytes; growing the
// slice as records are actually parsed keeps the allocation proportional to the
// input instead of the claimed count.
const maxRecordPreallocation = 256

func recordCapacity(count int) int {
	if count < 0 {
		return 0
	}
	if count > maxRecordPreallocation {
		return maxRecordPreallocation
	}
	return count
}

func writeString(buf *bytes.Buffer, s string) {
	binary.Write(buf, binary.BigEndian, uint16(len(s)))
	buf.WriteString(s)
}

func readString(buf *bytes.Reader) (string, error) {
	var length uint16
	if err := binary.Read(buf, binary.BigEndian, &length); err != nil {
		return "", err
	}
	if int(length) > buf.Len() {
		return "", io.ErrUnexpectedEOF
	}
	data := make([]byte, length)
	if _, err := io.ReadFull(buf, data); err != nil {
		return "", err
	}
	return string(data), nil
}
