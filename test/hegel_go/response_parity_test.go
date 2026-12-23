package pilot_test

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"testing"

	p "github.com/heavyhorst/nrc/protocol-go"
	"hegel.dev/go/hegel"
)

type responseFixture struct {
	frame []byte
	odin  bool
}

func loadResponses(t *testing.T) map[uint16]responseFixture {
	t.Helper()
	fixtures := map[uint16]responseFixture{}
	corpus, err := filepath.Glob("../protocol_fuzz/corpus/response_*.bin")
	if err != nil {
		t.Fatal(err)
	}
	load := func(path string, odin bool, want uint16) {
		b, err := os.ReadFile(path)
		if err != nil || len(b) < 2 {
			t.Fatalf("fixture %s: %v", path, err)
		}
		op := binary.BigEndian.Uint16(b)
		if _, ok := responseModels[op]; !ok || fixtures[op].frame != nil || (want != 0 && op != want) {
			t.Fatalf("unexpected/duplicate opcode %d in %s", op, path)
		}
		fixtures[op] = responseFixture{b, odin}
	}
	for _, path := range corpus {
		load(path, true, 0)
	}
	dir := os.Getenv("NRC_WIRE_DIR")
	if dir == "" {
		t.Fatal("NRC_WIRE_DIR must name the directory containing normal-mode Odin test_client_wire_contracts fixtures")
	}
	js := 0
	for op, m := range responseModels {
		if m.kind != "" {
			js++
		}
		if fixtures[op].frame == nil {
			load(filepath.Join(dir, fmt.Sprintf("%d.bin", op)), false, op)
		}
	}
	if len(corpus) != 41 || len(fixtures) != 69 || js != 61 {
		t.Fatalf("unexpected role inventory: Odin=%d Go=%d JS=%d", len(corpus), len(fixtures), js)
	}
	return fixtures
}

// Replace a field in a real Odin frame without consulting any client decoder.
// The returned offsets delimit the field so a negative can truncate *inside*
// it or corrupt its length/JSON syntax while leaving following fields intact.
func (f responseField) generate(ht *hegel.T, op uint16, seed []byte, text string, n uint64) (frame []byte, want string, start, end int) {
	if f.width != 0 {
		// Record identities are nonzero; Pong carries a signed timestamp instead.
		if f.width == 8 && op != 126 {
			n = max(n, 1)
		}
		frame = bytes.Clone(seed)
		start = f.offset
		end = start + f.width
		switch f.width {
		case 2:
			n = uint64(uint16(n))
			binary.BigEndian.PutUint16(frame[start:], uint16(n))
		case 4:
			n = uint64(uint32(n))
			binary.BigEndian.PutUint32(frame[start:], uint32(n))
		case 8:
			binary.BigEndian.PutUint64(frame[start:], n)
		}
		if op == 126 {
			return frame, strconv.FormatInt(int64(n), 10), start, end
		}
		return frame, strconv.FormatUint(n, 10), start, end
	}
	pack := func(s string) []byte {
		if f.json {
			b, err := json.Marshal(s)
			if err != nil {
				ht.Fatal(err)
			}
			return b
		}
		return recordWire(s)
	}
	old, next := pack(f.literal), pack(text)
	if bytes.Count(seed, old) != 1 {
		ht.Fatalf("opcode %d: expected one fixture field %q", op, f.literal)
	}
	start = bytes.Index(seed, old)
	return bytes.Replace(seed, old, next, 1), text, start, start + len(next)
}

func responseProjection(v any, path string) string {
	r := reflect.ValueOf(v)
	for _, s := range strings.Split(path, ".") {
		r = reflect.Indirect(r)
		if n, e := strconv.Atoi(s); e == nil {
			r = r.Index(n)
		} else {
			r = r.FieldByName(s)
		}
	}
	return fmt.Sprint(r.Interface())
}

func buildResponseProbe(t *testing.T, dir string) string {
	t.Helper()
	probe := filepath.Join(dir, "responses")
	odin := os.Getenv("ODIN_BIN")
	if odin == "" {
		odin = "odin"
	}
	if out, e := exec.Command(odin, "build", "testdata/responses.odin", "-file", "-out:"+probe).CombinedOutput(); e != nil {
		t.Fatalf("build response probe: %v: %s", e, out)
	}
	return probe
}

