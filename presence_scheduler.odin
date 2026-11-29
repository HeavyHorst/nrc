package main

import "byte_pool"
import "core:time"
import pr "protocol"
import ws "websocket"

Presence_Slot :: struct {
	next:   u32, // freelist, membership hash chain, or publication FIFO (disjoint states)
	conv:   ^Conversation_State,
	handle: Connection_Handle,
	ws:     ^Workspace_State,
	room:   pr.ConversationID,
	seq:    u64,
	name:   [pr.MAX_USERNAME_LENGTH]byte,
	length: u8,
	auth:   bool,
	kind:   pr.User_Type,
}
PRESENCE_SLAB :: 256
PRESENCE_CAP :: 65536
PRESENCE_DM_SLAB :: 256
PRESENCE_DM_CAP :: 65536
PRESENCE_DM_BUCKETS :: 16384
PRESENCE_TURN_BUDGET :: 250 * time.Microsecond
// Bounded worker-side DM status slot pre-reserved per admitted (ws, username)
// in ws.user_dms (released in remove_user_dm before freeing dms.username).
// Guarantees O(1) lookup/coalescing, O(1) strict FIFO delivery without
// workspace scans or starvation, zero runtime allocations on status changes,
// and zero extra fields in User_DMs.
Presence_DM_Status_Slot :: struct {
	ws:            ^Workspace_State,
	username:      string,
	timestamp:     u64,
	last_conv_id:  pr.ConversationID,
	fifo_prev:     u32,
	fifo_next:     u32, // Freelist next when unallocated; FIFO next when in_fifo.
	hash_next:     u32,
	online:        bool,
	has_last_conv: bool,
	in_fifo:       bool,
}
Presence_Work :: struct {
	members:                                                      [PRESENCE_CAP]u32,
	slabs:                                                        [PRESENCE_CAP / PRESENCE_SLAB]^[PRESENCE_SLAB]Presence_Slot,
	dm_buckets:                                                   [PRESENCE_DM_BUCKETS]u32,
	dm_slabs:                                                     [PRESENCE_DM_CAP / PRESENCE_DM_SLAB]^[PRESENCE_DM_SLAB]Presence_DM_Status_Slot,
	dm_allocated, dm_free_head, dm_live:                          u32,
	dm_fifo_head, dm_fifo_tail, dm_fifo_count:                    u32,
	deferred_flush_conv:                                          ^Conversation_State,
	allocated, free_head, fifo_head, fifo_tail, live, high_water: u32,
	dm_conflict_closes:                                           u64,
	max_unit, max_slice, max_cleanup:                             time.Duration,
	turn_active_time:                                             time.Duration,
	turn_scope_start:                                             time.Time,
	turn_scope_depth:                                             int,
	retry_at:                                                     time.Time,
	// Used only by deterministic simulation, where virtual time is frozen inside a callback.
	sim_units:                                                    int,
}
PRESENCE_ACCOUNTED_BYTES ::
	size_of(Presence_Slot) * PRESENCE_CAP + size_of(Presence_DM_Status_Slot) * PRESENCE_DM_CAP + size_of(Presence_Work) + PRESENCE_INPUT_MAX_BYTES
#assert(PRESENCE_ACCOUNTED_BYTES < 32 * 1024 * 1024)

presence_begin_turn :: #force_inline proc() {
	assert(td.presence.turn_scope_depth == 0, "presence turn reset inside active presence scope")
	td.presence.turn_active_time = 0
}
presence_work_enter :: #force_inline proc() {
	if td.presence.turn_scope_depth == 0 {
		td.presence.turn_scope_start = nrc_time_now_monotonic()
	}
	td.presence.turn_scope_depth += 1
}
presence_work_exit :: #force_inline proc() {
	assert(td.presence.turn_scope_depth > 0, "presence work depth underflow")
	td.presence.turn_scope_depth -= 1
	if td.presence.turn_scope_depth == 0 {
		td.presence.turn_active_time += time.diff(td.presence.turn_scope_start, nrc_time_now_monotonic())
	}
}
presence_turn_elapsed :: #force_inline proc() -> time.Duration {
	elapsed := td.presence.turn_active_time
	if td.presence.turn_scope_depth > 0 {
		elapsed += time.diff(td.presence.turn_scope_start, nrc_time_now_monotonic())
	}
	return elapsed
}
presence_budget_exhausted :: #force_inline proc() -> bool {
	return presence_turn_elapsed() >= PRESENCE_TURN_BUDGET
}

