package protocol

import (
	"encoding/json"
	"testing"
)

func TestOdinWireMonitoring(t *testing.T) {
	ack, err := DecodeIncidentActionApplied(odinWireBody(t, S_IncidentActionApplied))
	if err != nil || ack != (IncidentActionApplied{CorrelationID: 44, IncidentID: 2, Revision: 106}) {
		t.Fatalf("incident action: %+v, %v", ack, err)
	}
	page, err := DecodeMonitorStatusPage(odinWireBody(t, S_MonitorStatusPage))
	if err != nil || page.CorrelationID != 45 || !page.HasMore || page.CursorID != "3" || len(page.Rows) != 1 || page.Rows[0].IncidentID != "2" || page.Rows[0].Value == nil || *page.Rows[0].Value != 7.25 {
		t.Fatalf("status: %+v, %v", page, err)
	}
	run, err := DecodeMonitorRunApplied(odinWireBody(t, S_MonitorRunApplied))
	if err != nil || run != (MonitorRunApplied{CorrelationID: 41, MonitorID: 1, Sequence: 2, Replayed: true}) {
		t.Fatalf("run receipt: %+v, %v", run, err)
	}
	state, err := DecodeMonitorState(odinWireBody(t, S_MonitorState))
	if err != nil || state != (MonitorState{CorrelationID: 42, MonitorID: 1, Revision: 100, Sequence: 2}) {
		t.Fatalf("monitor state: %+v, %v", state, err)
	}
	control, err := DecodeMonitorInstanceControlled(odinWireBody(t, S_MonitorInstanceControlled))
	if err != nil || control != (MonitorInstanceControlled{CorrelationID: 48, MonitorID: 1, InstanceID: 3, Revision: 108}) {
		t.Fatalf("instance receipt: %+v, %v", control, err)
	}
	lease, err := DecodeMonitorDeliveryResult(odinWireBody(t, S_MonitorDelivery))
	if err != nil || lease.CorrelationID != 43 || lease.State != 2 || lease.ID != "2" || lease.Generation != "1" ||
		lease.CreatedAt != "102" || lease.AvailableAt != "102" || lease.Attempts != 1 || lease.LeaseUntil != "60000000105" {
		t.Fatalf("delivery lease: %+v, %v", lease, err)
	}
	var event struct {
		IncidentID string `json:"incident_id"`
		Identity   []byte `json:"identity"`
	}
	if err := json.Unmarshal([]byte(lease.Payload), &event); err != nil || event.IncidentID != "2" || string(event.Identity) != "host=c" {
		t.Fatalf("delivery event: %+v, %v", event, err)
	}
}
