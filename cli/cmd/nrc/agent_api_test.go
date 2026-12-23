package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"strings"
	"testing"

	"github.com/heavyhorst/nrc/cli/pkg/conn"
	"github.com/heavyhorst/nrc/cli/pkg/output"
	protocol "github.com/heavyhorst/nrc/protocol-go"
)

func TestReminderVisibilityContract(t *testing.T) {
	if flag := reminderCreateCmd.Flags().Lookup("visibility"); flag == nil || flag.DefValue != "personal" {
		t.Fatal("new reminders must default to personal")
	}
	if reminderUpdateCmd.Flags().Lookup("visibility") != nil {
		t.Fatal("existing visibility must be immutable")
	}
	for _, visibility := range []string{"personal", "team"} {
		t.Run(visibility, func(t *testing.T) {
			asset := protocol.Asset{
				AssetType: protocol.AssetTypeReminder,
				AssetID:   42,
				Preview:   buildReminderPreview("Review", 100, visibility),
				Payload:   buildReminderPayload("Review", 100, 0, 3, 7, visibility),
			}
			for _, raw := range []string{asset.Preview, asset.Payload} {
				var data map[string]any
				if err := json.Unmarshal([]byte(raw), &data); err != nil || data["visibility"] != visibility {
					t.Fatalf("preview and payload must carry visibility: %s (%v)", raw, err)
				}
			}
			entry, ok := reminderAssetToEntry(asset, 1)
			if !ok || entry.Visibility != visibility || entry.NoteAssetID != 7 {
				t.Fatalf("bad entry: %+v", entry)
			}
			encoded, err := json.Marshal(entry)
			if err != nil || !strings.Contains(string(encoded), `"visibility":"`+visibility+`"`) {
				t.Fatalf("JSON output lost visibility: %s", encoded)
			}
			human := captureStdout(t, func() { outputReminderTable([]reminderEntry{entry}) })
			if !strings.Contains(human, "VISIBILITY") || !strings.Contains(human, visibility) {
				t.Fatalf("human list lost visibility: %s", human)
			}
			// Updates reconstruct both fields from the fetched entry, not the create default.
			asset.Preview = buildReminderPreview("Edited", entry.Deadline, entry.Visibility)
			asset.Payload = buildReminderPayload("Edited", entry.Deadline, entry.WindowStart, entry.UrgencyDays, entry.NoteAssetID, entry.Visibility)
			updated, ok := reminderAssetToEntry(asset, 1)
			if !ok || updated.Visibility != visibility || updated.Title != "Edited" {
				t.Fatalf("update lost visibility: %+v", updated)
			}
			asset.Payload = ""
			if previewOnly, ok := reminderAssetToEntry(asset, 1); !ok || previewOnly.Visibility != visibility {
				t.Fatalf("preview-only entry lost visibility: %+v", previewOnly)
			}
		})
	}
	legacy := protocol.Asset{AssetType: protocol.AssetTypeReminder, Preview: "Legacy", Payload: `{"title":"Legacy","deadline_at":"100"}`}
	entry, ok := reminderAssetToEntry(legacy, 1)
	if !ok || entry.Visibility != "team" {
		t.Fatalf("legacy reminder must be team: %+v", entry)
	}
}

func TestRoomFlagIsOnlyForChatAndPresence(t *testing.T) {
	for _, name := range []string{"task", "asset", "note", "customer", "contact", "activity", "file", "edge", "graph", "agenda", "reminder", "appointment", "search", "retrieve", "history", "chronicle"} {
		cmd, _, err := rootCmd.Find([]string{name})
		if err != nil || cmd == rootCmd {
			t.Fatalf("missing data command %s: %v", name, err)
		}
		if cmd.Flags().Lookup("room") != nil || cmd.PersistentFlags().Lookup("room") != nil {
			t.Errorf("data command %s advertises a room selector", name)
		}
	}
	if chatCmd.PersistentFlags().Lookup("room") == nil || usersCmd.Flags().Lookup("room") == nil {
		t.Fatal("chat/presence lost their room selectors")
	}
	for _, doc := range []batchDocument{
		{Room: "7", Operations: []batchOperation{{Op: "task.delete", ID: "42"}}},
		{Operations: []batchOperation{{Op: "task.delete", ID: "42", Room: "-9223372036854775799"}}},
	} {
		if err := validateBatch(doc); err == nil {
			t.Fatal("legacy scoped batch could silently publish private data")
		}
	}
}

