package protocol

import (
	"reflect"
	"testing"
)

func TestOdinWireHistory(t *testing.T) {
	p, err := DecodeHistoryPage(odinWireBody(t, S_HistoryPage))
	if err != nil {
		t.Fatal(err)
	}
	want := HistoryEvent{ID: "1", Timestamp: "678", ActorID: "alice", ActorName: "Alice", EntityType: "task", EntityID: "9007199254740993", Action: "updated", Fields: []string{"title", "priority"}}
	if p.CorrelationID != 0x91ab23cd || p.Error != "" || p.NextBefore != "0" || !reflect.DeepEqual(p.Events, []HistoryEvent{want}) {
		t.Fatalf("unexpected history page: %+v", p)
	}
}
