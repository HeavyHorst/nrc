package main

import "byte_pool"
import pr "protocol"

PRESENCE_PARKED_LIMIT :: 1024
PRESENCE_PARKED_BYTES :: 4 * 1024 * 1024
#assert(pr.MAX_SUBSCRIBE_CONVS == 64)

Presence_Cursor :: struct {
	opcode:             pr.Opcode,
	correlation:        u32,
	ids:                [pr.MAX_SUBSCRIBE_CONVS]pr.ConversationID,
	slots:              [pr.MAX_SUBSCRIBE_CONVS]u32,
	count, next:        int,
}
Presence_Input_State :: struct {
	queued:        bool,
	rearm_recv:    bool,
	frame:         []byte,
	cursor:        ^Presence_Cursor,
	request_id:    u64,
	suffix_charge: int,
}
Presence_Parked_State :: struct {
	handles:         [PRESENCE_PARKED_LIMIT]Connection_Handle,
	count, bytes:    int,
	reserved_budget: int,
	turn_parity:     bool,
	waking:          Connection_Handle,
}
PRESENCE_INPUT_MAX_BYTES :: PRESENCE_PARKED_BYTES + size_of(Presence_Parked_State) + MAX_CONNECTIONS_PER_THREAD * size_of(Presence_Input_State)
#assert(PRESENCE_INPUT_MAX_BYTES <= 8 * 1024 * 1024)

presence_ordered_opcode :: proc(op: pr.Opcode) -> bool {
	// Neither SendMessage path joins its sender. SQLite DM authorization
	// refreshes the ACL, not the conversation's subscribers. Start/List/Leave
	// DM do change subscribers, including implicit joins on completion.
	return op == .C_SubscribeConvs || op == .C_SubscribeConvsV2 || op == .C_UnsubscribeConvs || op == .C_ListDMs || op == .C_StartDM || op == .C_LeaveDM
}

presence_queue_input :: proc(c: ^NRC_Connection) -> bool {
	if c.presence_input.queued do return true
	p := &td.presence_parked
	if p.count == len(p.handles) {connection_close(c, false); return false}
	p.handles[p.count] = c.handle
	p.count += 1
	c.presence_input.queued = true
	when NRC_SIMULATION {
		if nrc_sim_runtime != nil do nrc_sim_runtime.world.blocked_input[{td.thread_index, c.handle}] = true
	}
	return true
}
presence_unqueue :: proc(c: ^NRC_Connection) {
	if !c.presence_input.queued do return
	p := &td.presence_parked
	for h, i in p.handles[:p.count] {
		if h != c.handle do continue
		copy(p.handles[i:], p.handles[i + 1:p.count])
		p.count -= 1
		c.presence_input.queued = false
		return
	}
	panic("parked handle missing")
}
presence_admit_suffix :: proc(c: ^NRC_Connection, size: int) -> bool {
	charge := size + size_of(byte_pool.Alloc_Header)
	if charge > PRESENCE_PARKED_BYTES - td.presence_parked.bytes {connection_close(c, false); return false}
	assert(c.presence_input.suffix_charge == 0)
	c.presence_input.suffix_charge = charge
	td.presence_parked.bytes += charge
	return true
}
presence_park_payload :: proc(c: ^NRC_Connection, frame: []byte) {
	s := &c.presence_input
	charge := len(frame) + size_of(byte_pool.Alloc_Header)
	if s.frame != nil || s.cursor != nil || charge > PRESENCE_PARKED_BYTES - td.presence_parked.bytes {
		connection_close(c, false)
		return
	}
	if !presence_queue_input(c) do return
	owned, err := byte_pool.alloc(td.spool, uint(len(frame)))
	if err != .None {connection_close(c, false); return}
	copy(owned, frame)
	s.frame = owned
	td.presence_parked.bytes += charge
	td.deferred_input_bytes += uint(len(owned))
}

presence_finish_cursor :: proc(c: ^NRC_Connection) {
	x := c.presence_input.cursor
	if x == nil do return
	for slot, i in x.slots[:x.count] {
		if slot == 0 do continue
		presence_release(slot)
		// Eviction consumes its candidate set even when it encounters a
		// reservation. Reconsider an abandoned DM on cancellation/close.
		if pr.is_dm_conversation(x.ids[i]) do worker_db_mark_dm(get_connection_workspace(c), x.ids[i])
	}
	free(x)
	c.presence_input.cursor = nil
	td.presence_parked.bytes -= size_of(Presence_Cursor)
}
presence_input_reset :: proc(c: ^NRC_Connection) {
	s := &c.presence_input
	presence_unqueue(c)
	presence_finish_cursor(c)
	if s.frame != nil {
		td.presence_parked.bytes -= len(s.frame) + size_of(byte_pool.Alloc_Header)
		td.deferred_input_bytes -= uint(len(s.frame))
		byte_pool.release(td.spool, s.frame)
	}
	td.presence_parked.bytes -= s.suffix_charge
	when NRC_SIMULATION {
		if nrc_sim_runtime != nil && c.deferred_input == nil do delete_key(&nrc_sim_runtime.world.blocked_input, Sim_Input_Key{td.thread_index, c.handle})
	}
	s^ = {}
}
presence_input_discard :: proc() {
	p := &td.presence_parked
	for p.count > 0 {
		c := connection_get_by_handle(p.handles[p.count - 1])
		assert(c != nil)
		presence_input_reset(c)
		reset_deferred_input(c)
	}
	assert(p.bytes == 0)
}

