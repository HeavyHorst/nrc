package pilot_test

import (
	"bytes"
	"encoding/binary"
	"math"
	"strings"
	"testing"

	p "github.com/heavyhorst/nrc/protocol-go"
	"hegel.dev/go/hegel"
)

// The Go encoders return opcode-stripped bodies. Describe the expected Odin
// wire fields in order: strings have u16 byte lengths, slices are raw fields.
func requestWire(ht *hegel.T, fields ...any) []byte {
	var b bytes.Buffer
	for _, f := range fields {
		if s, ok := f.(string); ok {
			b.Write(binary.BigEndian.AppendUint16(nil, uint16(len(s))))
			b.WriteString(s)
		} else if err := binary.Write(&b, binary.BigEndian, f); err != nil {
			ht.Fatal(err)
		}
	}
	return b.Bytes()
}

func requestCheck(ht *hegel.T, name string, got []byte, fields ...any) {
	if want := requestWire(ht, fields...); !bytes.Equal(got, want) {
		ht.Fatalf("%s: got %x, want %x", name, got, want)
	}
}

func requestID(ht *hegel.T) uint64 {
	return hegel.Draw(ht, hegel.Integers(uint64(0), uint64(math.MaxUint64)))
}
func requestCorr(ht *hegel.T) uint32 {
	return hegel.Draw(ht, hegel.Integers(uint32(0), uint32(math.MaxUint32)))
}
func requestText(ht *hegel.T) string { return hegel.Draw(ht, hegel.Text().MaxSize(16)) }

func TestRequestFixedAndGraphBodies(t *testing.T) {
	hegel.Test(t, func(ht *hegel.T) {
		room, id, other, c := int64(requestID(ht)), requestID(ht), requestID(ht), requestCorr(ht)
		status := hegel.Draw(ht, hegel.Integers(byte(0), byte(4)))
		pos := hegel.Draw(ht, hegel.Integers(uint16(0), uint16(65535)))
		src, dst := uint16(2), uint16(1) // Task -> Asset
		relation := hegel.Draw(ht, hegel.Integers(uint16(0), uint16(4)))
		mask := uint16(1) << relation
		dir := hegel.Draw(ht, hegel.Integers(byte(0), byte(2)))
		depth := hegel.Draw(ht, hegel.Integers(byte(1), byte(4)))
		flags := hegel.Draw(ht, hegel.Integers(byte(0), byte(1)))
		requestCheck(ht, "ping", p.EncodePing(room), room)
		requestCheck(ht, "stats", p.EncodeStats(room), room)
		requestCheck(ht, "delete task", p.EncodeTaskDeleteWithCorrelation(room, int64(id), c), room, id, c)
		requestCheck(ht, "move", p.EncodeTaskMoveWithCorrelation(room, int64(id), status, pos, c), room, id, status, byte(0), pos, c)
		requestCheck(ht, "append", p.EncodeTaskMoveAppendWithCorrelation(room, int64(id), status, c), room, id, status, byte(1), uint16(0), c)
		requestCheck(ht, "get tasks", p.EncodeGetTasksWithCorrelation(room, c), room, c)
		requestCheck(ht, "delete asset", p.EncodeDeleteAssetWithCorrelation(room, id, c), room, id, c)
		requestCheck(ht, "get asset", p.EncodeGetAssetWithCorrelation(room, id, c), room, id, c)
		requestCheck(ht, "note projects", p.EncodeListNoteProjectsWithCorrelation(room, c), room, c)
		requestCheck(ht, "note tags", p.EncodeListNoteTagsWithCorrelation(room, c), room, c)
		requestCheck(ht, "create edge", p.EncodeCreateEdgeWithCorrelation(room, src, id, dst, other, relation, c), room, src, id, dst, other, relation, c)
		requestCheck(ht, "delete edge", p.EncodeDeleteEdgeWithCorrelation(room, id, c), room, id, c)
		requestCheck(ht, "list edges", p.EncodeListEdgesWithCorrelation(room, src, id, c), room, src, id, c)
		requestCheck(ht, "all edges", p.EncodeListAllEdgesWithCorrelation(room, c), room, c)
		requestCheck(ht, "list DMs", p.EncodeListDMsWithCorrelation(c), c)
		requestCheck(ht, "leave DM", p.EncodeLeaveDMWithCorrelation(uint64(room), c), room, c)
		requestCheck(ht, "query", p.EncodeGraphQueryWithCorrelation(room, src, id, depth, mask, dir, flags, c), room, src, id, depth, mask, dir, flags, c)
		requestCheck(ht, "path", p.EncodeGraphShortestPathWithCorrelation(room, src, id, dst, other, mask, dir, depth, flags, c), room, src, id, dst, other, mask, dir, depth, flags, c)
		top := hegel.Draw(ht, hegel.Integers(uint16(1), uint16(50)))
		requestCheck(ht, "degree", p.EncodeGraphDegreeWithCorrelation(room, top, src, mask, c), room, top, src, mask, c)
		requestCheck(ht, "common neighbors", p.EncodeGraphCommonNeighborsWithCorrelation(room, src, id, dst, other, mask, dir, c), room, src, id, dst, other, mask, dir, c)
	}, hegel.WithTestCases(100), hegel.WithDatabase(""))
}