// Unlike extending every retained room's backing array, this index is bounded
// even when all connections churn through different rooms and leave them empty.
presence_bucket :: proc(conv: ^Conversation_State, h: Connection_Handle) -> ^u32 {
	x := (uintptr(conv) >> 4) ~ uintptr(h.idx) * 0x9e3779b1 ~ uintptr(h.gen)
	return &td.presence.members[(x ~ (x >> 16)) % PRESENCE_CAP]
}
presence_bind :: proc(conv: ^Conversation_State, h: Connection_Handle, id: u32) {
	bucket := presence_bucket(conv, h)
	s := presence_slot(id)
	s.conv, s.handle, s.next = conv, h, bucket^
	bucket^ = id
}
presence_detach :: proc(conv: ^Conversation_State, h: Connection_Handle) -> u32 {
	link := presence_bucket(conv, h)
	for link^ != 0 {
		id := link^
		s := presence_slot(id)
		if s.conv == conv && s.handle == h {link^ = s.next; s.next = 0; return id}
		link = &s.next
	}
	return 0
}

presence_slot :: #force_inline proc(id: u32) -> ^Presence_Slot {
	assert(id > 0 && id <= td.presence.allocated)
	return &td.presence.slabs[(id - 1) / PRESENCE_SLAB][(id - 1) % PRESENCE_SLAB]
}
presence_reserve :: proc() -> u32 {
	p := &td.presence
	if p.free_head == 0 {
		if p.allocated == PRESENCE_CAP do return 0
		slab, err := new([PRESENCE_SLAB]Presence_Slot)
		if err != nil do return 0
		base := p.allocated
		p.slabs[base / PRESENCE_SLAB] = slab
		p.allocated += PRESENCE_SLAB
		for i in 0 ..< PRESENCE_SLAB - 1 do slab[i].next = base + u32(i) + 2
		p.free_head = base + 1
	}
	id := p.free_head
	s := presence_slot(id)
	p.free_head = s.next
	s.next = 0
	p.live += 1
	p.high_water = max(p.high_water, p.live)
	return id
}
presence_release :: proc(id: u32) {
	if id == 0 do return
	s := presence_slot(id)
	s.next = td.presence.free_head
	td.presence.free_head = id
	assert(td.presence.live > 0)
	td.presence.live -= 1
}
presence_pop_fifo_head :: #force_inline proc() -> u32 {
	p := &td.presence
	id := p.fifo_head
	s := presence_slot(id)
	p.fifo_head = s.next
	if p.fifo_head == 0 do p.fifo_tail = 0
	s.next = 0
	return id
}
presence_dm_status_pending :: #force_inline proc() -> bool {
	return td.presence.dm_fifo_head != 0
}

presence_gate_closed :: proc() -> bool {
	return td.presence.fifo_head != 0 || td.presence_batch_count != 0 || presence_dm_status_pending()
}

presence_dm_slot :: #force_inline proc(id: u32) -> ^Presence_DM_Status_Slot {
	return &td.presence.dm_slabs[(id - 1) / PRESENCE_DM_SLAB][(id - 1) % PRESENCE_DM_SLAB]
}

presence_dm_bucket :: proc(ws: ^Workspace_State, username: string) -> u32 {
	h := u64(uintptr(ws)) * 11400714819323198485
	for b in transmute([]byte)username {
		h = (h ~ u64(b)) * 1099511628211
	}
	return u32((h ~ (h >> 32)) & (PRESENCE_DM_BUCKETS - 1))
}

presence_dm_find :: proc(ws: ^Workspace_State, username: string) -> u32 {
	if len(username) == 0 do return 0
	id := td.presence.dm_buckets[presence_dm_bucket(ws, username)]
	for id != 0 {
		s := presence_dm_slot(id)
		if s.ws == ws && s.username == username do return id
		id = s.hash_next
	}
	return 0
}

