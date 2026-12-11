package protocol

import (
	"encoding/hex"
	"strings"
	"testing"
)

func TestIncidentPageRequests(t *testing.T) {
	open, err := EncodeListOpenIncidents(ListOpenIncidentsRequest{0x12345678, 0xfedcba9876543210, 16})
	if err != nil || hex.EncodeToString(open) != "004c12345678fedcba987654321010" {
		t.Fatalf("open: %x, %v", open, err)
	}
	history, err := EncodeListIncidents(ListIncidentsRequest{0x12345678, 0x0123456789abcdef, 0xfedcba9876543210, 16, 1})
	if err != nil || hex.EncodeToString(history) != "004f123456780123456789abcdeffedcba98765432101001" {
		t.Fatalf("history: %x, %v", history, err)
	}
	for _, r := range []ListIncidentsRequest{{}, {Limit: 17}, {Limit: 1, CursorOpenedAt: -1}, {Limit: 1, CursorPriority: 2}, {Limit: 1, CursorID: 2}, {Limit: 1, CursorOpenedAt: 2}} {
		if _, err := EncodeListIncidents(r); err == nil {
			t.Errorf("accepted %+v", r)
		}
	}
	for _, limit := range []uint8{0, 17} {
		if _, err := EncodeListOpenIncidents(ListOpenIncidentsRequest{Limit: limit}); err == nil {
			t.Errorf("accepted limit %d", limit)
		}
	}
}

func TestIncidentPageValidation(t *testing.T) {
	const valid = `{"version":1,"cursor_id":"18446744073709551615","cursor_opened_at":"9223372036854775807","cursor_priority":1,"has_more":true,"rows":[{"id":"18446744073709551615","preview":"{}","payload":""}]}`
	body := func(s string) []byte { return append([]byte{0, 0, 0, 8}, s...) }
	maxBody := body(valid + strings.Repeat(" ", MaxProtocolPayloadSize-2-4-len(valid)))
	for _, decode := range []func([]byte) (IncidentPage, error){DecodeOpenIncidentPage, DecodeIncidentPage} {
		if _, err := decode(maxBody); err != nil {
			t.Fatalf("maximum-sized frame rejected: %v", err)
		}
		if _, err := decode(append(maxBody, ' ')); err == nil {
			t.Fatal("accepted oversized frame")
		}
	}
	page, err := DecodeIncidentPage(body(valid))
	if err != nil || page.CursorID != ^uint64(0) || page.CursorOpenedAt != 1<<63-1 || page.CorrelationID != 8 || !page.HasMore {
		t.Fatalf("page: %+v %v", page, err)
	}
	for _, replace := range [][2]string{{`"version":1`, `"version":2`}, {`"cursor_priority":1`, `"cursor_priority":2`}, {`"cursor_priority":1,`, ``}, {`"has_more":true,`, ``}, {`"id":"18446744073709551615"`, `"id":"2"`}, {`"preview":"{}"`, `"preview":null`}, {`"payload":""`, `"payload":null`}, {`18446744073709551615`, `18446744073709551616`}, {`9223372036854775807`, `9223372036854775808`}, {`{"id":"18446744073709551615","preview":"{}","payload":""}`, ``}} {
		if _, err := DecodeIncidentPage(body(strings.ReplaceAll(valid, replace[0], replace[1]))); err == nil {
			t.Errorf("accepted mutation %q", replace)
		}
	}
	for _, s := range []string{``, `{"version":1,"cursor_id":"0","has_more":false,"rows":null}`, `{"version":1,"cursor_id":"8","has_more":true,"rows":[]}`, `{"version":1,"cursor_id":"8","has_more":false,"rows":[` + strings.Repeat(`{"id":"1","preview":""},`, 16) + `{"id":"2","preview":""}]}`} {
		if _, err := DecodeOpenIncidentPage(body(s)); err == nil {
			t.Errorf("accepted %s", s)
		}
	}
	if _, err := DecodeOpenIncidentPage(body(`{"version":1,"cursor_id":"8","has_more":false,"rows":[]}`)); err != nil {
		t.Fatal(err)
	}
}
