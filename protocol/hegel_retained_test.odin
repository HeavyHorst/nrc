package protocol

import hgl "../hegel"
import "core:encoding/endian"
import "core:testing"

@(test)
test_hegel_retained_wire :: proc(t: ^testing.T) {
	if !hgl.can_run() do return
	result, err := hgl.run(prop_retained_wire, nil, {test_cases = 100})
	testing.expectf(t, err == nil, "retained wire: %v %v", err, result.interesting_test_cases)
}

prop_retained_wire :: proc(tc: ^hgl.Test_Case, _: rawptr) -> hgl.Body_Result {
	conv, e1 := hgl.draw_u64(tc, 1, max(u64))
	seq, e2 := hgl.draw_u64(tc, 8, max(u64) - 8)
	corr, e3 := hgl.draw_u32(tc, 0, max(u32))
	count, e4 := hgl.draw_i64(tc, 0, 4)
	flags, e5 := hgl.draw_u32(tc, 0, 7)
	for err in ([?]hgl.Draw_Error{e1, e2, e3, e4, e5}) {
		if err == .Stop_Test do return hgl.abort()
		if err != nil do return hgl.interesting("draw retained fields")
	}
	buf: [1024]byte
	rows: [4]MessageRecord
	ready: [4]SubscriptionReadyEntry
	ids: [4]ConversationID
	contents: [4][16]byte
	expected_size := 43
	for i in 0 ..< int(count) {
		size, res, ok := hegel_draw_len(tc, 16, "draw retained content length")
		if !ok do return res
		fill_bytes(contents[i][:], u64(corr) + u64(i))
		m := &rows[i]
		m.conv_id = conv
		m.seq = seq + u64(i)
		fill_bytes(m.client_message_id[:], m.seq)
		m.author_username = contents[i][:i + 1]
		m.timestamp = -i64(corr) - i64(i)
		m.content_type = MessageContentType(i % 2)
		m.content = contents[i][:size]
		expected_size += 45 + len(m.author_username) + size
		ids[i] = conv ~ u64(i)
		ready[i] = {ids[i], m.seq, seq - u64(i + 1)}
		send := SendMessageV2Request{conv, m.client_message_id, corr, m.content_type, m.content}
		n := serializeSendMessageV2Request(send, buf[:])
		if n != 33 + size || get_opcode(buf[:n]) != .C_SendMessageV2 do return hgl.interesting("send V2 frame")
		got, err := parseSendMessageV2Request(buf[2:n])
		if err != nil || got.conv_id != conv || got.client_message_id != m.client_message_id || got.correlation_id != corr || got.content_type != m.content_type || !bytes_equal(got.content, m.content) do return hgl.interesting("send V2 fields")
		buf[30] = 2
		_, err = parseSendMessageV2Request(buf[2:n])
		if err == nil do return hgl.interesting("send V2 accepted content type")
	}
	n := serializeSubscribeConvsV2Request({ids[:count], corr}, buf[:])
	if n != 8 + 8 * int(count) || get_opcode(buf[:n]) != .C_SubscribeConvsV2 do return hgl.interesting("subscribe V2 frame")
	sub, err := parseSubscribeConvsV2Request(buf[2:n])
	if err != nil || sub.correlation_id != corr || len(sub.conv_ids) != int(count) do return hgl.interesting("subscribe V2 fields")
	for id, i in sub.conv_ids {if id != ids[i] do return hgl.interesting("subscribe V2 id order")}
	n = serializeSubscriptionReady({corr, ready[:count]}, buf[:])
	if n != 8 + 24 * int(count) || get_opcode(buf[:n]) != .S_SubscriptionReady do return hgl.interesting("ready frame")
	got_ready, ready_err := parseSubscriptionReady(buf[2:n])
	if ready_err != nil || got_ready.correlation_id != corr || len(got_ready.entries) != int(count) do return hgl.interesting("ready header")
	for entry, i in got_ready.entries {if entry != ready[i] do return hgl.interesting("ready entry")}
	for op in ([2]Opcode{.C_ListMessagesBefore, .C_ReplayMessagesAfter}) {
		r := MessageRangeRequest{conv, seq, u16(count + 1), corr}
		n = serializeMessageRangeRequest(op, r, buf[:])
		if n != 24 || get_opcode(buf[:n]) != op do return hgl.interesting("range frame")
		got, e := parseMessageRangeRequest(buf[2:n])
		if e != nil || got != r do return hgl.interesting("range fields")
		endian.put_u16(buf[18:], .Big, 0)
		_, e = parseMessageRangeRequest(buf[2:n])
		if e == nil do return hgl.interesting("range accepted zero limit")
	}
	page := MessagePage{conv, flags & 1 != 0, flags & 2 != 0, flags & 4 != 0, seq + 7, seq - 1, seq, corr, rows[:count]}
	n = serializeMessagePage(page, buf[:])
	if n != expected_size || get_opcode(buf[:n]) != .S_MessagePage do return hgl.interesting("retained page frame")
	got, page_err := parseMessagePage(buf[2:n])
	if page_err != nil || got.conv_id != conv || got.correlation_id != corr || got.high_water_seq != seq + 7 || got.retention_cutoff_seq != seq - 1 || got.continuation_cursor != seq || got.ascending != page.ascending || got.truncated != page.truncated || got.has_more != page.has_more || len(got.messages) != int(count) do return hgl.interesting("retained page header")
	for m, i in got.messages {
		w := rows[i]
		if m.conv_id != w.conv_id || m.seq != w.seq || m.client_message_id != w.client_message_id || m.timestamp != w.timestamp || m.content_type != w.content_type || !bytes_equal(m.author_username, w.author_username) || !bytes_equal(m.content, w.content) do return hgl.interesting("retained page row")
	}
	for size in ([2]int{n - 1, n + 1}) {_, e := parseMessagePage(buf[2:size]); if e == nil do return hgl.interesting("retained page length")}
	return hgl.valid()
}