presence_dm_reserve :: proc() -> u32 {
	p := &td.presence
	if p.dm_free_head != 0 {
		id := p.dm_free_head
		s := presence_dm_slot(id)
		p.dm_free_head = s.fifo_next
		s^ = {}
		p.dm_live += 1
		return id
	}
	if p.dm_allocated >= PRESENCE_DM_CAP do return 0
	slab_idx := p.dm_allocated / PRESENCE_DM_SLAB
	if p.dm_slabs[slab_idx] == nil {
		slab, err := new([PRESENCE_DM_SLAB]Presence_DM_Status_Slot)
		if err != nil do return 0
		p.dm_slabs[slab_idx] = slab
	}
	p.dm_allocated += 1
	p.dm_live += 1
	s := presence_dm_slot(p.dm_allocated)
	s^ = {}
	return p.dm_allocated
}

presence_dm_release_slot :: proc(id: u32) {
	p := &td.presence
	s := presence_dm_slot(id)
	s^ = {
		fifo_next = p.dm_free_head,
	}
	p.dm_free_head = id
	p.dm_live -= 1
}

// Probe and pre-materialize enough DM-status slots so a subsequent multi-user
// worker_db_apply_dm_state cannot partially insert or hit OOM.
presence_dm_probe_slots :: proc(needed: int) -> bool {
	if needed <= 0 do return true
	head: u32
	defer {
		for head != 0 {
			id := head
			head = presence_dm_slot(id).fifo_next
			presence_dm_release_slot(id)
		}
	}
	for _ in 0 ..< needed {
		id := presence_dm_reserve()
		if id == 0 do return false
		presence_dm_slot(id).fifo_next = head
		head = id
	}
	return true
}

presence_dm_fifo_push_tail :: proc(id: u32) {
	p := &td.presence
	s := presence_dm_slot(id)
	assert(!s.in_fifo)
	s.in_fifo = true
	s.fifo_prev = p.dm_fifo_tail
	s.fifo_next = 0
	if p.dm_fifo_tail != 0 {
		presence_dm_slot(p.dm_fifo_tail).fifo_next = id
	} else {
		p.dm_fifo_head = id
	}
	p.dm_fifo_tail = id
	p.dm_fifo_count += 1
}

presence_dm_fifo_unlink :: proc(id: u32) {
	p := &td.presence
	s := presence_dm_slot(id)
	if !s.in_fifo do return
	if s.fifo_prev != 0 {
		presence_dm_slot(s.fifo_prev).fifo_next = s.fifo_next
	} else {
		p.dm_fifo_head = s.fifo_next
	}
	if s.fifo_next != 0 {
		presence_dm_slot(s.fifo_next).fifo_prev = s.fifo_prev
	} else {
		p.dm_fifo_tail = s.fifo_prev
	}
	s.fifo_prev = 0
	s.fifo_next = 0
	s.in_fifo = false
	p.dm_fifo_count -= 1
}

presence_dm_user_admit :: proc(ws: ^Workspace_State, owned_username: string) -> bool {
	if len(owned_username) == 0 || len(owned_username) > pr.MAX_USERNAME_LENGTH do return true
	if presence_dm_find(ws, owned_username) != 0 do return true
	id := presence_dm_reserve()
	if id == 0 do return false
	b := presence_dm_bucket(ws, owned_username)
	s := presence_dm_slot(id)
	s.ws = ws
	s.username = owned_username
	s.hash_next = td.presence.dm_buckets[b]
	td.presence.dm_buckets[b] = id
	return true
}

presence_dm_user_release :: proc(ws: ^Workspace_State, username: string) {
	if len(username) == 0 do return
	b := presence_dm_bucket(ws, username)
	prev := &td.presence.dm_buckets[b]
	for prev^ != 0 {
		id := prev^
		s := presence_dm_slot(id)
		if s.ws == ws && s.username == username {
			prev^ = s.hash_next
			if s.in_fifo do presence_dm_fifo_unlink(id)
			presence_dm_release_slot(id)
			return
		}
		prev = &s.hash_next
	}
}