func TestTaskSliceListTrailerParity(t *testing.T) {
	dir := t.TempDir()
	probe := buildResponseProbe(t, dir)
	// The legacy page ends with correlation. Extensions are column-major:
	// all u32 review counts first (if present), then all u64 group IDs.
	row := func(name string, id uint64) []byte {
		return recordWire(name, id, "owner", byte(0), [8]uint16{}, [2]int64{})
	}
	const correlation = uint32(0xf1020304)
	base := recordWire(p.S_TaskSliceList, uint64(19), true, uint16(2), row("Alpha", 11), row("Beta", 23),
		false, false, int64(0), uint64(0), uint32(2), uint32(0), uint32(0), "", correlation)
	reviews := recordWire(uint32(65537), uint32(7))
	groups := recordWire(uint64(0), uint64(9007199254740993))
	both := recordWire(reviews, groups)
	for _, tc := range []struct {
		name string
		tail []byte
		rows []string
	}{
		{"neither", nil, []string{"Alpha", "absent", "absent", "Beta", "absent", "absent"}},
		{"reviews", reviews, []string{"Alpha", "65537", "absent", "Beta", "7", "absent"}},
		{"groups", groups, []string{"Alpha", "absent", "0", "Beta", "absent", "9007199254740993"}},
		{"both", both, []string{"Alpha", "65537", "0", "Beta", "7", "9007199254740993"}},
		{"both-short", both[:len(both)-1], nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			frame := recordWire(base, tc.tail)
			var want, got []string
			if tc.rows != nil {
				want = append([]string{fmt.Sprint(correlation)}, tc.rows...)
			}
			page, err := p.DecodeTaskSliceList(frame[2:])
			if (err != nil) != (want == nil) {
				t.Fatalf("Go: unexpected decode result: %v", err)
			}
			if page != nil {
				got = append(got, fmt.Sprint(page.CorrelationID))
				for _, s := range page.Slices {
					got = append(got, s.Name, fmt.Sprint(s.Reviews), fmt.Sprint(s.GroupID))
				}
			}
			// Go's row fields use numeric zero for an absent extension.
			goWant := slices.Clone(want)
			for i, value := range goWant {
				if value == "absent" {
					goWant[i] = "0"
				}
			}
			if !reflect.DeepEqual(got, goWant) {
				t.Fatalf("Go: got %v want %v", got, goWant)
			}
			path := filepath.Join(dir, tc.name+".bin")
			if err := os.WriteFile(path, frame, 0600); err != nil {
				t.Fatal(err)
			}
			js := exec.Command("node", "testdata/responses.cjs")
			input, _ := json.Marshal([]map[string]string{{"path": path, "field": "slice-trailers"}})
			js.Stdin = bytes.NewReader(input)
			for _, cmd := range []*exec.Cmd{exec.Command(probe, "--slice-trailers", path), js} {
				out, err := cmd.CombinedOutput()
				var values []string
				if err != nil || json.Unmarshal(out, &values) != nil || !reflect.DeepEqual(values, want) {
					t.Fatalf("%s: got %s (%v) want %v", cmd.Path, out, err, want)
				}
			}
		})
	}
}