func TestRequestMessagesAndBatch(t *testing.T) {
	hegel.Test(t, func(ht *hegel.T) {
		room, c, s := int64(requestID(ht)), requestCorr(ht), requestText(ht)
		kind := hegel.Draw(ht, hegel.Integers(byte(0), byte(1)))
		requestCheck(ht, "send message", p.EncodeSendMessage(room, c, s, kind), room, c, kind, s)
		requestCheck(ht, "authenticate", p.EncodeAuthenticate(s), s)
		requestCheck(ht, "start DM", p.EncodeStartDMWithCorrelation(s, c), s, c)
		rooms := make([]int64, hegel.Draw(ht, hegel.Integers(0, 8)))
		for i := range rooms {
			rooms[i] = int64(requestID(ht))
		}
		requestCheck(ht, "subscribe", p.EncodeSubscribeConvs(rooms...), uint16(len(rooms)), rooms)
		requestCheck(ht, "unsubscribe legacy", p.EncodeUnsubscribeConvs(rooms...), uint16(len(rooms)), rooms)
		requestCheck(ht, "unsubscribe", p.EncodeUnsubscribeConvsWithCorrelation(c, rooms...), uint16(len(rooms)), rooms, c)

		ids := make([]uint64, 64)
		for i := 0; i < len(ids)-1; i++ {
			if i%3 == 2 {
				ids[i] = ids[i-1]
			} else {
				ids[i] = requestID(ht)
				if i%2 == 0 {
					ids[i] |= 1 << 63
				}
			}
		}
		for _, n := range []int{0, hegel.Draw(ht, hegel.Integers(0, 64)), 64} {
			v2, err := p.EncodeSubscribeConvsV2(c, ids[:n]...)
			if err != nil {
				ht.Fatal(err)
			}
			requestCheck(ht, "subscribe V2", v2, uint16(n), ids[:n], c)
			for _, full := range []bool{false, true} {
				got, err := p.EncodeGetRecordsByIDs(ids[:n], full, c)
				if err != nil {
					ht.Fatal(err)
				}
				requestCheck(ht, "batch", got, uint64(0), c, full, uint16(n), ids[:n])
			}
		}
		var mid p.ClientMessageID
		binary.BigEndian.PutUint64(mid[:8], requestID(ht))
		binary.BigEndian.PutUint64(mid[8:], requestID(ht))
		msg, err := p.EncodeSendMessageV2(uint64(room), mid, c, kind, s)
		if err != nil {
			ht.Fatal(err)
		}
		requestCheck(ht, "send V2", msg, room, mid, c, kind, s)
		cursor := requestID(ht)
		limit := hegel.Draw(ht, hegel.Integers(uint16(1), uint16(p.MaxMessagePageCount)))
		for _, encode := range []func(uint64, uint64, uint16, uint32) ([]byte, error){p.EncodeListMessagesBefore, p.EncodeReplayMessagesAfter} {
			got, err := encode(uint64(room), cursor, limit, c)
			if err != nil {
				ht.Fatal(err)
			}
			requestCheck(ht, "message range", got, room, cursor, limit, c)
			for _, invalid := range []uint16{0, p.MaxMessagePageCount + 1} {
				if _, err := encode(uint64(room), cursor, invalid, c); err == nil {
					ht.Fatalf("accepted limit %d", invalid)
				}
			}
		}
		for _, n := range []int{65, hegel.Draw(ht, hegel.Integers(65, 80))} {
			if _, err := p.EncodeGetRecordsByIDs(make([]uint64, n), true, c); err == nil {
				ht.Fatalf("accepted %d IDs", n)
			}
		}
	}, hegel.WithTestCases(100), hegel.WithDatabase(""))
}