func TestTaskFiltersCompose(t *testing.T) {
	tasks := []*protocol.Task{{ID: 1, Title: "Fix API", Project: "P", Status: 1, Priority: 3, CreatedBy: "a"}, {ID: 2, Title: "other", Project: "P", Status: 3, Priority: 3, CreatedBy: "a"}}
	got := filterTasks(tasks, taskFilters{Project: "P", Statuses: []string{"todo,done"}, Priority: 3, HasPriority: true, CreatedBy: "a", TitleContains: "api"})
	if len(got) != 1 || got[0].ID != 1 {
		t.Fatalf("got %#v", got)
	}
}

func TestOperationID(t *testing.T) {
	a, err := conn.OperationID(nil)
	b, err2 := conn.OperationID(nil)
	if err != nil || err2 != nil || a == [16]byte{} || b == [16]byte{} || a == b {
		t.Fatalf("expected distinct generated IDs: %x %x, %v %v", a, b, err, err2)
	}
	for _, value := range []string{"", "01", strings.Repeat("0", 32), strings.Repeat("z", 32), strings.Repeat("1", 33)} {
		if _, err := conn.OperationID(&value); err == nil {
			t.Fatalf("accepted %q", value)
		}
	}
	var op batchOperation
	if err := json.Unmarshal([]byte(`{"op":"task.create","title":"x","operation_id":"AB00000000000000000000000000000f"}`), &op); err != nil {
		t.Fatal(err)
	}
	if id, err := op.OperationID.resolve(); err != nil || id != [16]byte{0xab, 15: 15} {
		t.Fatalf("batch operation ID: %x %v", id, err)
	}
	if _, _, err := compileAtomicBatch(batchDocument{Operations: []batchOperation{op}}, nil); err == nil {
		t.Fatal("atomic batch ignored operation_id")
	}
	op.Op, op.ID = "task.delete", "5"
	if err := validateBatchOperation(op); err != nil {
		t.Fatal(err)
	}
}

func TestCommittedTransactionIdentities(t *testing.T) {
	title := "title"
	doc := batchDocument{Operations: []batchOperation{
		{Op: "task.create", Title: &title, Ref: "t"}, {Op: "note.create", Title: &title, Ref: "a"},
		{Op: "edge.create", SourceType: "task", SourceRef: "t", TargetType: "asset", TargetRef: "a", Relation: "references"},
		{Op: "task.update", ID: "91", Title: &title}, {Op: "asset.update", ID: "92", Preview: &title},
		{Op: "task.delete", ID: "93"}, {Op: "asset.delete", ID: "94"}, {Op: "edge.delete", ID: "95"},
	}}
	ops, _, err := compileAtomicBatch(doc, func(string) (int64, error) { return 0, nil })
	if err != nil {
		t.Fatal(err)
	}
	// Task, asset and edge sequences are independent. Deletes return the
	// deleted ID, not zero, and entries are in request order.
	data := []byte{1, 0, 0, 0, 0, 9, 255, 255, 0, 8}
	for i, typ := range []byte{1, 3, 5, 2, 4, 6, 7, 8} {
		data = binary.BigEndian.AppendUint64(append(data, typ, 0), []uint64{1, 1, 1, 91, 92, 93, 94, 95}[i])
	}
	if _, err := decodeTransactionResult(data, 9, ops); err != nil {
		t.Fatal(err)
	}
	for i := range ops {
		for _, offset := range []int{10 + 10*i, 19 + 10*i} {
			bad := bytes.Clone(data)
			if offset%10 == 0 {
				bad[offset] = bad[offset]%8 + 1
			} else {
				bad[offset] ^= 1
			}
			if result, err := decodeTransactionResult(bad, 9, ops); err == nil || result != nil {
				t.Errorf("accepted mismatched transaction entry %d at offset %d", i, offset)
			}
		}
	}
}

