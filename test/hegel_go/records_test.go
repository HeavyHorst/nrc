package pilot_test

import (
	"bytes"
	"encoding/binary"
	"math"
	"reflect"
	"testing"

	p "github.com/heavyhorst/nrc/protocol-go"
	"hegel.dev/go/hegel"
)

// Go response decoders take payloads after opcode dispatch. Strings on this
// part of the wire have a two-byte byte length; []byte is an embedded record.
func recordWire(fields ...any) []byte {
	var b bytes.Buffer
	for _, f := range fields {
		switch v := f.(type) {
		case string:
			b.Write(binary.BigEndian.AppendUint16(nil, uint16(len(v))))
			b.WriteString(v)
		case []byte:
			b.Write(v)
		default:
			if err := binary.Write(&b, binary.BigEndian, f); err != nil {
				panic(err)
			}
		}
	}
	return b.Bytes()
}

// Check all public fields, then break framing and each indicated count or
// nested string length independently, keeping every other byte intact.
func checkRecord[T any](t *hegel.T, decode func([]byte) (*T, error), payload []byte, want T, lengths ...int) {
	got, err := decode(payload)
	if err != nil || !reflect.DeepEqual(got, &want) {
		t.Fatalf("%T: got %+v (%v), want %+v", want, got, err, want)
	}
	cut := hegel.Draw(t, hegel.Integers(0, len(payload)-1))
	for _, bad := range [][]byte{payload[:cut], payload[:len(payload)-1], append(bytes.Clone(payload), 0xa5)} {
		if _, err := decode(bad); err == nil {
			t.Fatalf("%T accepted %d bytes (valid length %d)", want, len(bad), len(payload))
		}
	}
	for _, off := range lengths {
		bad := bytes.Clone(payload)
		binary.BigEndian.PutUint16(bad[off:], math.MaxUint16)
		if _, err := decode(bad); err == nil {
			t.Fatalf("%T accepted inflated count or length at %d", want, off)
		}
	}
}

func recordID(t *hegel.T) uint64 {
	return hegel.Draw(t, hegel.Integers(uint64(0), uint64(math.MaxUint64)))
}
func recordText(t *hegel.T) string { return hegel.Draw(t, hegel.Text().MaxSize(12)) }
func recordCorrelation(t *hegel.T) uint32 {
	return hegel.Draw(t, hegel.Integers(uint32(0), uint32(math.MaxUint32)))
}

func recordAttachments(t *hegel.T) ([]p.Attachment, []byte) {
	n := hegel.Draw(t, hegel.Integers(0, 2))
	rows := make([]p.Attachment, n)
	wire := recordWire(uint16(n))
	for i := range rows {
		a := p.Attachment{FileId: recordText(t), Filename: recordText(t), Size: recordID(t), MimeType: recordText(t), UploadedAt: int64(recordID(t))}
		rows[i] = a
		wire = append(wire, recordWire(a.FileId, a.Filename, a.Size, a.MimeType, a.UploadedAt)...)
	}
	return rows, wire
}

func recordTask(ht *hegel.T, conv uint64) (*p.Task, []byte) {
	a, aw := recordAttachments(ht)
	task := &p.Task{
		ID: recordID(ht), ConvID: int64(conv), Title: recordText(ht), Description: recordText(ht),
		Status:     hegel.Draw(ht, hegel.Integers(p.TaskStatusBacklog, p.TaskStatusNote)),
		OrderIndex: uint16(recordID(ht)), Assignee: recordText(ht), Priority: byte(recordID(ht)),
		Color:     hegel.Draw(ht, hegel.Integers(p.TaskColorNone, p.TaskColorGold)),
		CreatedBy: recordText(ht), CreatedAt: int64(recordID(ht)), UpdatedAt: int64(recordID(ht)),
		ExternalRef: recordText(ht), DueAt: int64(recordID(ht)), BlockedBy: recordID(ht),
		CompletedAt: int64(recordID(ht)), CompletedBy: recordText(ht), Project: recordText(ht), Attachments: a,
	}
	w := recordWire(task.ID, task.ConvID, task.Title, task.Description, task.Status, task.OrderIndex,
		task.Assignee, task.Priority, task.Color, task.CreatedBy, task.CreatedAt, task.UpdatedAt,
		task.ExternalRef, task.DueAt, task.BlockedBy, task.CompletedAt, task.CompletedBy, task.Project, aw)
	return task, w
}

