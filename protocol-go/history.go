package protocol

import (
	"encoding/binary"
	"encoding/json"
	"fmt"
)

// ListHistoryRequest selects a technical change history page in the current
// workspace. Kind is 0 for workspace, 1 for task, 2 for asset or 3 for edge.
type ListHistoryRequest struct {
	Kind             byte
	EntityID, Before uint64
	Limit            int
	CorrelationID    uint32
}

// EncodeListHistory returns the C_ListHistory body, without the opcode.
func EncodeListHistory(q ListHistoryRequest) ([]byte, error) {
	if q.Kind > 3 || (q.Kind == 0) != (q.EntityID == 0) || q.Limit < 1 || q.Limit > 100 {
		return nil, fmt.Errorf("history requires limit 1..100 and either all entities or a task/asset/edge ID")
	}
	body := make([]byte, 31)
	binary.BigEndian.PutUint64(body, WorkspaceDataConvID)
	body[8] = q.Kind
	binary.BigEndian.PutUint64(body[9:], q.EntityID)
	binary.BigEndian.PutUint64(body[17:], q.Before)
	binary.BigEndian.PutUint16(body[25:], uint16(q.Limit))
	binary.BigEndian.PutUint32(body[27:], q.CorrelationID)
	return body, nil
}

type HistoryEvent struct {
	ID              string   `json:"id"`
	Timestamp       string   `json:"timestamp"`
	ActorID         string   `json:"actorId"`
	ActorName       string   `json:"actorName"`
	EntityType      string   `json:"entityType"`
	EntityID        string   `json:"entityId"`
	EntityLabel     string   `json:"entityLabel,omitempty"`
	AssetType       uint16   `json:"assetType,omitempty"`
	EntityAvailable bool     `json:"entityAvailable,omitempty"`
	Action          string   `json:"action"`
	Fields          []string `json:"fields"`
	SourceType      string   `json:"sourceType,omitempty"`
	SourceID        string   `json:"sourceId,omitempty"`
	SourceLabel     string   `json:"sourceLabel,omitempty"`
	SourceAssetType uint16   `json:"sourceAssetType,omitempty"`
	SourceAvailable bool     `json:"sourceAvailable,omitempty"`
	TargetType      string   `json:"targetType,omitempty"`
	TargetID        string   `json:"targetId,omitempty"`
	TargetLabel     string   `json:"targetLabel,omitempty"`
	TargetAssetType uint16   `json:"targetAssetType,omitempty"`
	TargetAvailable bool     `json:"targetAvailable,omitempty"`
}

type HistoryPage struct {
	CorrelationID uint32         `json:"-"`
	Events        []HistoryEvent `json:"events"`
	NextBefore    string         `json:"nextBefore"`
	Error         string         `json:"error,omitempty"`
}

// DecodeHistoryPage decodes the body of S_HistoryPage. A server error page
// has a nonempty Error and need not contain a cursor or events.
func DecodeHistoryPage(data []byte) (*HistoryPage, error) {
	return decodeHistoryPage(data, 0, 100, nil)
}

// DecodePage additionally checks that the page answers this request.
func (q ListHistoryRequest) DecodePage(data []byte) (*HistoryPage, error) {
	return decodeHistoryPage(data, q.Before, q.Limit, &q.CorrelationID)
}

func decodeHistoryPage(data []byte, before uint64, limit int, correlation *uint32) (*HistoryPage, error) {
	if len(data) < 6 || len(data) > MaxProtocolPayloadSize-2 || (correlation != nil && binary.BigEndian.Uint32(data) != *correlation) {
		return nil, fmt.Errorf("invalid technical history response opcode/length/correlation")
	}
	p := HistoryPage{CorrelationID: binary.BigEndian.Uint32(data)}
	if err := json.Unmarshal(data[4:], &p); err != nil {
		return nil, fmt.Errorf("decode technical history: %w", err)
	}
	if p.Error != "" {
		return &p, nil
	}
	next, ok := chronicleDecimal(p.NextBefore)
	if !ok || len(p.Events) > limit || (before != 0 && next >= before) {
		return nil, fmt.Errorf("invalid technical history page cursor/size")
	}
	previous := before
	for _, e := range p.Events {
		id, ok := chronicleDecimal(e.ID)
		if !ok || id == 0 || (previous != 0 && id >= previous) {
			return nil, fmt.Errorf("technical history events are not descending exclusive IDs")
		}
		previous = id
	}
	if next != 0 && (len(p.Events) == 0 || next != previous) {
		return nil, fmt.Errorf("technical history cursor does not match last event")
	}
	if p.Events == nil {
		p.Events = []HistoryEvent{}
	}
	return &p, nil
}