func TestAssetCreateAckIdentity(t *testing.T) {
	for _, opcode := range []uint16{protocol.S_AssetCreated, protocol.S_AssetUpdated} {
		body := make([]byte, 61)
		binary.BigEndian.PutUint16(body, protocol.AssetTypeAgenda)
		binary.BigEndian.PutUint64(body[2:], 42)
		binary.BigEndian.PutUint32(body[57:], 9)
		ack := &protocol.Message{Opcode: opcode, Data: body}
		if id, err := assetCreateAckID(ack, protocol.AssetTypeAgenda, 0, 9); err != nil || id != 42 {
			t.Fatalf("valid ack: %d %v", id, err)
		}
		for _, offset := range []int{1, 9, 45, 60} { // type, ID, workspace, correlation
			ack.Data = bytes.Clone(body)
			ack.Data[offset] ^= 42
			if id, err := assetCreateAckID(ack, protocol.AssetTypeAgenda, 0, 9); err == nil || id != 0 {
				t.Errorf("accepted mismatch at %d", offset)
			}
		}
	}
}

func TestBatchValidation(t *testing.T) {
	var d batchDocument
	dec := json.NewDecoder(strings.NewReader(`{"operations":[{"op":"task.create","title":"x"},{"op":"edge.delete","id":4}]}`))
	dec.UseNumber()
	if err := dec.Decode(&d); err != nil {
		t.Fatal(err)
	}
	if err := validateBatch(d); err != nil {
		t.Fatal(err)
	}
	d.Operations[0].Op = "attachment.create"
	if validateBatchOperation(d.Operations[0]) == nil {
		t.Fatal("unsupported operation accepted")
	}
}

func TestBatchPerOperationValidation(t *testing.T) {
	badPriority := 255
	title := "x"
	if validateBatchOperation(batchOperation{Op: "task.create", Title: &title, Priority: &badPriority}) == nil {
		t.Fatal("priority accepted")
	}
	if validateBatchOperation(batchOperation{Op: "task.update", ID: "4", Status: "bogus"}) == nil {
		t.Fatal("status accepted")
	}
	if validateBatchOperation(batchOperation{Op: "task.update", ID: "4", Status: "progress"}) != nil {
		t.Fatal("status alias rejected")
	}
}

func TestBatchUpdateStringSentinels(t *testing.T) {
	empty, value := "", "kept"
	for _, tc := range []struct {
		name string
		in   *string
		want string
	}{{"omitted", nil, ""}, {"clear", &empty, "\x00"}, {"value", &value, "kept"}} {
		if got := batchUpdateString(tc.in); got != tc.want {
			t.Errorf("%s: got %q, want %q", tc.name, got, tc.want)
		}
	}
}

func TestCompileAtomicBatchForwardRefs(t *testing.T) {
	title := "task"
	d := batchDocument{Room: "2", Operations: []batchOperation{
		{Op: "edge.create", SourceType: "task", SourceRef: "later", TargetType: "asset", TargetID: "9", Relation: "references"},
		{Op: "task.create", Ref: "later", Title: &title},
	}}
	ops, _, err := compileAtomicBatch(d, func(string) (int64, error) { return 2, nil })
	if err != nil {
		t.Fatal(err)
	}
	if len(ops) != 2 || ops[0].Body[8] != protocol.TransactionRefCreatedBy || binary.BigEndian.Uint64(ops[0].Body[12:20]) != 1 {
		t.Fatalf("forward ref not compiled: %x", ops[0].Body)
	}
}