presence_enqueue_dm_status :: proc(
	ws: ^Workspace_State,
	username: string,
	online: bool,
	timestamp: u64,
	has_last_conv: bool = false,
	last_conv_id: pr.ConversationID = 0,
) {
	id := presence_dm_find(ws, username)
	if id == 0 do return
	s := presence_dm_slot(id)
	// Always coalesce in place (even if already started!), keeping existing
	// FIFO position; round-robin rotation in presence_step_dm_status ensures
	// repeated toggles by one user never starve other queued users.
	s.online = online
	s.timestamp = timestamp
	s.has_last_conv = has_last_conv
	s.last_conv_id = last_conv_id
	if !s.in_fifo {
		presence_dm_fifo_push_tail(id)
	}
}

// Procedure-scoped active presence timing and DM room-boundary yielding.
notify_dm_partners_status :: proc(ws: ^Workspace_State, username: string, online: bool, timestamp: u64) {
	if username not_in ws.user_dms do return
	presence_work_enter()
	defer presence_work_exit()
	// Offline transitions, nested fanouts (e.g. slow-peer close inside a room
	// fanout), existing DM-status backlog, or exhausted turn budget enqueue
	// O(1) with zero heap allocations and no synchronous multi-room fallback.
	if !online || presence_dm_status_pending() || td.presence.turn_scope_depth > 1 || presence_budget_exhausted() {
		presence_enqueue_dm_status(ws, username, online, timestamp)
		return
	}
	has_last := false
	last_id: pr.ConversationID
	rooms_sent := 0
	for {
		conv_id, ok := next_user_dm_id(ws, username, has_last, last_id)
		if !ok do break
		has_last = true
		last_id = conv_id
		sent := send_dm_partner_status_for_conv(ws, conv_id, username, online, timestamp)
		if sent > 0 do rooms_sent += 1
		// If a reentrant transition for this same user already queued a newer
		// status in the FIFO during the send, never overwrite it with this older cursor.
		if slot_id := presence_dm_find(ws, username); slot_id != 0 && presence_dm_slot(slot_id).in_fifo {
			return
		}
		if _, more := next_user_dm_id(ws, username, has_last, last_id); !more do break
		should_yield := presence_budget_exhausted() || presence_dm_status_pending()
		when NRC_SIMULATION {
			if td.presence.sim_units > 0 && rooms_sent >= td.presence.sim_units do should_yield = true
		}
		if should_yield {
			presence_enqueue_dm_status(ws, username, online, timestamp, has_last, last_id)
			return
		}
	}
}

presence_step_dm_status :: proc() -> (sent_room, advanced: bool) {
	p := &td.presence
	id := p.dm_fifo_head
	if id == 0 do return false, false
	s := presence_dm_slot(id)
	name_buf: [pr.MAX_USERNAME_LENGTH]byte
	name_len := copy(name_buf[:], transmute([]byte)s.username)
	username := string(name_buf[:name_len])
	ws_state := s.ws
	conv_id, ok := next_user_dm_id(ws_state, username, s.has_last_conv, s.last_conv_id)
	if !ok {
		presence_dm_fifo_unlink(id)
		return false, true
	}
	online := s.online
	timestamp := s.timestamp
	s.has_last_conv = true
	s.last_conv_id = conv_id
	if _, more := next_user_dm_id(ws_state, username, true, conv_id); !more {
		presence_dm_fifo_unlink(id)
	} else if p.dm_fifo_count > 1 {
		// Rotate behind already-waiting users after each room step so a user
		// with many DMs or repeated status toggles at the head cannot starve peers.
		presence_dm_fifo_unlink(id)
		presence_dm_fifo_push_tail(id)
	}
	sent := send_dm_partner_status_for_conv(ws_state, conv_id, username, online, timestamp)
	return sent > 0, true
}