func TestRequestAssetListBodies(t *testing.T) {
	hegel.Test(t, func(ht *hegel.T) {
		room, at, id, c := int64(requestID(ht)), int64(requestID(ht)), requestID(ht), requestCorr(ht)
		filter, full := hegel.Draw(ht, hegel.Booleans()), hegel.Draw(ht, hegel.Booleans())
		kind := hegel.Draw(ht, hegel.Integers(uint16(1), uint16(9)))
		limit := hegel.Draw(ht, hegel.Integers(uint16(1), uint16(64)))
		s := requestText(ht)
		requestCheck(ht, "list assets", p.EncodeListAssetsWithCorrelation(room, filter, kind, full, c), room, filter, kind, full, c)
		for _, cursor := range []bool{false, true} {
			var key, pad []byte
			if cursor {
				key = requestWire(ht, at, id)
			} else {
				pad = make([]byte, 8)
			} // Legacy unfiltered no-cursor padding.
			requestCheck(ht, "asset page", p.EncodeListAssetsPagedWithCorrelation(room, kind, full, limit, cursor, at, id, c), room, kind, full, limit, cursor, key, c, pad)
			requestCheck(ht, "active contacts", p.EncodeListActiveContactsPaged(room, limit, cursor, at, id, c), room, uint16(9), false, limit, cursor, key, c, true)
			requestCheck(ht, "project page", p.EncodeListAssetsPagedByProjectWithCorrelation(room, kind, full, limit, cursor, at, id, s, c), room, kind, full, limit, cursor, key, s, c)
			requestCheck(ht, "tag page", p.EncodeListAssetsPagedByTagWithCorrelation(room, kind, full, limit, cursor, at, id, s, c), room, kind, full, limit, cursor, key, s, c)
		}
	}, hegel.WithTestCases(100), hegel.WithDatabase(""))
}

