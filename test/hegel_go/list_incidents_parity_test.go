package pilot_test

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	p "github.com/heavyhorst/nrc/protocol-go"
	"hegel.dev/go/hegel"
)

func TestListIncidentsParity(t *testing.T) {
	dir := t.TempDir()
	probe := filepath.Join(dir, "incident-reader")
	odin := os.Getenv("ODIN_BIN")
	if odin == "" {
		odin = "odin"
	}
	if out, err := exec.Command(odin, "build", "testdata/list_incidents.odin", "-file", "-out:"+probe).CombinedOutput(); err != nil {
		t.Fatalf("build Odin: %v: %s", err, out)
	}
	hegel.Test(t, func(ht *hegel.T) {
		corr := recordCorrelation(ht)
		at := hegel.Draw(ht, hegel.Integers(int64(1), int64(math.MaxInt64)))
		id := hegel.Draw(ht, hegel.Integers(uint64(1), uint64(math.MaxUint64)))
		limit := hegel.Draw(ht, hegel.Integers(uint8(1), uint8(16)))
		priority := hegel.Draw(ht, hegel.Integers(uint8(0), uint8(1)))
		cases := []struct {
			at              int64
			id              uint64
			limit, priority uint8
			valid           bool
		}{
			{0, 0, 1, 0, true}, {at, id, limit, priority, true}, {math.MaxInt64, math.MaxUint64, 16, 1, true},
			{at, id, 0, priority, false}, {at, id, 17, priority, false}, {at, id, limit, 2, false},
			{-at, id, limit, priority, false}, {0, id, limit, priority, false}, {at, 0, limit, priority, false},
		}
		var inputs [][]any
		var paths, parsed, encoded []string
		addFrame := func(b []byte, want string) {
			path := filepath.Join(dir, strconv.Itoa(len(paths)))
			if e := os.WriteFile(path, b, 0600); e != nil {
				ht.Fatal(e)
			}
			paths = append(paths, path)
			parsed = append(parsed, want)
		}
		for _, c := range cases {
			inputs = append(inputs, []any{corr, strconv.FormatInt(c.at, 10), strconv.FormatUint(c.id, 10), c.limit, c.priority})
			wire := recordWire(p.C_ListIncidents, corr, c.at, c.id, c.limit, c.priority)
			got, err := p.EncodeListIncidents(p.ListIncidentsRequest{CorrelationID: corr, CursorOpenedAt: c.at, CursorID: c.id, Limit: c.limit, CursorPriority: c.priority})
			if c.valid {
				if err != nil || !bytes.Equal(wire, got) {
					ht.Fatalf("Go got %x (%v), want %x", got, err, wire)
				}
				encoded = append(encoded, hex.EncodeToString(wire))
				addFrame(wire, fmt.Sprintf("%d %d %d %d %d", corr, c.at, c.id, c.limit, c.priority))
				addFrame(wire[:len(wire)-1], "invalid")
				addFrame(append(wire, 0xa5), "invalid")
			} else {
				if err == nil {
					ht.Fatalf("Go accepted %+v", c)
				}
				encoded = append(encoded, "invalid")
				addFrame(wire, "invalid")
			}
		}
		data, err := json.Marshal(inputs)
		if err != nil {
			ht.Fatal(err)
		}
		js := exec.Command("node", "testdata/list_incidents.cjs")
		js.Stdin = bytes.NewReader(data)
		for _, check := range []struct {
			cmd  *exec.Cmd
			want []string
		}{{js, encoded}, {exec.Command(probe, paths...), parsed}} {
			out, err := check.cmd.CombinedOutput()
			if err != nil || string(out) != strings.Join(check.want, "\n")+"\n" {
				ht.Fatalf("%s (%v), inputs %s: got %s want %v", check.cmd.Path, err, data, out, check.want)
			}
		}
	}, hegel.WithTestCases(64), hegel.WithDatabase(""))
}

func TestIncidentPageCursorParity(t *testing.T) {
	const row = `[{"id":"8","preview":"","payload":""}]`
	for _, tc := range []struct {
		op           uint16
		id, at, rows string
		more, valid  bool
	}{
		{181, "8", "0", "[]", false, true}, {181, "8", "0", "[]", true, false},
		{181, "9", "0", row, true, true}, // open cursor is an instance ID, not the last incident ID
		{181, "18446744073709551616", "0", row, true, false},
		{184, "8", "9223372036854775807", row, true, true}, {184, "8", "9223372036854775808", row, true, false},
		{184, "8", "1", "[]", false, true}, // terminal page echoes the nonzero request cursor
		{184, "8", "1", "[]", true, false}, {184, "7", "1", row, false, false}, {184, "8", "0", row, false, false},
	} {
		page := fmt.Sprintf(`{"version":1,"cursor_priority":0,"cursor_id":%q,"cursor_opened_at":%q,"rows":%s,"has_more":%t}`, tc.id, tc.at, tc.rows, tc.more)
		frame := recordWire(tc.op, uint32(9), []byte(page))
		m := responseModels[tc.op]
		if _, err := m.decode(frame[2:]); (err == nil) != tc.valid {
			t.Fatalf("Go %d %s: %v", tc.op, page, err)
		}
		path := filepath.Join(t.TempDir(), "frame.bin")
		if err := os.WriteFile(path, frame, 0600); err != nil {
			t.Fatal(err)
		}
		input, _ := json.Marshal([]map[string]string{{"path": path, "field": "page.cursor_id"}})
		cmd := exec.Command("node", "testdata/responses.cjs")
		cmd.Stdin = bytes.NewReader(input)
		want := "null"
		if tc.valid {
			want = fmt.Sprintf(`[%d,%q,%q]`, tc.op, m.kind, tc.id)
		}
		if out, err := cmd.CombinedOutput(); err != nil || strings.TrimSpace(string(out)) != want {
			t.Fatalf("JS %d %s: %s (%v), want %s", tc.op, page, out, err, want)
		}
	}
}