presence_take_reserved :: proc(c: ^NRC_Connection, id: pr.ConversationID) -> u32 {
	x := c.presence_input.cursor
	if x == nil || x.next >= x.count || x.ids[x.next] != id do return 0
	slot := x.slots[x.next]
	x.slots[x.next] = 0
	return slot
}
// Only a reserved join needs the cold cache entry. Unsubscribes, public
// rooms, stale generations and cursors in another workspace do not pin it.
presence_cursor_needs_dm :: proc(key: Worker_DB_DM_Key) -> bool {
	p := &td.presence_parked
	for h in p.handles[:p.count] {
		c := connection_get_by_handle(h)
		if c == nil || c.state >= .Will_Close || c.workspace != key.workspace do continue
		x := c.presence_input.cursor
		if x == nil do continue
		for i in x.next ..< x.count {
			if x.ids[i] == key.id && x.slots[i] != 0 do return true
		}
	}
	return false
}
// A suspended cursor has promised one room place for each unused leave
// credit. Most rooms are nowhere near capacity and need no waiter scan.
presence_room_has_capacity :: proc(c: ^NRC_Connection, id: pr.ConversationID, used: int) -> bool {
	p := &td.presence_parked
	if used + p.count < MAX_ROOM_USERS do return true
	occupancy := used
	for h in p.handles[:p.count] {
		peer := connection_get_by_handle(h)
		if peer == nil || peer == c || peer.state >= .Will_Close || peer.workspace_id != c.workspace_id do continue
		x := peer.presence_input.cursor
		if x == nil do continue
		for i in x.next ..< x.count {
			if x.ids[i] == id && x.slots[i] != 0 {occupancy += 1; break}
		}
	}
	return occupancy < MAX_ROOM_USERS
}
presence_start_cursor :: proc(c: ^NRC_Connection, op: pr.Opcode, ids: []pr.ConversationID, correlation: u32) {
	if c.presence_input.cursor != nil || len(ids) > pr.MAX_SUBSCRIBE_CONVS || size_of(Presence_Cursor) > PRESENCE_PARKED_BYTES - td.presence_parked.bytes {
		send_error_response(c, op, "presence_capacity", correlation)
		return
	}
	x, err := new(Presence_Cursor)
	if err != .None {send_error_response(c, op, "presence_capacity", correlation); return}
	c.presence_input.cursor = x
	td.presence_parked.bytes += size_of(Presence_Cursor)
	x.opcode, x.correlation = op, correlation
	ws := get_connection_workspace(c)
	for id in ids {
		duplicate := false
		for prev in x.ids[:x.count] do if prev == id {duplicate = true; break}
		if duplicate do continue
		if op == .C_SubscribeConvs && pr.is_dm_conversation(id) && !validate_dm_access(c, id) do continue
		i := x.count
		x.ids[i] = id
		x.count += 1
		if op == .C_UnsubscribeConvs || id == pr.WORKSPACE_DATA_ID do continue
		conv := get_conversation(ws, id)
		if conv != nil && conversation_has_subscriber(conv, c.sock) do continue
		if presence_room_has_capacity(c, id, conv != nil ? subscriber_count(conv) : 0) do x.slots[i] = presence_reserve()
		if x.slots[i] == 0 {
			presence_finish_cursor(c)
			send_error_response(c, op, "presence_capacity", correlation)
			return
		}
	}
	// Reserve a waiter before the first send can close the gate mid-command.
	already_queued := c.presence_input.queued
	if !presence_queue_input(c) {presence_finish_cursor(c); return}
	presence_resume_cursor(c)
	if c.state < .Will_Close && !already_queued && c.presence_input.cursor == nil do presence_input_reset(c)
}
presence_resume_cursor :: proc(c: ^NRC_Connection) {
	x := c.presence_input.cursor
	for x.next < x.count {
		if presence_gate_closed() do return
		id := x.ids[x.next]
		if x.opcode == .C_UnsubscribeConvs {
			unsubscribe_from_conversation(c, id)
		} else {
			subscribe_to_conversation(c, id)
		}
		if c.state >= .Will_Close do return
		if x.opcode != .C_UnsubscribeConvs && !c.rooms[id] {
			// An external DM transition can revoke membership during a yield.
			// Never acknowledge a partial cursor or retain its earlier joins.
			connection_close(c, false)
			return
		}
		x.next += 1
	}
	entries: [pr.MAX_SUBSCRIBE_CONVS]pr.SubscriptionReadyEntry
	ready := 0
	if x.opcode == .C_SubscribeConvsV2 {
		// Membership and watermark must describe the same instant: another
		// device may have left and rejoined a processed DM while we waited.
		store := message_store_for_workspace(&td.message_stores, transmute([]byte)c.workspace_id)
		high: u64
		if store != nil do high, _, _ = message_store_high_water_cutoff(store)
		for id in x.ids[:x.count] {
			if !c.rooms[id] || (pr.is_dm_conversation(id) && !validate_dm_access(c, id)) {
				connection_close(c, false)
				return
			}
			if store != nil {
				entries[ready] = {conv_id = id, high_water_seq = pr.MessageSeq(high)}
				ready += 1
			}
		}
	}
	// Release cursor before sending the terminal reply: a full send queue can
	// synchronously close c and run presence_input_reset during the send.
	opcode := x.opcode
	correlation := x.correlation
	presence_finish_cursor(c)
	#partial switch opcode {
	case .C_SubscribeConvsV2:
		send_subscription_ready(c, {correlation_id = correlation, entries = entries[:ready]})
	case .C_UnsubscribeConvs:
		send_ack_unsubscribe_convs(c, correlation)
	}
}

