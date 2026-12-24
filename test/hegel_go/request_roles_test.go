package pilot_test

import (
	"bytes"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"testing"

	p "github.com/heavyhorst/nrc/protocol-go"
	"hegel.dev/go/hegel"
)

// Model the request from input values, never by decoding the producer's bytes.
func graphRankRequestModel(ht *hegel.T, anchors, candidates []p.GraphRankEntity, corr uint32) ([]byte, []any) {
	type entity struct {
		Type uint16 `json:"target_type"`
		ID   uint64 `json:"target_id"`
	}
	wire := []any{uint64(0)}
	fields := []any{0}
	for _, group := range [][]p.GraphRankEntity{anchors, candidates} {
		wire = append(wire, byte(len(group)))
		values := make([]entity, len(group))
		for i, e := range group {
			wire = append(wire, e.Type, e.ID)
			values[i] = entity{e.Type, e.ID}
		}
		fields = append(fields, values)
	}
	wire = append(wire, byte(2), uint16(1), byte(0), byte(1), corr)
	return requestWire(ht, wire...), append(fields, 2, 1, 0, 1, corr)
}

// Scope: every client request dispatched by protocol_fuzz.exercise except 79
// (separate incident cursor property). Go returns bodies for older opcodes and
// complete frames for the monitoring and JSON operations starting at 68.
func TestRequestRoleParity(t *testing.T) {
	dir := t.TempDir()
	probe := filepath.Join(dir, "requests")
	batch := filepath.Join(dir, "batch")
	odin := os.Getenv("ODIN_BIN")
	if odin == "" {
		odin = "odin"
	}
	if out, err := exec.Command(odin, "build", "testdata/request_receiver.odin", "-file", "-out:"+probe).CombinedOutput(); err != nil {
		t.Fatalf("build request receiver: %v\n%s", err, out)
	}
	enum, err := exec.Command(probe, "--opcodes").Output()
	if err != nil {
		t.Fatal(err)
	}
	declared := strings.Fields(string(enum))
	hegel.Test(t, func(ht *hegel.T) {
		a := hegel.Draw(ht, hegel.Integers(uint64(1), uint64(math.MaxUint64)))
		b := hegel.Draw(ht, hegel.Integers(uint64(1), uint64(math.MaxUint64)))
		v := hegel.Draw(ht, hegel.Integers(int64(1), int64(math.MaxInt64-1)))
		c := requestCorr(ht)
		n := hegel.Draw(ht, hegel.Integers(uint16(1), uint16(16)))
		s := fmt.Sprintf("user%x", hegel.Draw(ht, hegel.Integers(uint32(0), uint32(math.MaxUint32))))
		id, other, rev := fmt.Sprint(a), fmt.Sprint(b), fmt.Sprint(v)
		ids := make([]uint64, 64)
		idStrings := make([]string, len(ids))
		for i := range ids {
			ids[i] = a + uint64(i)
		}
		ids[1], ids[63] = 1<<63, ids[0]
		for i, id := range ids {
			idStrings[i] = strconv.FormatUint(id, 10)
		}
		params, _ := json.Marshal(map[string]any{"id": id, "other": other, "revision": rev, "corr": c, "text": s, "limit": n, "ids": idStrings})
		out, err := exec.Command("node", "testdata/request_roles.cjs", string(params)).CombinedOutput()
		if err != nil {
			ht.Fatalf("JS encoder: %v: %s", err, out)
		}
		var encodedJS struct {
			Frames       map[uint16]string
			Guarded      map[uint16]string
			GroupedSlice string
			TaskCreates  [2]string
		}
		if err := json.Unmarshal(out, &encodedJS); err != nil {
			ht.Fatal(err)
		}
		js := encodedJS.Frames
		must := func(b []byte, e error) []byte {
			if e != nil {
				ht.Fatal(e)
			}
			return b
		}
		frames := map[uint16][]byte{}
		add := func(op uint16, frame []byte) {
			if _, exists := frames[op]; exists {
				ht.Fatalf("duplicate opcode %d", op)
			}
			if op < 68 || op == 81 {
				frame = append(binary.BigEndian.AppendUint16(nil, op), frame...)
			}
			frames[op] = frame
		}
		add(1, p.EncodeSendMessage(int64(a), c, s, 1))
		add(2, p.EncodeSubscribeConvs(int64(a), int64(b)))
		add(3, p.EncodeUnsubscribeConvsWithCorrelation(c, int64(a), int64(b)))
		add(8, p.EncodeStats(v))
		add(16, p.EncodeStartDMWithCorrelation(s, c))
		add(17, p.EncodeListDMsWithCorrelation(c))
		add(18, p.EncodeLeaveDMWithCorrelation(a|p.DMConvFlag, c))
		add(19, p.EncodePing(v))
		add(20, p.EncodeTaskCreateFullWithCorrelation(0, s, "desc", 1, "project", nil, c))
		add(21, p.EncodeTaskUpdateFullWithProjectAndCorrelation(0, int64(a), s, "desc", 1, "owner", 2, 0, "", v, b, []p.Attachment{}, "project", c))
		add(22, p.EncodeTaskDeleteWithCorrelation(0, int64(a), c))
		add(23, p.EncodeTaskMoveAppendWithCorrelation(0, int64(a), 1, c))
		add(24, p.EncodeGetTasksWithCorrelation(0, c))
		add(25, must(p.EncodeListTasksPaged(0, 1, n, &p.TaskPageCursor{SortAt: v, TaskID: b}, c)))
		add(26, p.EncodeGetTask(0, a, c))
		task := must(p.EncodeTransactionTaskCreate(p.TransactionTaskCreate{Priority: 128, Title: s, Description: "desc", BlockedBy: p.Existing(p.TransactionEntityTask, 0)}))
		edge := must(p.EncodeTransactionEdgeCreate(p.TransactionEdgeCreate{Source: p.CreatedBy(p.TransactionEntityTask, 0), Target: p.Existing(p.TransactionEntityAsset, b), Relation: 7}))
		add(27, must(p.EncodeApplyTransaction(c, []p.TransactionOperation{{Type: p.TransactionOpTaskCreate, Body: task}, {Type: p.TransactionOpEdgeCreate, Body: edge}})))
		add(28, must(p.EncodeTaskQuery(p.TaskQuery{StatusMask: 1, Limit: 100, Sort: p.TaskQuerySortPriority, Color: 255, Assignee: &s, OverdueBefore: v, CorrelationID: c})))
		add(29, p.EncodeListTaskProjects(0, c))
		add(30, p.EncodeCreateAssetWithCorrelation(0, 5, 1, a, "preview", s, c))
		add(31, p.EncodeUpdateAssetWithCorrelation(0, a, "preview", s, c))
		add(32, p.EncodeDeleteAssetWithCorrelation(0, a, c))
		add(33, p.EncodeGetAssetWithCorrelation(0, a, c))
		add(34, p.EncodeListAssetsWithCorrelation(0, true, 5, true, c))
		add(35, p.EncodeListAssetsPagedWithCorrelation(0, 5, true, n, true, v, a, c))
		add(36, p.EncodeListAssetsPagedByProjectWithCorrelation(0, 5, false, n, true, v, a, s, c))
		add(37, p.EncodeListNoteProjectsWithCorrelation(0, c))
		add(38, p.EncodeListAssetsPagedByTagWithCorrelation(0, 5, true, n, true, v, b, s, c))
		add(39, p.EncodeListNoteTagsWithCorrelation(0, c))
		add(40, p.EncodeCreateEdgeWithCorrelation(0, 2, a, 1, b, 1, c))
		add(41, p.EncodeDeleteEdgeWithCorrelation(0, a, c))
		add(42, p.EncodeListEdgesWithCorrelation(0, 2, a, c))
		add(43, p.EncodeListAllEdgesWithCorrelation(0, c))
		add(44, p.EncodeGraphQueryWithCorrelation(0, 2, a, 2, 1, 0, 0, c))
		add(45, p.EncodeGraphShortestPathWithCorrelation(0, 2, a, 1, b, 1, 2, 3, 1, c))
		add(46, p.EncodeGraphDegreeWithCorrelation(0, n, 2, 1, c))
		add(47, p.EncodeGraphCommonNeighborsWithCorrelation(0, 2, a, 1, b, 1, 0, c))
		var mid p.ClientMessageID
		binary.BigEndian.PutUint64(mid[:8], a)
		binary.BigEndian.PutUint64(mid[8:], b)
		add(48, must(p.EncodeSendMessageV2(a, mid, c, 1, s)))
		add(49, must(p.EncodeSubscribeConvsV2(c, a, b)))
		add(50, must(p.EncodeListMessagesBefore(a, b, n, c)))
		add(51, must(p.EncodeReplayMessagesAfter(a, b, n, c)))
		var anchors [6]p.GraphRankEntity
		var candidates [51]p.GraphRankEntity
		for i := range anchors {
			anchors[i] = p.GraphRankEntity{Type: uint16(2 - i%2), ID: (a &^ 127) | uint64(i+1)}
		}
		for i := range candidates {
			candidates[i] = p.GraphRankEntity{Type: uint16(1 + i%2), ID: (b &^ 127) | uint64(i+8)}
		}
		// Sorting either list by ID must change the expected wire order.
		anchors[0], anchors[1] = anchors[1], anchors[0]
		candidates[0], candidates[1] = candidates[1], candidates[0]
		encodeRank := func(as, cs []p.GraphRankEntity) ([]byte, error) {
			return p.EncodeGraphRankWithCorrelation(0, as, cs, 2, 1, 0, 1, c)
		}
		rankWire, rankFields := graphRankRequestModel(ht, anchors[:2], candidates[:2], c)
		add(52, must(encodeRank(anchors[:2], candidates[:2])))
		add(53, p.EncodeListAllEdgesPaged(0, n, b, c))
		add(54, p.EncodeListEdgesPaged(0, 1, a, n, b, c))
		add(55, must(p.EncodeSearchCustomers(0, n, b, true, s, c)))
		add(56, p.EncodeListTaskSlices(0, p.SliceQuery{Limit: n, HasOwner: true, Owner: s, Project: "project", IncludeReviews: true, IncludeGroups: true}, c))
		add(57, p.EncodeListTaskAssignees(0, c))
		add(58, must(p.EncodeCalendarQuery(p.CalendarQuery{Start: v, End: v + 1, Limit: 100, Assignee: s, Project: "project", CorrelationID: c})))
		add(59, p.EncodeListTaskProjects(0, c)) // overview uses the project-register body
		add(60, must(p.EncodeGetRecordsByIDs(ids, true, c)))
		add(61, must(p.EncodeGetRecordsByIDs(ids, false, c)))
		add(62, must(p.EncodeListHistory(p.ListHistoryRequest{Kind: 1, EntityID: a, Before: b, Limit: int(n), CorrelationID: c})))
		add(63, must(p.EncodeTicketQuery(c, json.RawMessage(fmt.Sprintf(`{"limit":%d}`, n)))))
		add(64, must(p.EncodeListTaskDependents(0, a, 50, b, c)))
		add(65, p.EncodeListSliceOwners(0, c))
		add(66, p.EncodeListTicketAssignees(0, c))
		add(67, p.EncodeListCalendarPeople(0, c))
		add(68, must(p.EncodeApplyMonitorRun(p.ApplyMonitorRun{CorrelationID: c, MonitorID: a, Revision: v, Sequence: b, Failed: true})))
		add(69, must(p.EncodeControlMonitorInstance(p.ControlMonitorInstance{CorrelationID: c, MonitorID: a, Revision: v, InstanceID: b, Action: 2})))
		add(70, must(p.EncodeActOnIncident(p.ActOnIncident{CorrelationID: c, IncidentID: a, Revision: v, Action: 1, Assignee: s})))
		add(71, must(p.EncodeMonitorDelivery(p.MonitorDelivery{CorrelationID: c, MonitorID: a, Stream: 1, Action: 6})))
		add(72, must(p.EncodeGetMonitorState(a, c)))
		add(73, must(p.EncodeQueryMonitorStatus(p.MonitorStatusQuery{MonitorID: a, CorrelationID: c, Limit: 16, IncludeRetired: true})))
		add(74, must(p.EncodeChronicleRequest(p.ChronicleRequest{Op: "status"}, c)))
		add(75, must(p.EncodeMonitorHistory(a, 0, 0, 0, false)))
		add(76, must(p.EncodeListOpenIncidents(p.ListOpenIncidentsRequest{CorrelationID: c, CursorID: b, Limit: uint8(n)})))
		add(77, must(p.EncodeReviewRequest(p.ReviewRequest{Op: "get", FormID: id}, c)))
		add(78, must(p.EncodePortalAccountRequest(p.PortalAccountRequest{Op: "list", Cursor: id}, c)))
		add(80, must(p.EncodeCustomerProjectRequest(p.CustomerProjectRequest{Op: "task_update", ProjectID: id, TaskID: other, IfRevision: rev, Title: s}, c)))
		add(81, must(p.EncodeOperation(22, frames[22][2:], mid)))

		// Independent wire oracle: matching producer bugs (e.g. swapping two
		// u64s) still produce valid frames, so Odin acceptance alone is not enough.
		wire := func(fields ...any) []byte { return requestWire(ht, fields...) }
		room := uint64(0)
		register := wire(room, c)
		assetFields := wire(byte(0), uint32(len(s)), "preview", s, uint16(0), c)
		taskBody := wire(room, byte(0), byte(128), uint16(0), int64(0), byte(0), byte(1), uint16(0), uint64(0), s, "desc", "", "")
		edgeBody := wire(room, byte(1), byte(1), uint16(0), uint64(0), byte(0), byte(2), uint16(0), b, uint16(7))
		jsReview := `{"op":"get","form_id":"` + id + `"}`
		goReview := `{"op":"get","form_id":"` + id + `","if_revision":"","form":{"version":0,"title":"","build":"","environment":"","released_at":"","points":null}}`
		expected := map[uint16][]byte{
			1: wire(a, c, byte(1), s), 2: wire(uint16(2), a, b), 3: wire(uint16(2), a, b, c), 8: wire(v),
			16: wire(s, c), 17: wire(c), 18: wire(a|uint64(1)<<63, c), 19: wire(v),
			20: wire(room, s, "desc", byte(1), byte(0), "", int64(0), uint16(0), byte(0), c, "project"),
			21: wire(room, a, s, "desc", byte(1), "owner", byte(2), byte(0), "", v, b, uint16(0), c, "project"),
			22: wire(room, a, c), 23: wire(room, a, byte(1), byte(1), uint16(0), c), 24: register,
			25: wire(room, byte(1), n, true, v, b, c), 26: wire(room, a, c),
			27: wire(byte(1), byte(0), uint16(2), c, byte(1), byte(0), uint32(len(taskBody)), taskBody, byte(5), byte(0), uint32(len(edgeBody)), edgeBody),
			28: wire(room, byte(1), uint16(100), byte(0), false, byte(255), byte(0), v, true, s, false, "", false, int64(0), "", uint64(0), c), 29: register,
			30: wire(room, uint16(5), uint16(1), a, assetFields), 31: wire(room, a, assetFields), 32: wire(room, a, c), 33: wire(room, a, c),
			34: wire(room, true, uint16(5), true, c), 35: wire(room, uint16(5), true, n, true, v, a, c),
			36: wire(room, uint16(5), false, n, true, v, a, s, c), 37: register, 38: wire(room, uint16(5), true, n, true, v, b, s, c), 39: register,
			40: wire(room, uint16(2), a, uint16(1), b, uint16(1), c), 41: wire(room, a, c), 42: wire(room, uint16(2), a, c), 43: register,
			44: wire(room, uint16(2), a, byte(2), uint16(1), byte(0), byte(0), c),
			45: wire(room, uint16(2), a, uint16(1), b, uint16(1), byte(2), byte(3), byte(1), c), 46: wire(room, n, uint16(2), uint16(1), c),
			47: wire(room, uint16(2), a, uint16(1), b, uint16(1), byte(0), c), 48: wire(a, a, b, c, byte(1), s), 49: wire(uint16(2), a, b, c),
			50: wire(a, b, n, c), 51: wire(a, b, n, c), 52: rankWire,
			53: wire(room, n, b, c), 54: wire(room, uint16(1), a, n, b, c), 55: wire(room, n, b, true, s, c),
			56: wire(room, false, true, s, false, "", n, false, c, "project", byte(3)), 57: register,
			58: wire(room, v, v+1, uint16(100), false, int64(0), byte(0), uint64(0), s, "project", c), 59: register,
			60: wire(room, c, true, uint16(64), ids), 61: wire(room, c, false, uint16(64), ids), 62: wire(room, byte(1), a, b, n, c),
			63: wire(c, []byte(fmt.Sprintf(`{"limit":%d}`, n))), 64: wire(room, a, uint16(50), b, c), 65: register, 66: register, 67: register,
			68: wire(c, a, v, b, true, uint16(0)), 69: wire(c, a, v, b, byte(2)), 70: wire(c, a, v, byte(1), s),
			71: wire(c, a, byte(1), byte(6), uint64(0), int64(0), byte(0)), 72: wire(c, a), 73: wire(c, a, uint64(0), byte(0), int64(0), byte(16), true),
			74: wire([]byte(`{"op":"status"}`), c), 75: wire(uint32(1), a, uint64(0), uint64(0), int64(0), false), 76: wire(c, b, byte(n)),
			77: wire([]byte(goReview), c), 78: wire([]byte(`{"op":"list","cursor":"`+id+`"}`), c),
			80: wire([]byte(fmt.Sprintf(`{"op":"task_update","project_id":"%s","task_id":"%s","if_revision":"%s","title":"%s"}`, id, other, rev, s)), c),
			81: wire(a, b, uint16(22), room, a, c),
		}
		// Semantic oracle for the generated variant, independent of both the wire
		// bytes and the parser. JSON tuples keep uint64s exact across the process boundary.
		operationFields := func(inner uint16, guard int64) []any {
			// Odin returns the entire inner frame. Marshal it as numbers, not base64.
			packet := wire(inner, expected[inner])
			values := make([]int, len(packet))
			for i, octet := range packet {
				values[i] = int(octet)
			}
			return []any{mid, guard, values}
		}
		fields := map[uint16][]any{
			1: {a, c, 1, s}, 2: {[]uint64{a, b}}, 3: {[]uint64{a, b}, c}, 8: {v, false, 0},
			16: {s, c}, 17: {c}, 18: {a | p.DMConvFlag, c}, 19: {v},
			20: {0, s, "desc", 1, 0, "", 0, 0, 0, "project", c, [16]byte{}},
			21: {0, a, s, "desc", 1, "owner", 2, 0, "", v, b, 0, false, "project", c},
			22: {0, a, c}, 23: {0, a, 1, 1, 0, c}, 24: {0, c}, 25: {0, 1, n, true, v, b, c}, 26: {0, a, c},
			27: {1, c, 1, 0, 0, 128, 0, 0, 0, 1, 0, s, "desc", "", "", 5, 0, 1, 1, 0, 0, 2, b, 7},
			28: {0, 1, 100, 0, false, 255, 0, v, true, s, false, "", false, 0, "", 0, c, 0}, 29: {0, c},
			30: {0, 5, 1, a, 0, len(s), "preview", s, 0, c}, 31: {0, a, 0, len(s), "preview", s, 0, c},
			32: {0, a, c}, 33: {0, a, c}, 34: {0, true, 5, true, c}, 35: {0, 5, true, n, true, v, a, c, false},
			36: {0, 5, false, n, true, v, a, s, c}, 37: {0, c}, 38: {0, 5, true, n, true, v, b, s, c}, 39: {0, c},
			40: {0, 2, a, 1, b, 1, c}, 41: {0, a, c}, 42: {0, 2, a, c}, 43: {0, c},
			44: {0, 2, a, 2, 1, 0, 0, c}, 45: {0, 2, a, 1, b, 1, 2, 3, 1, c}, 46: {0, n, 2, 1, c},
			47: {0, 2, a, 1, b, 1, 0, c}, 48: {a, mid, c, 1, s}, 49: {[]uint64{a, b}, c},
			50: {a, b, n, c}, 51: {a, b, n, c}, 52: rankFields,
			53: {0, n, b, c}, 54: {0, 1, a, n, b, c}, 55: {0, n, b, true, s, c},
			56: {0, false, true, s, false, "", n, false, false, 0, 0, "project", true, true, false, 0, c}, 57: {0, c},
			58: {0, v, v + 1, 100, false, 0, 0, 0, s, "project", c}, 59: {0, c},
			60: {0, c, true, ids}, 61: {0, c, false, ids}, 62: {0, 1, a, b, n, c}, 63: {c, fmt.Sprintf(`{"limit":%d}`, n)},
			64: {0, a, 50, b, c}, 65: {0, c}, 66: {0, c}, 67: {0, c},
			68: {c, a, v, b, true, 0}, 69: {c, a, v, b, 2}, 70: {c, a, v, 1, s}, 71: {c, a, 1, 6, 0, 0, ""},
			72: {c, a, false, 0, 0, 0, 0}, 73: {c, a, 0, 0, 0, 16, true, 0, ""}, 74: {"status", c},
			75: {1, a, 0, 0, 0, false}, 76: {c, b, n}, 77: {"get", id, c}, 78: {"list", id, c}, 80: {"task_update", id, other, rev, s, c},
			81: operationFields(22, 0),
		}
		var codes []int
		for op := range frames {
			codes = append(codes, int(op))
		}
		sort.Ints(codes)
		if len(codes)+1+len(responseModels) != len(declared) || len(js) != 61 {
			ht.Fatalf("opcode inventory: %d requests plus 79, %d responses, %d declared, %d JS request encoders plus 79", len(codes), len(responseModels), len(declared), len(js))
		}
		for _, value := range declared {
			n, e := strconv.ParseUint(value, 10, 16)
			if e != nil {
				ht.Fatal(e)
			}
			op := uint16(n)
			if _, response := responseModels[op]; !response && op != p.C_ListIncidents && frames[op] == nil {
				ht.Fatalf("Odin opcode %d has no Hegel model", op)
			}
		}
		type verdict struct {
			op     uint16
			source string
			fields []any // nil for rejected frames
		}
		var checks []verdict
		var input []byte
		queue := func(op uint16, source string, f []byte, values []any) {
			checks = append(checks, verdict{op, source, values})
			input = binary.BigEndian.AppendUint32(input, uint32(len(f)))
			input = append(input, f...)
		}
		for _, code := range codes {
			op := uint16(code)
			g := frames[op]
			if len(g) < 3 || binary.BigEndian.Uint16(g) != op || !bytes.Equal(expected[op], g[2:]) {
				ht.Fatalf("Go opcode %d: frame=%x expected body=%x", op, g, expected[op])
			}
			if len(fields[op]) == 0 {
				ht.Fatalf("missing decoded field model for opcode %d", op)
			}
			queue(op, "Go", g, fields[op])
			if op == 20 {
				for i, project := range []string{"", "project"} {
					body := must(p.EncodeTaskCreateWithOperationID(0, s, "desc", 1, project, nil, c, mid))
					browser := must(hex.DecodeString(encodedJS.TaskCreates[i]))
					prefix := wire(op, room, s, "desc", byte(1), byte(0), "", int64(0), uint16(0), byte(0), c, project)
					want := wire(prefix, a, b)
					if !bytes.Equal(wire(op, body), want) || !bytes.Equal(browser, want) {
						ht.Fatalf("create operation ID: Go=%x JS=%x want=%x", wire(op, body), browser, want)
					}
					values := []any{0, s, "desc", 1, 0, "", 0, 0, 0, project, c, mid}
					queue(op, "Go operation ID", wire(op, body), values)
					queue(op, "JS operation ID", browser, values)
					queue(op, "zero operation ID", wire(prefix, [16]byte{}), nil)
					queue(op, "short operation ID", want[:len(want)-1], nil)
					queue(op, "long operation ID", wire(want, byte(1)), nil)
				}
			}
			if op == 52 {
				checkRank := func(name string, as, cs []p.GraphRankEntity, valid bool) {
					want, values := graphRankRequestModel(ht, as, cs, c)
					body, err := encodeRank(as, cs)
					if valid {
						if err != nil || !bytes.Equal(body, want) {
							ht.Fatalf("Go graph rank %s: %x, %v; want %x", name, body, err, want)
						}
						queue(op, name, wire(op, body), values)
					} else {
						if err == nil {
							ht.Fatalf("Go graph rank accepted %s", name)
						}
						// Send the complete invalid frame, not a truncated valid frame.
						queue(op, name, wire(op, want), nil)
					}
				}
				checkRank("zero candidates", anchors[:1], nil, true)
				checkRank("one anchor", anchors[:1], candidates[:1], true)
				checkRank("zero anchors", nil, candidates[:1], false)
				checkRank("both limits", anchors[:5], candidates[:50], true)
				checkRank("six anchors", anchors[:6], candidates[:50], false)
				checkRank("51 candidates", anchors[:5], candidates[:51], false)
				// The 2+2 inventory frame is the valid control for each single-field change.
				for _, group := range []string{"anchor", "candidate"} {
					as, cs := anchors, candidates
					e := &as[1]
					if group == "candidate" {
						e = &cs[1]
					}
					typ := e.Type
					e.Type = 99
					checkRank("bad second "+group+" type", as[:2], cs[:2], false)
					e.Type, e.ID = typ, 0
					checkRank("zero second "+group+" ID", as[:2], cs[:2], false)
				}
			}
			if op == 74 {
				retry := must(p.EncodeChronicleRequest(p.ChronicleRequest{Op: "requeue", Sources: []string{id}}, c))
				queue(op, "retry one parked source", retry, []any{"requeue", id, c})
				for _, sources := range []string{`[]`, `["1","2"]`} {
					queue(op, "wrong retry scope", wire(op, []byte(`{"op":"requeue","sources":`+sources+`}`), c), nil)
				}
			}
			if op == 56 {
				// The browser requests both; the Go encoder can select reviews alone.
				reviews := p.EncodeListTaskSlices(0, p.SliceQuery{Limit: n, HasOwner: true, Owner: s, Project: "project", IncludeReviews: true}, c)
				if !bytes.Equal(reviews, wire(room, false, true, s, false, "", n, false, c, "project", byte(1))) {
					ht.Fatalf("opcode 56 reviews-only wire: %x", reviews)
				}
				queue(op, "Go reviews only", append(binary.BigEndian.AppendUint16(nil, op), reviews...), []any{0, false, true, s, false, "", n, false, false, 0, 0, "project", true, false, false, 0, c})

				groupID, sliceID := uint64(n), a|(uint64(1)<<63)
				cursor := &p.SliceCursor{Closed: true, SortAt: -v, SliceID: sliceID}
				body := p.EncodeListTaskSlices(0, p.SliceQuery{IncludeClosed: true, HasOwner: true, Owner: s, Limit: n, Cursor: cursor, Project: "project", IncludeReviews: true, IncludeGroups: true, GroupID: &groupID}, c)
				grouped := append(binary.BigEndian.AppendUint16(nil, op), body...)
				browser := must(hex.DecodeString(encodedJS.GroupedSlice))
				want := wire(op, room, true, true, s, false, "", n, true, true, -v, sliceID, c, "project", byte(7), groupID)
				if !bytes.Equal(grouped, want) || !bytes.Equal(browser, want) {
					ht.Fatalf("group-filtered slice page: Go=%x JS=%x want=%x", grouped, browser, want)
				}
				values := []any{0, true, true, s, false, "", n, true, true, -v, sliceID, "project", true, true, true, groupID, c}
				queue(op, "Go group filter", grouped, values)
				queue(op, "JS group filter", browser, values)
				badFlags := bytes.Clone(grouped)
				badFlags[len(badFlags)-9] = 5 // group ID present without include_groups; keep all eight ID bytes
				queue(op, "group ID without groups flag", badFlags, nil)
			}

			queue(op, "truncated body", g[:3], nil)
			// Keep the opcode and most of the body intact. For optional tails
			// or opaque payloads, corrupt a required field instead of assuming
			// every prefix is invalid (some are valid older wire versions).
			bad := bytes.Clone(g)
			switch op {
			case 2, 3, 16, 49: // subscription count or username length
				binary.BigEndian.PutUint16(bad[2:], 0xffff)
			case 20, 21: // title length
				offset := 10
				if op == 21 {
					offset += 8
				}
				binary.BigEndian.PutUint16(bad[offset:], 0xffff)
			case 27: // first operation's declared size, not the outer count
				retagged := bytes.Clone(g)
				retagged[10] = p.TransactionOpTaskDelete // leave the TaskCreate body and length intact
				queue(op, "TaskCreate body tagged TaskDelete", retagged, nil)
				binary.BigEndian.PutUint32(bad[12:], math.MaxUint32)
			case 56:
				bad[11] = 2 // invalid has_owner flag
			case 60, 61:
				bad = append(bad, make([]byte, 8)...)
				binary.BigEndian.PutUint16(bad[15:], 65)
			case 63:
				bad = bad[:7] // ticket query envelope requires at least two opaque JSON bytes
			case 74, 77, 78, 80:
				bad[2] = '!' // keep JSON length and correlation unchanged
			case 81:
				const marker = uint16(0xffff)
				for _, inner := range []uint16{21, 22, 23, 31, 32} {
					body := must(p.EncodeGuardedOperation(inner, frames[inner][2:], mid, v+1))
					browser := must(hex.DecodeString(encodedJS.Guarded[inner]))
					want := wire(op, a, b, marker, v+1, inner, expected[inner])
					if !bytes.Equal(wire(op, body), want) || !bytes.Equal(browser, want) {
						ht.Fatalf("guarded %d: Go=%x JS=%x want=%x", inner, wire(op, body), browser, want)
					}
					values := operationFields(inner, v+1)
					queue(op, "Go guarded", wire(op, body), values)
					queue(op, "JS guarded", browser, values)
				}
				for _, inner := range []uint16{20, 27, 30, 40, 41, 81} {
					if _, err := p.EncodeGuardedOperation(inner, frames[inner][2:], mid, v); err == nil {
						ht.Fatalf("Go accepted guarded opcode %d", inner)
					}
					queue(op, fmt.Sprintf("invalid guarded opcode %d", inner), wire(op, mid, marker, v, frames[inner]), nil)
				}
				for _, guard := range []int64{0, -1, math.MinInt64} {
					if _, err := p.EncodeGuardedOperation(22, frames[22][2:], mid, guard); err == nil {
						ht.Fatalf("Go accepted guard %d", guard)
					}
					queue(op, "nonpositive guard", wire(op, mid, marker, guard, frames[22]), nil)
				}
				prefix := wire(op, mid, marker, v, byte(0))
				for size := 19; size <= len(prefix); size++ {
					queue(op, "truncated guard or opcode", prefix[:size], nil)
				}
				queue(op, "zero guarded ID", wire(op, [16]byte{}, marker, v, frames[22]), nil)
				queue(op, "wrapped create task", wire(op, a, b, frames[20]), nil)
				queue(op, "nested operation", wire(op, a, b, g), nil)
				clear(bad[2:18])
			default:
				bad = bad[:len(bad)-1]
			}
			queue(op, "damaged body", bad, nil)
			switch op {
			case 8, 52, 68, 69, 71, 72, 75, 78: // No protocol-js producer for these operations.
				if _, exists := js[op]; exists {
					ht.Fatalf("unexpected JS producer for %d", op)
				}
				continue
			}
			j, err := hex.DecodeString(js[op])
			if err != nil || len(j) < 3 || binary.BigEndian.Uint16(j) != op {
				ht.Fatalf("invalid JS frame %d: %x", op, j)
			}
			if op == 77 { // JSON admits equivalent default values; check each producer's exact representation separately.
				if !bytes.Equal(j[2:], wire([]byte(jsReview), c)) {
					ht.Fatalf("review get representations: Go=%q JS=%q", g, j)
				}
			} else if !bytes.Equal(j, g) {
				ht.Fatalf("opcode %d producer disagreement: Go=%x JS=%x", op, g, j)
			}
			queue(op, "JS", j, fields[op])
		}
		if err := os.WriteFile(batch, input, 0600); err != nil {
			ht.Fatal(err)
		}
		out, err = exec.Command(probe, batch).CombinedOutput()
		if err != nil {
			ht.Fatalf("Odin: %v: %s", err, out)
		}
		lines := strings.Split(strings.TrimSuffix(string(out), "\n"), "\n")
		if len(lines) != len(checks) {
			ht.Fatalf("missing Odin verdicts: %s", out)
		}
		for i, ch := range checks {
			want := "invalid"
			if ch.fields != nil {
				encoded, err := json.Marshal(ch.fields)
				if err != nil {
					ht.Fatal(err)
				}
				want = string(encoded)
			}
			if lines[i] != want {
				ht.Fatalf("Odin opcode %d %s: %q, want %q; Go frame=%x", ch.op, ch.source, lines[i], want, frames[ch.op])
			}
		}
	}, hegel.WithTestCases(100), hegel.WithDatabase(""))
}