func TestRequestTaskAndAssetWrites(t *testing.T) {
	hegel.Test(t, func(ht *hegel.T) {
		room, id, c := int64(requestID(ht)), requestID(ht), requestCorr(ht)
		title, desc, project, assignee, ref := requestText(ht), requestText(ht), requestText(ht), requestText(ht), requestText(ht)
		due, blocked := int64(requestID(ht)), requestID(ht)
		status := hegel.Draw(ht, hegel.Integers(byte(0), byte(4)))
		priority := hegel.Draw(ht, hegel.Integers(byte(0), byte(3)))
		color := hegel.Draw(ht, hegel.Integers(byte(0), byte(4)))
		atts := make([]p.Attachment, hegel.Draw(ht, hegel.Integers(0, 3)))
		attWire := requestWire(ht, uint16(len(atts)))
		for i := range atts {
			a := p.Attachment{FileId: requestText(ht), Filename: requestText(ht), Size: requestID(ht), MimeType: requestText(ht), UploadedAt: int64(requestID(ht))}
			atts[i] = a
			attWire = append(attWire, requestWire(ht, a.FileId, a.Filename, a.Size, a.MimeType, a.UploadedAt)...)
		}
		requestCheck(ht, "create task", p.EncodeTaskCreateFullWithCorrelation(room, title, desc, int32(priority), project, atts, c), room, title, desc, priority, byte(0), uint16(0), int64(0), attWire, byte(0), c, project)
		for _, preserve := range []bool{false, true} {
			list, wire := atts, attWire
			if preserve {
				list = nil
				wire = []byte{0xff, 0xff}
			}
			got := p.EncodeTaskUpdateFullWithProjectAndCorrelation(room, int64(id), title, desc, status, assignee, priority, color, ref, due, blocked, list, project, c)
			requestCheck(ht, "update task", got, room, id, title, desc, status, assignee, priority, color, ref, due, blocked, wire, c, project)
		}
		encoding := hegel.Draw(ht, hegel.Integers(byte(0), byte(1)))
		raw := uint32(len(desc))
		if encoding == 1 {
			raw = hegel.Draw(ht, hegel.Integers(uint32(0), uint32(65535)))
		}
		tail := requestWire(ht, encoding, raw, title, desc, attWire, c)
		got, err := p.EncodeCreateAssetWithMetadataAttachmentsAndCorrelation(room, 5, 1, id, encoding, raw, title, desc, atts, c)
		if err != nil {
			ht.Fatal(err)
		}
		requestCheck(ht, "create asset", got, room, uint16(5), uint16(1), id, tail)
		got, err = p.EncodeUpdateAssetWithMetadataAttachmentsAndCorrelation(room, id, encoding, raw, title, desc, atts, c)
		if err != nil {
			ht.Fatal(err)
		}
		requestCheck(ht, "update asset", got, room, id, tail)
	}, hegel.WithTestCases(100), hegel.WithDatabase(""))
}

func TestRequestAssetValidation(t *testing.T) {
	hegel.Test(t, func(ht *hegel.T) {
		c, id := requestCorr(ht), requestID(ht)
		// Change one field at a time, so another failing guard cannot hide a missing check.
		check := func(name string, ok bool, enc byte, raw uint32, preview, payload string, atts []p.Attachment) {
			_, create := p.EncodeCreateAssetWithMetadataAttachmentsAndCorrelation(1, 5, 1, id, enc, raw, preview, payload, atts, c)
			_, update := p.EncodeUpdateAssetWithMetadataAttachmentsAndCorrelation(1, id, enc, raw, preview, payload, atts, c)
			if (create == nil) != ok || (update == nil) != ok {
				ht.Fatalf("%s: expected accepted=%t; create=%v update=%v", name, ok, create, update)
			}
		}
		excess := hegel.Draw(ht, hegel.Integers(1, 32))
		check("encoding", false, hegel.Draw(ht, hegel.Integers(byte(2), byte(255))), 0, "", "", nil)
		check("plain length", false, 0, uint32(excess), "", "", nil)
		for _, delta := range []int{0, 1, excess} {
			check("preview length", delta == 0, 0, 0, strings.Repeat("x", 4096+delta), "", nil)
			check("stored length", delta == 0, 1, 65535, "", strings.Repeat("x", 65535+delta), nil)
			check("raw length", delta == 0, 1, uint32(65535+delta), "", "", nil)
			check("attachment count", delta == 0, 0, 0, "", "", make([]p.Attachment, 10+delta))
			check("file ID length", delta == 0, 0, 0, "", "", []p.Attachment{{FileId: strings.Repeat("x", 128+delta)}})
			check("filename length", delta == 0, 0, 0, "", "", []p.Attachment{{Filename: strings.Repeat("x", 255+delta)}})
			check("MIME length", delta == 0, 0, 0, "", "", []p.Attachment{{MimeType: strings.Repeat("x", 100+delta)}})
		}
	}, hegel.WithTestCases(100), hegel.WithDatabase(""))
}
