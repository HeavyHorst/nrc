package main

import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import pr "protocol"
import sql "sqlite"
import db "workspace_db"

wire_documents :: proc(t: ^testing.T, dir: string) {
	ID :: "9007199254740993"
	CORRELATION :: u32(0x91ab23cd)
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	out := db.Command_Output {
		limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE,
	}
	defer db.destroy_command_output(&out)
	chronicle := SQLite_Chronicle_Response {
		status  = "ok",
		cursor  = ID,
		more    = true,
		entries = {{generation = ID, summary = "Updated café", source_available = true}},
	}
	if !testing.expect_value(t, sqlite_chronicle_reply(&out, CORRELATION, chronicle, context.allocator), sql.OK) do return
	wire_save(t, dir, out.frames[out.count - 1].payload)
	review := pr.Review_Response {
		status = "ok",
		form_id = ID,
		revision = "17",
		form = {version = 1, title = "Release checks", points = {{id = "4", question = "Ready?", expected = "Yes"}}},
	}
	if !testing.expect_value(t, sqlite_review_reply(&out, CORRELATION, review, context.allocator), sql.OK) do return
	wire_save(t, dir, out.frames[out.count - 1].payload)

	project := pr.Customer_Project_Response {
		status   = "ok",
		projects = {{id = ID, company_id = "42", title = "Cutover", open_count = 3, active_count = 2, done_count = 1}},
	}
	payload, marshal_err := json.marshal(project)
	if !testing.expect(t, marshal_err == nil) do return
	frame := make([]byte, len(payload) + 6)
	if !testing.expect_value(t, pr.writeCustomerProjectResponseFrame(payload, CORRELATION, frame), len(frame)) do return
	wire_save(t, dir, frame)

	// Portal and history build their JSON inside the handlers; use their real query paths.
	tmp, err := os.make_directory_temp("", "nrc-wire-documents-*", context.allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(tmp)
	store, rc := db.open(strings.clone_to_cstring(fmt.aprintf("%s/workspace.db", tmp)), true)
	if !testing.expect_value(t, rc, sql.OK) do return
	defer db.close(&store)
	if !testing.expect_value(t, db.begin(&store), sql.OK) do return
	defer db.rollback(&store)
	rc = sqlite_chronicle_execute(
		&store,
		`INSERT INTO portal_accounts(workspace,id,revision,login,requester,name,company_id,contact_id,password_hash,disabled)
		VALUES(?1,?2,9,?3,?4,?5,?6,?7,zeroblob(60),1)`,
		"wire",
		{u64(9007199254740993), "alice", "acct:alice", "Alice", u64(73), u64(219)},
	)
	if !testing.expect_value(t, rc, sql.OK) do return
	LIST :: `{"op":"list"}`
	body: [len(LIST) + 4]byte
	copy(body[:], LIST)
	endian.put_u32(body[len(LIST):], .Big, CORRELATION)
	request := db.Request {
		workspace            = "wire",
		subject              = "admin",
		portal_account_admin = true,
		body                 = body[:],
	}
	if !testing.expect_value(t, sqlite_execute_portal_account(&store, &request, &out), sql.OK) do return
	wire_save(t, dir, out.frames[out.count - 1].payload)

	event := pr.History_Event {
		actor_id    = "alice",
		actor_name  = "Alice",
		entity_type = "task",
		entity_id   = ID,
		timestamp   = "678",
		action      = "updated",
		fields      = {"title", "priority"},
	}
	if !testing.expect_value(t, db.append_history_event(&store, "wire", event, {1, 9007199254740993}), sql.OK) do return
	history_body: [pr.LIST_HISTORY_REQUEST_SIZE]byte
	endian.put_u64(history_body[:], .Big, u64(pr.WORKSPACE_DATA_ID))
	endian.put_u16(history_body[25:], .Big, 1)
	endian.put_u32(history_body[27:], .Big, CORRELATION)
	request.body = history_body[:]
	if !testing.expect_value(t, sqlite_execute_history(&store, &request, &out), sql.OK) do return
	wire_save(t, dir, out.frames[out.count - 1].payload)
}