func TestResponseOpcodeParity(t *testing.T) {
	fixtures := loadResponses(t)
	ops := slices.Sorted(maps.Keys(fixtures))
	dir := t.TempDir()
	probe := buildResponseProbe(t, dir)
	hegel.Test(t, func(ht *hegel.T) {
		// A nonempty UTF-8 field within the 32-byte nickname bound that
		// also sorts before the second entry ("Z") in the facet fixtures.
		label := "A" + hegel.Draw(ht, hegel.Text().MaxSize(7))
		n := recordID(ht)
		cut := recordCorrelation(ht)
		var odinPaths, odinWants, jsWants []string
		type jsInput struct {
			Path  string `json:"path"`
			Field string `json:"field"`
		}
		var jsInputs []jsInput
		for _, op := range ops {
			m, fixture := responseModels[op], fixtures[op]
			text := label
			if op == 182 {
				// A literal backslash-u sequence is legal question text; a decoded NUL isn't.
				text = strings.ReplaceAll(text, "\x00", `\u0000`)
			}
			frame, want, start, end := m.field.generate(ht, op, fixture.frame, text, n)
			// Use a non-JSON, non-whitespace suffix: JSON trailing whitespace
			// would be a valid representation for the document responses.
			cases := [][]byte{frame, frame[:start+int(cut%uint32(end-start))], append(bytes.Clone(frame), 0xa5)}
			switch op {
			case 186:
				for _, origin := range []uint16{20, 27, 81} {
					bad := bytes.Clone(frame)
					binary.BigEndian.PutUint16(bad[2:], origin)
					cases = append(cases, bad)
				}
			case 182:
				for _, field := range []string{"title", "build", "environment", "question", "instruction", "expected", "section"} {
					var page map[string]any
					if err := json.Unmarshal(frame[6:], &page); err != nil {
						ht.Fatal(err)
					}
					form := page["form"].(map[string]any)
					target := form
					if field != "title" && field != "build" && field != "environment" {
						target = form["points"].([]any)[0].(map[string]any)
					}
					target[field] = "A\x00"
					body, err := json.Marshal(page)
					if err != nil {
						ht.Fatal(err)
					}
					cases = append(cases, append(bytes.Clone(frame[:6]), body...))
				}
			case 139, 165, 171, 172, 173:
				// The next label in the fixture is Z. Test both a duplicate and a descending pair.
				for _, first := range []string{"Z", "z" + label} {
					bad, _, _, _ := m.field.generate(ht, op, fixture.frame, first, n)
					cases = append(cases, bad)
				}
			}
			if m.field.width == 0 {
				bad := bytes.Clone(frame)
				if m.field.json {
					bad[start] = '!'
				} else {
					binary.BigEndian.PutUint16(bad[start:], 0xffff)
				}
				cases = append(cases, bad)
			}
			for i, b := range cases {
				valid := i == 0
				body := b[2:]
				if op == 100 {
					body = b
				}
				got, err := m.decode(body)
				if valid {
					if err != nil {
						ht.Fatalf("Go %d rejected %s=%q: %v", op, m.goField, want, err)
					}
					if g := responseProjection(got, m.goField); g != want {
						ht.Fatalf("Go %d %s=%q want %q", op, m.goField, g, want)
					}
				} else if err == nil {
					ht.Fatalf("Go %d accepted negative %d frame=%x", op, i, b)
				}
				path := filepath.Join(dir, fmt.Sprintf("%d-%d.bin", op, i))
				if err := os.WriteFile(path, b, 0600); err != nil {
					ht.Fatal(err)
				}
				if fixture.odin {
					odinPaths = append(odinPaths, path)
					v := "null"
					if valid {
						encoded, _ := json.Marshal(want)
						v = string(encoded)
					}
					odinWants = append(odinWants, v)
				}
				jsInputs = append(jsInputs, jsInput{path, m.jsField})
				var jsWant any
				if m.kind == "" {
					jsWant = "unsupported"
				} else if valid {
					jsWant = []any{op, m.kind, want}
				}
				w, _ := json.Marshal(jsWant)
				jsWants = append(jsWants, string(w))
			}
		}
		check := func(cmd *exec.Cmd, paths, wants []string) {
			out, e := cmd.CombinedOutput()
			if e != nil {
				ht.Fatalf("%s: %v: %s", cmd.Path, e, out)
			}
			lines := strings.Split(strings.TrimSuffix(string(out), "\n"), "\n")
			if len(lines) != len(wants) {
				ht.Fatalf("%s: got %d results for %d frames: %s", cmd.Path, len(lines), len(wants), out)
			}
			for i, line := range lines {
				var got, want any
				if json.Unmarshal([]byte(line), &got) != nil || json.Unmarshal([]byte(wants[i]), &want) != nil || !reflect.DeepEqual(got, want) {
					ht.Fatalf("%s %s: got %s want %s", cmd.Path, filepath.Base(paths[i]), line, wants[i])
				}
			}
		}
		check(exec.Command(probe, odinPaths...), odinPaths, odinWants)
		input, _ := json.Marshal(jsInputs)
		cmd := exec.Command("node", "testdata/responses.cjs")
		cmd.Stdin = bytes.NewReader(input)
		paths := make([]string, len(jsInputs))
		for i, b := range jsInputs {
			paths[i] = b.Path
		}
		check(cmd, paths, jsWants)
	}, hegel.WithTestCases(32), hegel.WithDatabase(""))
}