func TestCompileAtomicBatchTaskPatchBlockerRefAndClear(t *testing.T) {
	title := "blocker"
	room := func(string) (int64, error) { return 2, nil }
	d := batchDocument{Operations: []batchOperation{
		{Op: "task.update", ID: "9", BlockedByRef: "new-blocker"},
		{Op: "task.create", Ref: "new-blocker", Title: &title},
		{Op: "task.update", ID: "10", BlockedByID: "0"},
	}}
	ops, _, err := compileAtomicBatch(d, room)
	if err != nil {
		t.Fatal(err)
	}
	if len(ops) != 3 || binary.BigEndian.Uint16(ops[0].Body[28:30])&protocol.TransactionTaskPatchBlockedBy == 0 {
		t.Fatalf("blocker patch not compiled: %x", ops[0].Body)
	}
	if ops[0].Body[30] != protocol.TransactionRefCreatedBy || binary.BigEndian.Uint64(ops[0].Body[34:42]) != 1 {
		t.Fatalf("blocker forward ref not compiled: %x", ops[0].Body)
	}
	if ops[2].Body[30] != protocol.TransactionRefExisting || binary.BigEndian.Uint64(ops[2].Body[34:42]) != 0 {
		t.Fatalf("blocker clear not compiled: %x", ops[2].Body)
	}
}

func TestCompileAtomicBatchIfUpdatedAt(t *testing.T) {
	stamp, title, preview := int64(123), "changed", "preview"
	d := batchDocument{Operations: []batchOperation{
		{Op: "task.update", ID: "1", IfUpdatedAt: &stamp, Title: &title},
		{Op: "asset.update", ID: "2", IfUpdatedAt: &stamp, Preview: &preview},
		{Op: "task.delete", ID: "3", IfUpdatedAt: &stamp},
		{Op: "note.delete", ID: "4", IfUpdatedAt: &stamp},
	}}
	ops, _, err := compileAtomicBatch(d, func(string) (int64, error) { return 2, nil })
	if err != nil {
		t.Fatal(err)
	}
	for i, op := range ops {
		if got := int64(binary.BigEndian.Uint64(op.Body[20:28])); got != stamp {
			t.Fatalf("operation %d if_updated_at = %d", i, got)
		}
	}
	for _, op := range []batchOperation{{Op: "task.create", Title: &title, IfUpdatedAt: &stamp}, {Op: "edge.delete", ID: "1", IfUpdatedAt: &stamp}} {
		if err := validateBatchOperation(op); err == nil {
			t.Fatalf("if_updated_at accepted for %s", op.Op)
		}
	}
}

func TestCompileAtomicBatchReferenceErrors(t *testing.T) {
	title := "task"
	room := func(string) (int64, error) { return 2, nil }
	for _, d := range []batchDocument{
		{Operations: []batchOperation{{Op: "task.create", Ref: "x", Title: &title}, {Op: "task.create", Ref: "x", Title: &title}}},
		{Operations: []batchOperation{{Op: "edge.create", SourceType: "task", SourceRef: "missing", TargetType: "task", TargetID: "1", Relation: "references"}}},
		{Operations: []batchOperation{{Op: "note.create", Ref: "asset", Title: &title}, {Op: "edge.create", SourceType: "task", SourceRef: "asset", TargetType: "task", TargetID: "1", Relation: "references"}}},
	} {
		if _, _, err := compileAtomicBatch(d, room); err == nil {
			t.Fatalf("invalid refs accepted: %#v", d)
		}
	}
}

func TestCompileAtomicBatchRejectsUnsupportedNoteFieldsAndAttachments(t *testing.T) {
	title, content := "changed", "body"
	room := func(string) (int64, error) { return 2, nil }
	for _, op := range []batchOperation{
		{Op: "note.update", ID: "1", Title: &title, Content: &content},
		{Op: "note.create", Title: &title, Attachments: json.RawMessage(`[]`)},
	} {
		if _, _, err := compileAtomicBatch(batchDocument{Operations: []batchOperation{op}}, room); err == nil {
			t.Fatalf("unsupported operation accepted: %#v", op)
		}
	}
}

