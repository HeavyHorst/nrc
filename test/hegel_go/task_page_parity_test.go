package pilot_test

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"testing"

	p "github.com/heavyhorst/nrc/protocol-go"
	"hegel.dev/go/hegel"
)

// Each adapter emits a header tuple followed by task and attachment tuples.
// JSON integers are compared without a float64 conversion. null means malformed,
// not a successfully decoded page reporting a server-side error.
func pageRows(page *p.TaskListPage) [][]any {
	rows := [][]any{{page.ConvID, page.Success, len(page.Tasks), page.HasMore, page.NextCursor.SortAt, page.NextCursor.TaskID, page.TotalCount, page.ErrorMessage, page.CorrelationID}}
	for _, t := range page.Tasks {
		rows = append(rows, []any{t.ID, uint64(t.ConvID), t.Title, t.Description, t.Status, t.OrderIndex, t.Assignee, t.Priority, t.Color, t.CreatedBy, t.CreatedAt, t.UpdatedAt, t.ExternalRef, t.DueAt, t.BlockedBy, t.CompletedAt, t.CompletedBy, t.Project, len(t.Attachments)})
		for _, a := range t.Attachments {
			rows = append(rows, []any{a.FileId, a.Filename, a.Size, a.MimeType, a.UploadedAt})
		}
	}
	return rows
}

func TestTaskListPageParity(t *testing.T) {
	dir := t.TempDir()
	probe := filepath.Join(dir, "task-page")
	odin := os.Getenv("ODIN_BIN")
	if odin == "" {
		odin = "odin"
	}
	if out, err := exec.Command(odin, "build", "testdata/task_page.odin", "-file", "-out:"+probe).CombinedOutput(); err != nil {
		t.Fatalf("build Odin adapter: %v\n%s", err, out)
	}
	hegel.Test(t, func(ht *hegel.T) {
		n := hegel.Draw(ht, hegel.Integers(0, 3))
		base := p.TaskListPage{
			ConvID: recordID(ht), Success: hegel.Draw(ht, hegel.Booleans()), Tasks: make([]*p.Task, 0, n),
			CorrelationID: recordCorrelation(ht), TotalCount: hegel.Draw(ht, hegel.Integers(uint32(n), uint32(math.MaxUint32))),
			ErrorMessage: recordText(ht),
		}
		header := recordWire(p.S_TaskListPage, base.ConvID, base.Success, uint16(n))
		for range n {
			task, wire := recordTask(ht, base.ConvID)
			base.Tasks = append(base.Tasks, task)
			header = append(header, wire...)
		}
		type sample struct {
			frame []byte
			want  *p.TaskListPage
		}
		var samples []sample
		// Fixed wire counterexample: the BOM is field content, and a size with
		// bit 63 set remains positive. Exercise both JS string readers.
		fixed := &p.Task{Title: "\ufeffHi", Attachments: []p.Attachment{{Size: 1 << 63}}}
		fixedPage := &p.TaskListPage{Tasks: []*p.Task{fixed}, TotalCount: 1, ErrorMessage: "\ufefferror"}
		fixedWire := recordWire(p.S_TaskListPage, uint64(0), false, uint16(1),
			uint64(0), uint64(0), "\ufeffHi", "", byte(0), uint16(0), "", byte(0), byte(0), "", int64(0), int64(0), "", int64(0), uint64(0), int64(0), "", "",
			uint16(1), "", "", uint64(1<<63), "", int64(0), false, int64(0), uint64(0), uint32(1), "\ufefferror", uint32(0))
		samples = append(samples, sample{fixedWire, fixedPage})
		for _, more := range []bool{false, true} {
			// ID-batch chunks have no cursor; ordinary pages carry full-width cursor fields.
			for _, cur := range []p.TaskPageCursor{{}, {SortAt: int64(recordID(ht)), TaskID: recordID(ht)}} {
				page := base
				page.HasMore, page.NextCursor = more, cur
				frame := append(bytes.Clone(header), recordWire(more, cur.SortAt, cur.TaskID, page.TotalCount, page.ErrorMessage, page.CorrelationID)...)
				if more && n == 0 {
					samples = append(samples, sample{frame, nil})
					continue
				}
				samples = append(samples, sample{frame, &page})
				count, inflated, flag := bytes.Clone(frame), bytes.Clone(frame), bytes.Clone(frame)
				binary.BigEndian.PutUint16(count[11:], uint16(n+1))
				binary.BigEndian.PutUint16(inflated[11:], math.MaxUint16)
				flag[len(header)] = 2
				cut := hegel.Draw(ht, hegel.Integers(2, len(frame)-1))
				for _, bad := range [][]byte{count, inflated, flag, frame[:cut], frame[:len(frame)-1], append(bytes.Clone(frame), 0xa5)} {
					samples = append(samples, sample{bad, nil})
				}
			}
		}
		var paths []string
		for i, s := range samples {
			b, page := s.frame, s.want
			path := filepath.Join(dir, fmt.Sprintf("%d.bin", i))
			if err := os.WriteFile(path, b, 0600); err != nil {
				ht.Fatal(err)
			}
			paths = append(paths, path)
			got, err := p.DecodeTaskListPage(b[2:])
			if page != nil {
				if !reflect.DeepEqual(got, page) || (err == nil) != page.Success {
					ht.Fatalf("Go page=%+v err=%v want=%+v frame=%x", got, err, page, b)
				}
			} else if err == nil || got != nil {
				ht.Fatalf("Go accepted malformed frame=%x", b)
			}
		}
		for _, cmd := range []*exec.Cmd{exec.Command(probe, paths...), exec.Command("node", append([]string{"testdata/task_page.cjs"}, paths...)...)} {
			out, err := cmd.CombinedOutput()
			if err != nil {
				ht.Fatalf("%s: %v: %s", cmd.Path, err, out)
			}
			d := json.NewDecoder(bytes.NewReader(out))
			d.UseNumber()
			for _, s := range samples {
				b := s.frame
				rows := [][]any{nil}
				if s.want != nil {
					rows = pageRows(s.want)
				}
				for _, want := range rows {
					var got any
					if err := d.Decode(&got); err != nil {
						ht.Fatalf("%s: %v, frame=%x", cmd.Path, err, b)
					}
					g, e := json.Marshal(got)
					w, f := json.Marshal(want)
					if e != nil || f != nil || !bytes.Equal(g, w) {
						ht.Fatalf("%s got=%s want=%s frame=%x", cmd.Path, g, w, b)
					}
				}
			}
			var extra any
			if err := d.Decode(&extra); err != io.EOF {
				ht.Fatalf("%s: unexpected remaining output: %s", cmd.Path, out)
			}
		}
	}, hegel.WithTestCases(100), hegel.WithDatabase(""))
}
