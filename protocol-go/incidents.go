package protocol

import (
	"encoding/binary"
	"encoding/json"
	"fmt"
	"strconv"
	"unicode/utf8"
)

const MaxIncidentPageSize = 16

type ListOpenIncidentsRequest struct {
	CorrelationID uint32
	CursorID      uint64 // Exclusive instance ID, not incident ID.
	Limit         uint8
}

func EncodeListOpenIncidents(r ListOpenIncidentsRequest) ([]byte, error) {
	if r.Limit == 0 || r.Limit > MaxIncidentPageSize {
		return nil, fmt.Errorf("invalid open incident limit")
	}
	b := make([]byte, 15)
	binary.BigEndian.PutUint16(b, C_ListOpenIncidents)
	binary.BigEndian.PutUint32(b[2:], r.CorrelationID)
	binary.BigEndian.PutUint64(b[6:], r.CursorID)
	b[14] = r.Limit
	return b, nil
}

type ListIncidentsRequest struct {
	CorrelationID         uint32
	CursorOpenedAt        int64
	CursorID              uint64
	Limit, CursorPriority uint8
}

func EncodeListIncidents(r ListIncidentsRequest) ([]byte, error) {
	if r.Limit == 0 || r.Limit > MaxIncidentPageSize || r.CursorPriority > 1 || r.CursorOpenedAt < 0 || (r.CursorID == 0) != (r.CursorOpenedAt == 0) {
		return nil, fmt.Errorf("invalid incident history query")
	}
	b := make([]byte, 24)
	binary.BigEndian.PutUint16(b, C_ListIncidents)
	binary.BigEndian.PutUint32(b[2:], r.CorrelationID)
	binary.BigEndian.PutUint64(b[6:], uint64(r.CursorOpenedAt))
	binary.BigEndian.PutUint64(b[14:], r.CursorID)
	b[22], b[23] = r.Limit, r.CursorPriority
	return b, nil
}

type IncidentRow struct {
	ID      uint64
	Preview string
	Payload string // History only.
}

type IncidentPage struct {
	CorrelationID  uint32
	CursorID       uint64 // Instance ID for open pages; incident ID for history.
	CursorOpenedAt int64
	CursorPriority uint8
	HasMore        bool
	Rows           []IncidentRow
}

// DecodeOpenIncidentPage accepts the response body without the opcode.
func DecodeOpenIncidentPage(body []byte) (IncidentPage, error) {
	return decodeIncidentPage(body, false)
}

// DecodeIncidentPage accepts the history response body without the opcode.
func DecodeIncidentPage(body []byte) (IncidentPage, error) { return decodeIncidentPage(body, true) }

func decodeIncidentPage(body []byte, history bool) (IncidentPage, error) {
	var wire struct {
		Version        int
		CursorID       string `json:"cursor_id"`
		CursorOpenedAt string `json:"cursor_opened_at"`
		CursorPriority *uint8 `json:"cursor_priority"`
		HasMore        *bool  `json:"has_more"`
		Rows           []struct {
			ID               string
			Preview, Payload *string
		}
	}
	if len(body) < 6 || len(body) > MaxProtocolPayloadSize-2 || !utf8.Valid(body[4:]) {
		return IncidentPage{}, fmt.Errorf("invalid incident page body")
	}
	if err := json.Unmarshal(body[4:], &wire); err != nil {
		return IncidentPage{}, err
	}
	id, err := strconv.ParseUint(wire.CursorID, 10, 64)
	if err != nil || wire.Version != 1 || wire.HasMore == nil || wire.Rows == nil || len(wire.Rows) > MaxIncidentPageSize || (*wire.HasMore && len(wire.Rows) == 0) || (len(wire.Rows) > 0 && id == 0) {
		return IncidentPage{}, fmt.Errorf("invalid incident page header")
	}
	page := IncidentPage{CorrelationID: binary.BigEndian.Uint32(body), CursorID: id, HasMore: *wire.HasMore, Rows: make([]IncidentRow, 0, len(wire.Rows))}
	if history {
		opened, err := strconv.ParseUint(wire.CursorOpenedAt, 10, 63)
		if err != nil || (opened == 0) != (id == 0) || wire.CursorPriority == nil || *wire.CursorPriority > 1 {
			return IncidentPage{}, fmt.Errorf("invalid history cursor")
		}
		page.CursorOpenedAt, page.CursorPriority = int64(opened), *wire.CursorPriority
	}
	for _, row := range wire.Rows {
		rowID, err := strconv.ParseUint(row.ID, 10, 64)
		if err != nil || rowID == 0 || row.Preview == nil || (history && row.Payload == nil) {
			return IncidentPage{}, fmt.Errorf("invalid incident row")
		}
		r := IncidentRow{ID: rowID, Preview: *row.Preview}
		if history {
			r.Payload = *row.Payload
		}
		page.Rows = append(page.Rows, r)
	}
	if history && len(page.Rows) > 0 && page.Rows[len(page.Rows)-1].ID != id {
		return IncidentPage{}, fmt.Errorf("history cursor does not match last incident")
	}
	return page, nil
}