func TestRecordTaskResponses(t *testing.T) {
	hegel.Test(t, func(ht *hegel.T) {
		conv, corr := recordID(ht), recordCorrelation(ht)
		n := hegel.Draw(ht, hegel.Integers(0, 3))
		rows := make([]*p.Task, 0, n)
		var records []byte
		// Generate a write acknowledgement even when the list itself is empty.
		for i := 0; i < max(1, n); i++ {
			task, w := recordTask(ht, conv)
			if i < n {
				rows = append(rows, task)
				records = append(records, w...)
			}
			if i != 0 {
				continue
			}
			body := recordWire(w, corr)
			checkRecord(ht, p.DecodeTaskFull, recordWire(conv, true, true, w, "", corr), p.TaskFull{ConvID: conv, Success: true, Task: task, CorrelationID: corr}, 26)
			checkRecord(ht, p.DecodeTaskFull, recordWire(conv, true, false, "", corr), p.TaskFull{ConvID: conv, Success: true, CorrelationID: corr})
			checkRecord(ht, p.DecodeTaskCreated, body, p.TaskCreatedResponse{Task: task, CorrelationID: corr}, 16)
			checkRecord(ht, p.DecodeTaskUpdated, body, p.TaskUpdatedResponse{Task: task, CorrelationID: corr}, 16)
			checkRecord(ht, p.DecodeTaskDeleted, recordWire(task.ID, conv, corr), p.TaskDeletedResponse{TaskID: task.ID, ConvID: conv, CorrelationID: corr})
			checkRecord(ht, p.DecodeTaskMoved, recordWire(task.ID, conv, task.Status, task.OrderIndex, task.CompletedAt, task.CompletedBy, corr), p.TaskMovedResponse{TaskID: task.ID, ConvID: conv, Status: task.Status, OrderIndex: task.OrderIndex, CompletedAt: task.CompletedAt, CompletedBy: task.CompletedBy, CorrelationID: corr}, 27)
		}
		msg := recordText(ht)
		header := recordWire(conv, true, uint16(n), records)
		checkRecord(ht, p.DecodeTaskListResponse, recordWire(header, msg, corr), p.TaskListResponse{ConvID: conv, Success: true, Tasks: rows, ErrorMessage: msg, CorrelationID: corr}, 9)
		// Server errors are valid payloads; Go returns the response AND an error.
		failure, err := p.DecodeTaskListResponse(recordWire(conv, false, uint16(n), records, msg, corr))
		if err == nil || !reflect.DeepEqual(failure, &p.TaskListResponse{ConvID: conv, Tasks: rows, ErrorMessage: msg, CorrelationID: corr}) {
			ht.Fatalf("lost task list failure: %+v, %v", failure, err)
		}
	}, hegel.WithTestCases(100), hegel.WithDatabase(""))
}