// The workspace lives until worker teardown. Resolve the room again on publication;
// DM eviction/recreation must never deliver an old leave to the new generation.
presence_close_memberships :: proc(c: ^NRC_Connection) {
	ws_state := get_connection_workspace(c)
	if ws_state == nil do return
	presence_work_enter()
	defer presence_work_exit()
	started := nrc_time_now_monotonic()
	name := get_socket_username(c.workspace_id, c.sock)
	for room in c.rooms {
		conv := get_conversation(ws_state, room)
		if conv == nil do continue
		idx, ok := conv.subscriber_index[c.sock]
		if !ok || conv.subscriber_entries[idx].handle != c.handle do continue
		id := presence_detach(conv, c.handle)
		conversation_remove_subscriber(conv, c.sock, detached = true)
		worker_db_mark_dm(ws_state, room)
		if id == 0 do continue
		if subscriber_count(conv) == 0 || name == "" {presence_release(id); continue}
		s := presence_slot(id)
		s.ws, s.room, s.seq = ws_state, room, u64(generate_message_seq())
		assert(len(name) <= len(s.name))
		s.length = u8(copy(s.name[:], transmute([]byte)name))
		s.auth, s.kind = c.authenticated, c.user_type
		if td.presence.fifo_tail == 0 {td.presence.fifo_head = id} else {presence_slot(td.presence.fifo_tail).next = id}
		td.presence.fifo_tail = id
	}
	td.presence.max_cleanup = max(td.presence.max_cleanup, time.diff(started, nrc_time_now_monotonic()))
}

// Stage the head reserved departure into the per-room batch table without
// triggering a synchronous flush. Returns (false, false, oom, blocking_conv)
// when an existing batch must flush first or buffer allocation failed.
presence_materialize_head :: proc() -> (staged, discarded, oom: bool, blocking_conv: ^Conversation_State) {
	id := td.presence.fifo_head
	if id == 0 do return false, false, false, nil
	s := presence_slot(id)
	conv := get_conversation(s.ws, s.room)
	// During a backlog only logical close may change live membership. Even
	// a replacement allocated at the old address cannot yet have subscribers.
	if conv == nil || conv != s.conv || subscriber_count(conv) == 0 {
		_ = presence_pop_fifo_head()
		presence_release(id)
		return true, true, false, nil
	}
	update := pr.RoomPresenceUpdate {
		conv_id          = s.room,
		sequence         = s.seq,
		event_type       = .UserLeft,
		username         = s.name[:s.length],
		is_authenticated = s.auth,
		user_type        = s.kind,
	}
	protocol_size := pr.getSizeRoomPresenceUpdate(update)
	header_len := get_ws_header_size(protocol_size)
	frame_len := header_len + protocol_size
	assert(frame_len <= PRESENCE_BATCH_BYTES)
	for i in 0 ..< td.presence_batch_count {
		batch := &td.presence_batches[i]
		if batch.conv != conv do continue
		needed := batch.used + frame_len
		if needed > PRESENCE_BATCH_BYTES {
			return false, false, false, conv
		}
		if needed > len(batch.buffer.data) {
			data, err := byte_pool.alloc(td.spool, PRESENCE_BATCH_BYTES)
			if err != .None {
				return false, false, true, conv
			}
			copy(data, batch.buffer.data[:batch.used])
			byte_pool.release(td.spool, batch.buffer.data)
			batch.buffer.data = data
		}
		ws_header := create_binary_header(u64(protocol_size))
		header_data, written_hdr := ws.writeFrameHeader(ws_header)
		assert(written_hdr == header_len)
		copy(batch.buffer.data[batch.used:batch.used + header_len], header_data[:header_len])
		protocol_len := pr.serializeRoomPresenceUpdate(update, batch.buffer.data[batch.used + header_len:needed])
		assert(protocol_len == protocol_size)
		batch.used = needed
		_ = presence_pop_fifo_head()
		presence_release(id)
		return true, false, false, nil
	}
	if td.presence_batch_count == PRESENCE_BATCH_ROOMS {
		return false, false, false, td.presence_batches[0].conv
	}
	frame := create_shared_presence_broadcast_buffer(update)
	if frame == nil {
		return false, false, true, nil
	}
	td.presence_batches[td.presence_batch_count] = {conv, frame, len(frame.data)}
	td.presence_batch_count += 1
	_ = presence_pop_fifo_head()
	presence_release(id)
	return true, false, false, nil
}

