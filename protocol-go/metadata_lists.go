package protocol

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"unicode/utf8"
)

// StringList is one chunk of a sorted, unique, nonempty-string metadata list.
// HasMore indicates another response chunk, not another client request.
type StringList struct {
	ConvID        uint64
	Values        []string
	HasMore       bool
	CorrelationID uint32
}

func EncodeListTaskAssignees(convID uint64, correlationID uint32) []byte {
	return EncodeListTaskProjects(convID, correlationID)
}

func EncodeListSliceOwners(convID uint64, correlationID uint32) []byte {
	return EncodeListTaskProjects(convID, correlationID)
}

func EncodeListTicketAssignees(convID uint64, correlationID uint32) []byte {
	return EncodeListTaskProjects(convID, correlationID)
}

func EncodeListCalendarPeople(convID uint64, correlationID uint32) []byte {
	return EncodeListTaskProjects(convID, correlationID)
}

// Task assignees are stored and sorted as byte strings, including legacy non-UTF-8 names.
func DecodeTaskAssignees(payload []byte) (*StringList, error) {
	return decodeStringList(payload, false)
}
func DecodeSliceOwners(payload []byte) (*StringList, error) { return decodeStringList(payload, true) }
func DecodeTicketAssignees(payload []byte) (*StringList, error) {
	return decodeStringList(payload, true)
}
func DecodeCalendarPeople(payload []byte) (*StringList, error) {
	return decodeStringList(payload, true)
}

func decodeStringList(payload []byte, requireUTF8 bool) (*StringList, error) {
	b := bytes.NewReader(payload)
	r := &StringList{}
	var count uint16
	if binary.Read(b, binary.BigEndian, &r.ConvID) != nil || binary.Read(b, binary.BigEndian, &count) != nil {
		return nil, fmt.Errorf("invalid metadata list header")
	}
	r.Values = make([]string, 0, recordCapacity(int(count)))
	for i := 0; i < int(count); i++ {
		v, err := readString(b)
		if err != nil || v == "" || requireUTF8 && !utf8.ValidString(v) || i > 0 && v <= r.Values[i-1] {
			return nil, fmt.Errorf("invalid metadata list value")
		}
		r.Values = append(r.Values, v)
	}
	more, err := b.ReadByte()
	if err != nil || more > 1 || binary.Read(b, binary.BigEndian, &r.CorrelationID) != nil || b.Len() != 0 {
		return nil, fmt.Errorf("invalid metadata list tail")
	}
	r.HasMore = more == 1
	return r, nil
}