func TestRecordAssetAndNoteResponses(t *testing.T) {
	hegel.Test(t, func(ht *hegel.T) {
		conv, corr := recordID(ht), recordCorrelation(ht)
		n := hegel.Draw(ht, hegel.Integers(0, 3))
		full := hegel.Draw(ht, hegel.Booleans())
		rows := make([]p.Asset, 0, n)
		var records []byte
		listLengths, pageLengths := []int{9}, []int{30}
		for i := 0; i < max(1, n); i++ {
			attachments, aw := recordAttachments(ht)
			a := p.Asset{
				AssetType: hegel.Draw(ht, hegel.Integers(p.AssetTypeComment, p.AssetTypeSliceGroup)), AssetID: recordID(ht),
				ParentType: hegel.Draw(ht, hegel.Integers(p.ParentTypeTask, p.ParentTypeAsset)), ParentID: recordID(ht),
				Owner: recordText(ht), CreatedAt: int64(recordID(ht)), UpdatedAt: int64(recordID(ht)),
				ConvID: conv, Preview: recordText(ht), Payload: recordText(ht), Attachments: attachments,
			}
			a.PayloadRawLen = uint32(len(a.Payload))
			h := recordWire(a.AssetType, a.AssetID, a.ParentType, a.ParentID, a.Owner, a.CreatedAt, a.UpdatedAt, conv, a.PayloadEncoding, a.PayloadRawLen, a.Preview)
			w := recordWire(h, a.Payload, aw)
			if i == 0 {
				body := recordWire(w, corr)
				checkRecord(ht, p.DecodeAssetCreated, body, p.AssetCreatedResponse{Asset: a, CorrelationID: corr}, 20)
				checkRecord(ht, p.DecodeAssetUpdated, body, p.AssetUpdatedResponse{Asset: a, CorrelationID: corr}, 20)
				checkRecord(ht, p.DecodeAssetFullResponse, body, p.AssetFullResponse{Asset: a, CorrelationID: corr}, 20)
				checkRecord(ht, p.DecodeAssetDeleted, recordWire(conv, a.AssetID, corr), p.AssetDeletedResponse{ConvID: conv, AssetID: a.AssetID, CorrelationID: corr})
			}
			if !full {
				a.Payload = ""
				w = recordWire(h, aw)
			}
			if i < n {
				// Each asset's owner length is 20 bytes into its record.
				listLengths = append(listLengths, 15+len(records)+20)
				pageLengths = append(pageLengths, 36+len(records)+20)
				rows = append(rows, a)
				records = append(records, w...)
			}
		}
		checkRecord(ht, p.DecodeAssetListResponse, recordWire(conv, full, uint16(n), corr, records), p.AssetListResponse{ConvID: conv, FullContent: full, Assets: rows, CorrelationID: corr}, listLengths...)
		more := hegel.Draw(ht, hegel.Booleans())
		at, id := int64(recordID(ht)), recordID(ht)
		total := hegel.Draw(ht, hegel.Integers(uint32(n), uint32(math.MaxUint32)))
		checkRecord(ht, p.DecodeAssetListPage, recordWire(conv, full, more, at, id, total, uint16(n), corr, records), p.AssetListPageResponse{ConvID: conv, FullContent: full, HasMore: more, NextCursorUpdatedAt: at, NextCursorAssetID: id, TotalCount: total, Assets: rows, CorrelationID: corr}, pageLengths...)
		names := make([]string, n)
		body := recordWire(conv, uint16(n), corr)
		lengths := []int{8}
		for i := range names {
			names[i] = recordText(ht)
			lengths = append(lengths, len(body))
			body = append(body, recordWire(names[i])...)
		}
		checkRecord(ht, p.DecodeNoteProjectList, body, p.NoteProjectListResponse{ConvID: conv, Projects: names, CorrelationID: corr}, lengths...)
		checkRecord(ht, p.DecodeNoteTagList, body, p.NoteTagListResponse{ConvID: conv, Tags: names, CorrelationID: corr}, lengths...)
	}, hegel.WithTestCases(100), hegel.WithDatabase(""))
}