presence_run_slice :: proc() -> bool {
	p := &td.presence
	now := nrc_time_now_monotonic()
	if p.retry_at != {} && time.diff(now, p.retry_at) > 0 do return false
	p.retry_at = {}
	presence_work_enter()
	defer presence_work_exit()
	started := nrc_time_now_monotonic()
	units := 0
	staged_total := 0
	dm_empty_steps := 0
	for presence_gate_closed() {
		if presence_budget_exhausted() do break
		when NRC_SIMULATION {if p.sim_units > 0 && units >= p.sim_units do break}
		if p.fifo_head != 0 || td.presence_batch_count != 0 {
			before := nrc_time_now_monotonic()
			blocking: ^Conversation_State
			oom := false
			budget_hit := false
			staged := 0
			discarded := 0
			// When a prior turn deferred a blocking batch after budget expiry
			// (including OOM on the first staging attempt), flush that staged
			// batch first on this fresh turn before retrying materialization.
			if p.deferred_flush_conv != nil && td.presence_batch_count > 0 {
				deferred := p.deferred_flush_conv
				p.deferred_flush_conv = nil
				target := td.presence_batches[0].conv
				for batch in td.presence_batches[:td.presence_batch_count] {
					if batch.conv == deferred {
						target = deferred
						break
					}
				}
				flush_presence_batch(target)
				units += 1
				p.max_unit = max(p.max_unit, time.diff(before, nrc_time_now_monotonic()))
				continue
			}
			p.deferred_flush_conv = nil
			for p.fifo_head != 0 {
				if staged > 0 && staged % 32 == 0 && presence_budget_exhausted() {
					budget_hit = true
					break
				}
				when NRC_SIMULATION {
					if p.sim_units > 0 && discarded >= 32 {
						budget_hit = true
						break
					}
				}
				ok, was_discarded, alloc_failed, block_conv := presence_materialize_head()
				if !ok {
					oom = alloc_failed
					blocking = block_conv
					break
				}
				staged += 1
				staged_total += 1
				if was_discarded do discarded += 1
			}
			if td.presence_batch_count == 0 {
				if oom {
					p.retry_at = time.time_add(nrc_time_now_monotonic(), time.Millisecond)
					break
				}
				if budget_hit || presence_budget_exhausted() do break
				if !presence_dm_status_pending() do break
				continue
			}
			// Always check remaining budget before launching a room fanout,
			// regardless of staged count (including staged == 0 after an OOM
			// on the first materialization attempt). Defer the blocking batch
			// until the next turn after I/O.
			if budget_hit || presence_budget_exhausted() {
				p.deferred_flush_conv = blocking != nil ? blocking : td.presence_batches[0].conv
				break
			}
			target := blocking != nil ? blocking : td.presence_batches[0].conv
			flush_presence_batch(target)
			units += 1
			p.max_unit = max(p.max_unit, time.diff(before, nrc_time_now_monotonic()))
			if oom && !presence_gate_closed() do break
		} else if presence_dm_status_pending() {
			before := nrc_time_now_monotonic()
			sent_room, advanced := presence_step_dm_status()
			if !advanced do break
			staged_total += 1
			if sent_room {
				units += 1
				p.max_unit = max(p.max_unit, time.diff(before, nrc_time_now_monotonic()))
			} else {
				dm_empty_steps += 1
				when NRC_SIMULATION {
					if p.sim_units > 0 && dm_empty_steps >= 32 do break
				}
			}
		} else {
			break
		}
	}
	if units > 0 || staged_total > 0 do p.max_slice = max(p.max_slice, time.diff(started, nrc_time_now_monotonic()))
	return units > 0 || staged_total > 0
}
presence_discard :: proc() {
	presence_input_discard()
	for batch in td.presence_batches[:td.presence_batch_count] do shared_frame_release(batch.buffer)
	td.presence_batch_count = 0
	td.collect_presence_updates = false
	for slab in td.presence.slabs do if slab != nil do free(slab)
	for slab in td.presence.dm_slabs do if slab != nil do free(slab)
	td.presence = {}
}