func TestEarlyOutputMode(t *testing.T) {
	for _, tc := range []struct {
		args  []string
		human bool
	}{
		{[]string{"--human"}, true}, {[]string{"--human=true", "--json=true"}, false},
		{[]string{"--human=false"}, false}, {[]string{"--", "--human"}, false},
	} {
		if got, _ := earlyOutputMode(tc.args); got != tc.human {
			t.Fatalf("%v: got %v", tc.args, got)
		}
	}
}

func TestEarlyOutputModePrettyAndBooleanSpellings(t *testing.T) {
	human, pretty := earlyOutputMode([]string{"--human=TRUE", "--pretty=1"})
	if !human || !pretty {
		t.Fatalf("human=%v pretty=%v", human, pretty)
	}
}

func TestChatMessageEventStableFlatJSON(t *testing.T) {
	b, err := json.Marshal(chatMessageEvent{Event: "message", RoomID: 2, Sequence: 3, Username: "u", Timestamp: 4, ContentType: 1, Content: "c"})
	if err != nil {
		t.Fatal(err)
	}
	want := `{"event":"message","room_id":2,"sequence":3,"username":"u","timestamp":4,"content_type":1,"content":"c"}`
	if string(b) != want {
		t.Fatalf("got %s", b)
	}
}

func TestBuildChatSendMessageSelectsProtocolAndReusesClientID(t *testing.T) {
	id, err := parseClientMessageID("00112233-4455-6677-8899-aabbccddeeff")
	if err != nil {
		t.Fatal(err)
	}
	ephemeral, err := buildChatSendMessage(42, "now", protocol.ContentTypePlainText, false, protocol.ClientMessageID{})
	if err != nil || ephemeral.Opcode != protocol.C_SendMessage {
		t.Fatalf("ephemeral message = %#v, err = %v", ephemeral, err)
	}
	retained, err := buildChatSendMessage(42, "remember this", protocol.ContentTypeMarkdown, true, id)
	if err != nil || retained.Opcode != protocol.C_SendMessageV2 {
		t.Fatalf("retained message = %#v, err = %v", retained, err)
	}
	if len(retained.Data) != 31+len("remember this") {
		t.Fatalf("payload length = %d", len(retained.Data))
	}
	if got := binary.BigEndian.Uint64(retained.Data[:8]); got != 42 {
		t.Fatalf("room ID = %d", got)
	}
	if !bytes.Equal(retained.Data[8:24], id[:]) {
		t.Fatalf("client message ID = %x", retained.Data[8:24])
	}
	if got := binary.BigEndian.Uint32(retained.Data[24:28]); got != chatSendCorrelationID {
		t.Fatalf("correlation ID = %d", got)
	}
	if retained.Data[28] != protocol.ContentTypeMarkdown || string(retained.Data[31:]) != "remember this" {
		t.Fatalf("content payload = %x", retained.Data[28:])
	}
	retry, err := buildChatSendMessage(42, "remember this", protocol.ContentTypeMarkdown, true, id)
	if err != nil || !bytes.Equal(retry.Data, retained.Data) {
		t.Fatal("retry did not reuse the exact retained payload")
	}
}

func TestParseClientMessageIDRejectsInvalidAndZero(t *testing.T) {
	for _, value := range []string{"short", strings.Repeat("z", 32), strings.Repeat("0", 32)} {
		if _, err := parseClientMessageID(value); err == nil {
			t.Fatalf("accepted invalid client message ID %q", value)
		}
	}
}

func retainedAckPayload(correlationID uint32, sequence uint64, timestamp int64) []byte {
	data := make([]byte, 20)
	binary.BigEndian.PutUint32(data, correlationID)
	binary.BigEndian.PutUint64(data[4:], sequence)
	binary.BigEndian.PutUint64(data[12:], uint64(timestamp))
	return data
}