func TestRecordEdgeAndGraphResponses(t *testing.T) {
	hegel.Test(t, func(ht *hegel.T) {
		conv, corr := recordID(ht), recordCorrelation(ht)
		src, dst := recordID(ht), recordID(ht)
		st, dt := p.TargetTypeTask, p.TargetTypeAsset
		n := hegel.Draw(ht, hegel.Integers(0, 4))
		edges := make([]p.Edge, 0, n)
		var records []byte
		// Offsets of nested creator lengths relative to the start of the edge list.
		var creators []int
		for i := 0; i < max(1, n); i++ {
			e := p.Edge{EdgeID: recordID(ht), ConvID: conv, SourceType: st, SourceID: src, TargetType: dt, TargetID: dst, Relation: hegel.Draw(ht, hegel.Integers(p.RelationReferences, p.RelationMemberOf)), CreatedAt: int64(recordID(ht)), CreatedBy: recordText(ht)}
			w := recordWire(e.EdgeID, conv, st, src, dt, dst, e.Relation, e.CreatedAt, e.CreatedBy)
			if i == 0 {
				checkRecord(ht, p.DecodeEdgeCreated, recordWire(w, corr), p.EdgeCreatedResponse{Edge: e, CorrelationID: corr}, 46)
				checkRecord(ht, p.DecodeEdgeDeleted, recordWire(conv, e.EdgeID, corr), p.EdgeDeletedResponse{ConvID: conv, EdgeID: e.EdgeID, CorrelationID: corr})
			}
			if i < n {
				creators = append(creators, len(records)+46)
				records = append(records, w...)
				edges = append(edges, e)
			}
		}
		checkRecord(ht, p.DecodeEdgeListResponse, recordWire(conv, dt, dst, uint16(n), records, corr), p.EdgeListResponse{ConvID: conv, TargetType: dt, TargetID: dst, Edges: edges, CorrelationID: corr}, 18)
		checkRecord(ht, p.DecodeAllEdgeListResponse, recordWire(conv, uint32(n), records, corr), p.AllEdgeListResponse{ConvID: conv, Edges: edges, CorrelationID: corr}, 8)
		more := n > 0 && hegel.Draw(ht, hegel.Booleans())
		next := recordID(ht)
		total := hegel.Draw(ht, hegel.Integers(uint32(n), uint32(math.MaxUint32)))
		page := recordWire(more, next, total, uint16(n), corr, records)
		checkRecord(ht, p.DecodeAllEdgeListPage, recordWire(conv, page), p.AllEdgeListPageResponse{ConvID: conv, HasMore: more, NextEdgeID: next, TotalCount: total, CorrelationID: corr, Edges: edges}, 21)
		checkRecord(ht, p.DecodeEdgeListPage, recordWire(conv, dt, dst, page), p.EdgeListPageResponse{ConvID: conv, TargetType: dt, TargetID: dst, HasMore: more, NextEdgeID: next, TotalCount: total, CorrelationID: corr, Edges: edges}, 31)

		count := hegel.Draw(ht, hegel.Integers(0, 4))
		nodes := make([]p.GraphNode, count)
		path := make([]p.GraphShortestPathNode, count)
		degrees := make([]p.GraphDegreeEntry, count)
		var nodeBytes, pathBytes, degreeBytes []byte
		for i := range nodes {
			typ := hegel.Draw(ht, hegel.SampledFrom([]uint16{st, dt}))
			id := recordID(ht)
			depth := byte(recordID(ht))
			degree := uint16(recordID(ht))
			nodes[i] = p.GraphNode{Type: typ, ID: id, Depth: depth}
			nodeBytes = append(nodeBytes, recordWire(typ, id, depth)...)
			path[i] = p.GraphShortestPathNode{Type: typ, ID: id}
			pathBytes = append(pathBytes, recordWire(typ, id)...)
			degrees[i] = p.GraphDegreeEntry{Type: typ, ID: id, Degree: degree}
			degreeBytes = append(degreeBytes, recordWire(typ, id, degree)...)
		}
		checkRecord(ht, p.DecodeGraphDegreeResult, recordWire(conv, uint16(count), degreeBytes, corr), p.GraphDegreeResult{ConvID: conv, Entries: degrees, CorrelationID: corr}, 8)
		// Each graph envelope carries two counts. Corrupt both counts and every
		// edge creator length so a later malformed edge cannot hide behind a valid first one.
		graphLengths := func(nodeCountAt, edgeCountAt int) []int {
			offsets := []int{nodeCountAt, edgeCountAt}
			for _, off := range creators {
				offsets = append(offsets, edgeCountAt+2+off)
			}
			return offsets
		}
		tail := recordWire(uint16(n), records, corr)
		trunc := hegel.Draw(ht, hegel.Booleans())
		found := count > 0
		length := byte(max(0, count-1))
		checkRecord(ht, p.DecodeGraphQueryResult, recordWire(conv, st, src, trunc, uint16(count), nodeBytes, tail), p.GraphQueryResult{ConvID: conv, StartType: st, StartID: src, Truncated: trunc, Nodes: nodes, Edges: edges, CorrelationID: corr}, graphLengths(19, 21+len(nodeBytes))...)
		checkRecord(ht, p.DecodeGraphShortestPathResult, recordWire(conv, st, src, dt, dst, found, length, uint16(count), pathBytes, tail), p.GraphShortestPathResult{ConvID: conv, FromType: st, FromID: src, ToType: dt, ToID: dst, Found: found, PathLength: length, Nodes: path, Edges: edges, CorrelationID: corr}, graphLengths(30, 32+len(pathBytes))...)
		checkRecord(ht, p.DecodeGraphCommonNeighborsResult, recordWire(conv, st, src, dt, dst, uint16(count), pathBytes, tail), p.GraphCommonNeighborsResult{ConvID: conv, AType: st, AID: src, BType: dt, BID: dst, Nodes: path, Edges: edges, CorrelationID: corr}, graphLengths(28, 30+len(pathBytes))...)
	}, hegel.WithTestCases(100), hegel.WithDatabase(""))
}
