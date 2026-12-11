package main

import (
	"encoding/binary"
	"encoding/json"
	"fmt"
	"testing"

	p "github.com/heavyhorst/nrc/protocol-go"
)

func TestIncidentListContinuesShortPages(t *testing.T) {
	for _, open := range []bool{false, true} {
		t.Run(fmt.Sprint("open=", open), func(t *testing.T) {
			calls := 0
			exchange := func(m *p.Message) (*p.Message, error) {
				// Each response is short, as when the server reaches its byte budget.
				calls++
				id := uint64(100 - calls)
				instance := uint64(20 + calls)
				limit := []byte{2, 1, 16}[calls-1]
				code := p.S_IncidentPage
				row := map[string]string{"id": fmt.Sprint(id), "preview": `{"title":"disk"}`, "payload": ""}
				page := map[string]any{"version": 1, "rows": []map[string]string{row}, "has_more": calls < 3, "cursor_id": fmt.Sprint(id), "cursor_priority": 1, "cursor_opened_at": "1000"}
				if open {
					code = p.S_OpenIncidentPage
					want := instance - 1
					if calls == 1 {
						want = 0
					}
					if m.Opcode != p.C_ListOpenIncidents || binary.BigEndian.Uint64(m.Data[4:]) != want || m.Data[12] != limit {
						t.Fatalf("open request %d: %x", calls, m.Data)
					}
					page["cursor_id"] = fmt.Sprint(instance)
					delete(row, "payload")
					delete(page, "cursor_priority")
					delete(page, "cursor_opened_at")
				} else {
					want, at, priority := id+1, uint64(1000), byte(1)
					if calls == 1 {
						want, at, priority = 0, 0, 0
					}
					if m.Opcode != p.C_ListIncidents || binary.BigEndian.Uint64(m.Data[4:]) != at || binary.BigEndian.Uint64(m.Data[12:]) != want || m.Data[20] != limit || m.Data[21] != priority {
						t.Fatalf("history request %d: %x", calls, m.Data)
					}
				}
				body, _ := json.Marshal(page)
				return &p.Message{Opcode: code, Data: append(make([]byte, 4), body...)}, nil
			}
			// A two-row logical page across two wire requests, then resume it.
			entries, next, err := listIncidentRecords(open, 2, "", exchange)
			if err != nil || len(entries) != 2 || entries[0].ID != 99 || entries[1].ID != 98 || next == "" {
				t.Fatalf("entries=%+v next=%s err=%v", entries, next, err)
			}
			if _, err := parseIncidentCursor(next, !open); err == nil {
				t.Fatal("accepted other mode's cursor")
			}
			entries, next, err = listIncidentRecords(open, 50, next, exchange)
			if err != nil || len(entries) != 1 || entries[0].ID != 97 || next != "" || calls != 3 {
				t.Fatalf("resumed: %+v %s %v", entries, next, err)
			}
		})
	}
}

func TestIncidentListRejectsPartialOrStalledPages(t *testing.T) {
	for _, tc := range []struct{ name, cursor, data string }{
		{"bad second preview", "", `{"version":1,"rows":[{"id":"1","preview":"{}"},{"id":"2","preview":"null"}],"cursor_id":"8","has_more":false}`},
		{"repeated instance cursor", "open:8", `{"version":1,"rows":[{"id":"2","preview":"{}"}],"cursor_id":"8","has_more":true}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			entries, next, err := listIncidentRecords(true, 2, tc.cursor, func(*p.Message) (*p.Message, error) {
				return &p.Message{Opcode: p.S_OpenIncidentPage, Data: append(make([]byte, 4), tc.data...)}, nil
			})
			if err == nil || entries != nil || next != "" {
				t.Fatalf("got %+v %q %v", entries, next, err)
			}
		})
	}
}

func TestIncidentHistoryCursorPrecedence(t *testing.T) {
	for _, tc := range []struct {
		name, cursor         string
		priority, opened, id int
		accepted             bool
	}{
		{"firing to closed", "history:1:100:8", 0, 200, 9, true},
		{"older opening", "history:0:200:9", 0, 199, 10, true},
		{"closed to firing", "history:0:200:9", 1, 100, 8, false},
		{"newer opening", "history:0:199:10", 0, 200, 9, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			entries, _, err := listIncidentRecords(false, 1, tc.cursor, func(*p.Message) (*p.Message, error) {
				page := fmt.Sprintf(`{"version":1,"cursor_id":"%d","cursor_priority":%d,"cursor_opened_at":"%d","has_more":false,"rows":[{"id":"%d","preview":"{}","payload":""}]}`, tc.id, tc.priority, tc.opened, tc.id)
				return &p.Message{Opcode: p.S_IncidentPage, Data: append(make([]byte, 4), page...)}, nil
			})
			if tc.accepted {
				if err != nil || len(entries) != 1 || entries[0].ID != uint64(tc.id) {
					t.Fatalf("entries=%v err=%v", entries, err)
				}
			} else if err == nil {
				t.Fatal("accepted regressing cursor")
			}
		})
	}
}