func TestValidateRetainedChatAck(t *testing.T) {
	valid := &protocol.Message{Opcode: protocol.S_AckSendMessage, Data: retainedAckPayload(chatSendCorrelationID, 9, 10)}
	ack, err := validateRetainedChatAck(valid)
	if err != nil || ack.AssignedSeq != 9 {
		t.Fatalf("ack = %#v, err = %v", ack, err)
	}
	for name, response := range map[string]*protocol.Message{
		"opcode":        {Opcode: protocol.S_Pong, Data: valid.Data},
		"correlation":   {Opcode: protocol.S_AckSendMessage, Data: retainedAckPayload(2, 9, 10)},
		"zero sequence": {Opcode: protocol.S_AckSendMessage, Data: retainedAckPayload(chatSendCorrelationID, 0, 10)},
		"trailing data": {Opcode: protocol.S_AckSendMessage, Data: append(retainedAckPayload(chatSendCorrelationID, 9, 10), 0)},
	} {
		if _, err := validateRetainedChatAck(response); err == nil {
			t.Fatalf("%s: invalid acknowledgement accepted", name)
		}
	}
}

func TestChatSendRetainedFlagIsExplicitAndDisabledByDefault(t *testing.T) {
	flag := chatSendCmd.Flags().Lookup("retained")
	if flag == nil || flag.DefValue != "false" {
		t.Fatalf("retained flag = %#v", flag)
	}
	if chatSendCmd.Flags().Lookup("client-message-id") == nil {
		t.Fatal("client-message-id flag is missing")
	}
}

func TestRetainedSendUnknownMessageIncludesReusableID(t *testing.T) {
	id := "00112233445566778899aabbccddeeff"
	for _, outcomeErr := range []error{
		fmt.Errorf("connection closed"),
		fmt.Errorf("unexpected retained message correlation ID"),
	} {
		message := retainedSendUnknownMessage(id, outcomeErr)
		if strings.Count(message, id) != 2 || !strings.Contains(message, "--retained --client-message-id "+id) || !strings.Contains(message, "outcome is unknown") {
			t.Fatalf("unsafe retry message: %q", message)
		}
	}
}

func TestRetainedChatSuccessOutputIncludesRetryIdentity(t *testing.T) {
	ack := &protocol.AckSendMessage{ClientReqID: chatSendCorrelationID, AssignedSeq: 9, Timestamp: 10}
	id := "00112233445566778899aabbccddeeff"
	t.Cleanup(func() { _ = output.Configure(false, false, "") })
	if err := output.Configure(true, false, ""); err != nil {
		t.Fatal(err)
	}
	human := captureStdout(t, func() { outputRetainedChatSuccess(ack, id) })
	if !strings.Contains(human, "sequence 9") || !strings.Contains(human, "timestamp 10 Unix ns") || !strings.Contains(human, id) {
		t.Fatalf("incomplete human output: %q", human)
	}
	if err := output.Configure(false, false, ""); err != nil {
		t.Fatal(err)
	}
	machine := captureStdout(t, func() { outputRetainedChatSuccess(ack, id) })
	var result struct {
		ID      uint64         `json:"id"`
		Details map[string]any `json:"details"`
	}
	if err := json.Unmarshal([]byte(machine), &result); err != nil {
		t.Fatal(err)
	}
	if result.ID != 9 || result.Details["client_message_id"] != id || result.Details["retained"] != true || result.Details["sequence"] != float64(9) || result.Details["timestamp"] != float64(10) {
		t.Fatalf("incomplete machine output: %s", machine)
	}
}