presence_ready_connection :: proc() -> ^NRC_Connection {
	if presence_gate_closed() do return nil
	p := &td.presence_parked
	for h in p.handles[:p.count] {
		c := connection_get_by_handle(h)
		if c == nil || c.state >= .Will_Close do continue
		if id := c.presence_input.request_id; id != 0 {
			if _, pending := td.database.pending[id]; pending do continue
		}
		return c
	}
	return nil
}
presence_waiters_ready :: proc() -> bool {return presence_ready_connection() != nil}
// Fresh membership-changing commands must yield behind older ready waiters so
// continuous Subscribe/Unsubscribe churn cannot re-close the gate every turn.
presence_fresh_input_must_yield :: #force_inline proc(c: ^NRC_Connection) -> bool {
	if td.presence_parked.waking == c.handle do return false
	ready := presence_ready_connection()
	return ready != nil && ready != c
}
presence_input_wake :: proc() -> bool {
	if input_budget_exhausted() do return false
	c := presence_ready_connection()
	if c == nil || !connection_io_pin(c) do return false
	ctx := connection_io_context_make(c)
	ctx.pinned = true
	defer connection_io_unpin(ctx)
	td.presence_parked.waking = c.handle
	defer td.presence_parked.waking = {}
	if td.input_budget_active do td.input_frames_remaining -= 1
	s := &c.presence_input
	s.request_id = 0
	if s.frame != nil {
		frame := s.frame
		s.frame = nil
		// A borrowed DB authorization snapshot cannot survive a yield: cold DM
		// cache entries may have been evicted or membership revoked meanwhile.
		process_protocol_payload(c, frame)
		td.presence_parked.bytes -= len(frame) + size_of(byte_pool.Alloc_Header)
		td.deferred_input_bytes -= uint(len(frame))
		byte_pool.release(td.spool, frame)
	} else if s.cursor != nil {
		presence_resume_cursor(c)
	}
	if c.state < .Will_Close && s.frame == nil && s.cursor == nil && s.request_id == 0 {
		rearm := s.rearm_recv
		presence_input_reset(c)
		if c.deferred_input != nil && c.deferred_input_offset < len(c.deferred_input) {
			queue_deferred_input(c)
		} else {
			reset_deferred_input(c)
			if rearm do schedule_next_recv(c)
		}
	} else if s.queued && td.presence_parked.count > 1 {
		presence_unqueue(c)
		_ = presence_queue_input(c) // Rotate the unfinished cursor behind its peers.
	}
	return true
}
presence_input_wake_wave :: proc() -> bool {
	if td.presence_parked.reserved_budget > 0 {
		td.input_frames_remaining += td.presence_parked.reserved_budget
		td.presence_parked.reserved_budget = 0
	}
	did_work := false
	visits := min(td.presence_parked.count, INPUT_FRAME_BUDGET)
	for _ in 0 ..< visits {
		if !presence_input_wake() do break
		did_work = true
	}
	return did_work
}
