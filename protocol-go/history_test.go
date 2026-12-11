package protocol

import (
	"encoding/hex"
	"encoding/json"
	"testing"
)

func TestEncodeListHistory(t *testing.T) {
	q := ListHistoryRequest{Kind: 3, EntityID: 0x123456789abcdef0, Before: 0xfedcba9876543210, Limit: 100, CorrelationID: 0x91ab23cd}
	body, err := EncodeListHistory(q)
	if err != nil || hex.EncodeToString(body) != "000000000000000003123456789abcdef0fedcba9876543210006491ab23cd" {
		t.Fatalf("unexpected request: %x, %v", body, err)
	}
	for _, q := range []ListHistoryRequest{{Kind: 4, EntityID: 1, Limit: 1}, {Kind: 2, Limit: 1}, {EntityID: 1, Limit: 1}, {Limit: 0}, {Limit: 101}} {
		if _, err := EncodeListHistory(q); err == nil {
			t.Errorf("accepted invalid request %+v", q)
		}
	}
}

func TestDecodeHistoryPage(t *testing.T) {
	q := ListHistoryRequest{Limit: 2, Before: 9, CorrelationID: 1}
	decode := func(s string) (*HistoryPage, error) { return q.DecodePage([]byte("\x00\x00\x00\x01" + s)) }
	p, err := decode(`{"events":[{"id":"8"},{"id":"7"}],"nextBefore":"7"}`)
	if err != nil || p.NextBefore != "7" || p.CorrelationID != 1 || len(p.Events) != 2 {
		t.Fatalf("unexpected page: %+v, %v", p, err)
	}
	p, err = decode(`{"error":"pending_durability"}`)
	if err != nil || p.Error != "pending_durability" {
		t.Fatalf("unexpected error page: %+v, %v", p, err)
	}
	p, err = decode(`{"nextBefore":"0"}`)
	if err != nil {
		t.Fatal(err)
	}
	b, err := json.Marshal(p)
	if err != nil || string(b) != `{"events":[],"nextBefore":"0"}` {
		t.Fatalf("unexpected CLI JSON: %s, %v", b, err)
	}
	for name, doc := range map[string]string{
		"truncated JSON": `{"`, "no cursor": `{}`, "negative cursor": `{"nextBefore":"-1"}`,
		"leading zero": `{"events":[{"id":"01"}],"nextBefore":"0"}`, "zero ID": `{"events":[{"id":"0"}],"nextBefore":"0"}`,
		"before is exclusive": `{"events":[{"id":"9"}],"nextBefore":"0"}`, "repeated ID": `{"events":[{"id":"7"},{"id":"7"}],"nextBefore":"0"}`,
		"non-advancing cursor": `{"events":[],"nextBefore":"9"}`, "cursor without events": `{"events":[],"nextBefore":"8"}`,
		"wrong last ID": `{"events":[{"id":"7"}],"nextBefore":"6"}`, "too many events": `{"events":[{"id":"8"},{"id":"7"},{"id":"6"}],"nextBefore":"0"}`,
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := decode(doc); err == nil {
				t.Fatal("accepted invalid page")
			}
		})
	}
	for _, body := range [][]byte{nil, make([]byte, 5), make([]byte, MaxProtocolPayloadSize-1), []byte("\x00\x00\x00\x02" + `{"error":"foreign"}`)} {
		if _, err := q.DecodePage(body); err == nil {
			t.Fatalf("accepted invalid frame, length %d", len(body))
		}
	}
}