func TestRetainedDMWatchRendering(t *testing.T) {
	id, err := conn.ResolveRoomFlag("workspace", "9223372036854775808")
	if err != nil {
		t.Fatal(err)
	}
	msg, err := buildChatSendMessage(id, "hello", protocol.ContentTypePlainText, true, protocol.ClientMessageID{1})
	if err != nil || binary.BigEndian.Uint64(msg.Data[:8]) != 1<<63 {
		t.Fatalf("DM send lost bits: %v", err)
	}
	var page bytes.Buffer
	for _, value := range []any{uint64(1 << 63), uint8(1), uint8(0), uint8(0), uint64(9), uint64(0), uint64(9), uint32(0), uint16(2)} {
		if err := binary.Write(&page, binary.BigEndian, value); err != nil {
			t.Fatal(err)
		}
	}
	for _, sequence := range []uint64{8, 9} {
		for _, value := range []any{uint64(1 << 63), sequence, protocol.ClientMessageID{1}, uint16(3), []byte("Ada"), int64(10), uint8(protocol.ContentTypePlainText), uint16(5), []byte("hello")} {
			if err := binary.Write(&page, binary.BigEndian, value); err != nil {
				t.Fatal(err)
			}
		}
	}
	t.Cleanup(func() { _ = output.Configure(false, false, "") })
	for _, human := range []bool{true, false} {
		if err := output.Configure(human, false, ""); err != nil {
			t.Fatal(err)
		}
		rendered := captureStdout(t, func() { renderChatWatchMessage(&protocol.Message{Opcode: protocol.S_MessagePage, Data: page.Bytes()}) })
		lines := strings.Split(strings.TrimSpace(rendered), "\n")
		if len(lines) != 2 {
			t.Fatalf("missing page messages: %q", rendered)
		}
		for i, line := range lines {
			if human {
				if !strings.Contains(line, "Ada") || !strings.Contains(line, "hello") {
					t.Fatalf("human event: %q", line)
				}
			} else {
				var event chatMessageEvent
				if err := json.Unmarshal([]byte(line), &event); err != nil {
					t.Fatal(err)
				}
				if event.Event != "message" || event.RoomID != id || event.Sequence != int64(8+i) || event.Timestamp != 10 || event.Username != "Ada" || event.Content != "hello" {
					t.Fatalf("event: %+v", event)
				}
			}
		}
		bad := captureStdout(t, func() { renderChatWatchMessage(&protocol.Message{Opcode: protocol.S_MessagePage, Data: []byte{1}}) })
		if !strings.Contains(bad, "message page too short") {
			t.Fatalf("missing decode error: %q", bad)
		}
	}
}

func TestParseTaskFilters(t *testing.T) {
	f, err := parseTaskFilters("p", []string{"progress,in-progress", "done"}, 254, true, "u", "x")
	if err != nil || len(f.Statuses) != 3 || f.Statuses[0] != "in-progress" {
		t.Fatalf("filters=%#v err=%v", f, err)
	}
	if _, err := parseTaskFilters("", []string{"unknown"}, 0, false, "", ""); err == nil {
		t.Fatal("unknown status accepted")
	}
	if _, err := parseTaskFilters("", nil, 255, true, "", ""); err == nil {
		t.Fatal("priority 255 accepted")
	}
}

func TestTaskStatusMask(t *testing.T) {
	if got := taskStatusMask([]string{"backlog", "in-progress", "done"}); got != 0x0d {
		t.Fatalf("taskStatusMask = 0x%02x, want 0x0d", got)
	}
	if got := taskStatusMask([]string{"backlog", "todo", "in-progress", "done", "note"}); got != 0x1f {
		t.Fatalf("all-status mask = 0x%02x, want 0x1f", got)
	}
}

func TestCapabilitiesOmitsHiddenJSONFlag(t *testing.T) {
	data, _ := json.Marshal(capabilities())
	if bytes.Contains(data, []byte(`"name":"json"`)) {
		t.Fatal("hidden compatibility flag exposed")
	}
}

func TestCapabilitiesOutputContract(t *testing.T) {
	c := capabilities()
	contract, ok := c["output_contract"].(map[string]any)
	if !ok || contract["default"] != "json" || contract["chat_watch"] == nil || contract["fields"] == nil {
		t.Fatalf("incomplete output contract: %#v", contract)
	}
}
