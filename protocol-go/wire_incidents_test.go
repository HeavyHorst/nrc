package protocol

import "testing"

func TestOdinWireIncidentPages(t *testing.T) {
	const preview = `{"version":1,"title":"Disk · host=c","monitor_id":"1","instance_id":"3","episode":"1","status":"firing","opened_at":"102","closed_at":"","acknowledged_by":"alice","acknowledged_at":"106","assigned_to":""}`
	open, err := DecodeOpenIncidentPage(odinWireBody(t, S_OpenIncidentPage))
	if err != nil || open.CorrelationID != 46 || open.HasMore || open.CursorID != 3 || len(open.Rows) != 1 || open.Rows[0] != (IncidentRow{ID: 2, Preview: preview}) {
		t.Fatalf("open: %+v, %v", open, err)
	}
	history, err := DecodeIncidentPage(odinWireBody(t, S_IncidentPage))
	if err != nil || history.CorrelationID != 47 || history.HasMore || history.CursorID != 2 || history.CursorOpenedAt != 102 || history.CursorPriority != 1 || len(history.Rows) != 1 || history.Rows[0] != (IncidentRow{2, preview, "host=c"}) {
		t.Fatalf("history: %+v, %v", history, err)
	}
}
