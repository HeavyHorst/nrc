package protocol

import (
	"bytes"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"os"
	"reflect"
	"strconv"
	"strings"
	"testing"
	"unicode/utf8"
)

func TestCustomerProjectBrowserFrame(t *testing.T) {
	seed, err := os.ReadFile("../client/fuzz/corpus/response_customer_project.hex")
	if err != nil {
		t.Fatal(err)
	}
	frame, err := hex.DecodeString(strings.TrimSpace(string(seed)))
	if err != nil || len(frame) < 6 || binary.BigEndian.Uint16(frame) != S_CustomerProject {
		t.Fatal("invalid fixture", err)
	}
	body := frame[2:]
	got, err := DecodeCustomerProjectResponse(body)
	want := CustomerProjectResponse{CorrelationID: 0xfedcba98, Status: "ok", Tasks: []CustomerProjectTask{{ID: "9007199254740993", Revision: "7", Title: "Grüße", Status: 2}}}
	if err != nil || !reflect.DeepEqual(got, &want) {
		t.Fatalf("decoded %#v, error %v", got, err)
	}
	for _, invalid := range [][]byte{body[:len(body)-1], append(bytes.Clone(body), 0x5a), bytes.Replace(body, []byte(`:2}`), []byte(`:3}`), 1)} {
		if _, err := DecodeCustomerProjectResponse(invalid); err == nil {
			t.Fatal("accepted invalid customer project response")
		}
	}
}

func FuzzCustomerProjectWire(f *testing.F) {
	f.Add(uint64(9007199254740993), uint32(0xf1234567), "Review \"α\"\n\\", int8(2))
	f.Add(^uint64(0), uint32(0), "review", int8(3))
	f.Add(uint64(1), ^uint32(0), strings.Repeat("x", 16384), int8(-1))
	f.Add(uint64(42), uint32(7), strings.Repeat("<&>", 1000), int8(1))
	f.Fuzz(func(t *testing.T, rawID uint64, correlation uint32, title string, status int8) {
		if !utf8.ValidString(title) || len(title) > 16384 {
			return
		}
		id := strconv.FormatUint(rawID, 10)
		q := CustomerProjectRequest{Op: "task_update", ProjectID: id, TaskID: "42", IfRevision: "2", Title: title, Tags: []string{"tag\\one"}}
		want, err := json.Marshal(q)
		if err != nil {
			t.Fatal(err)
		}
		frame, err := EncodeCustomerProjectRequest(q, correlation)
		// Marshal escapes each literal HTML metacharacter as six ASCII bytes.
		wireSize := len(want) - 5*(strings.Count(title, "&")+strings.Count(title, "<")+strings.Count(title, ">"))
		if wireSize > 16384 {
			if err == nil {
				t.Fatal("accepted oversized project request")
			}
		} else {
			if err != nil || len(frame) != wireSize+6 || binary.BigEndian.Uint16(frame) != C_CustomerProject || binary.BigEndian.Uint32(frame[len(frame)-4:]) != correlation {
				t.Fatal("incorrect project request frame", err)
			}
			var got CustomerProjectRequest
			if json.Unmarshal(frame[2:len(frame)-4], &got) != nil || !reflect.DeepEqual(got, q) {
				t.Fatal("incorrect project request fields")
			}
		}
		r := CustomerProjectResponse{Status: "ok", Cursor: id, Tasks: []CustomerProjectTask{{ID: id, Revision: "2", Title: title, Tags: []string{"a\\b"}, Status: int(status)}}}
		payload, err := json.Marshal(r)
		if err != nil {
			t.Fatal(err)
		}
		got, err := DecodeCustomerProjectResponse(append(binary.BigEndian.AppendUint32(nil, correlation), payload...))
		if status < 0 || status > 2 {
			if err == nil {
				t.Fatal("accepted invalid task status")
			}
			return
		}
		r.CorrelationID = correlation
		if err != nil || !reflect.DeepEqual(got, &r) {
			t.Fatal("incorrect project response fields", err)
		}
	})
}
