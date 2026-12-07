package sqlite_bench

import nrc "../.."

import "../../clock"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import pr "../../protocol"
import sql "../../sqlite"
import db "../../workspace_db"

SQLITE_REVIEW_BENCH_WORKSPACE :: "review-bench"
SQLITE_REVIEW_BENCH_PORTAL :: "reviewer@example.test"
SQLITE_REVIEW_BENCH_SAMPLE_NS :: 500_000_000
SQLITE_REVIEW_BENCH_FORM :: pr.Review_Form {
	version = 1,
	title   = "PDF review",
	build   = "build-42",
	points  = {{"9", "Does the export match?", "Open the PDF", "PDF", "Export"}},
}

SQLite_Review_Bench_Timing :: struct {
	rounds:  int,
	elapsed: i64,
}

@(test)
benchmark_sqlite_reviews :: proc(t: ^testing.T) {
	enabled := os.get_env("BENCH_SQLITE_REVIEWS", context.allocator); defer delete(enabled)
	if enabled != "1" do return
	base := os.get_env("BENCH_SQLITE_DIR", context.allocator); defer delete(base)
	for n in ([3]int{1000, 10000, 100000}) {
		dir, err := os.make_directory_temp(base, "nrc-sqlite-reviews-*", context.allocator)
		if !testing.expect(t, err == nil) do return
		defer {os.remove_all(dir); delete(dir)}
		name := fmt.aprintf("%s/shard.sqlite3", dir); defer delete(name)
		path := strings.clone_to_cstring(name); defer delete(path)
		store, rc := db.open(path, create = true)
		if !testing.expect_value(t, rc, sql.OK) do return
		defer db.close(&store)
		sqlite_review_bench_seed(&store, n)
		sqlite_review_bench_reads(&store, n)
		sqlite_review_bench_writes(&store, n)
	}
}

// Scale every review table accessed by the cases, plus the account chooser's
// table. The last 101 runs share one form and one portal requester: the staff
// form filter is sparse while both it and the portal list still have two pages.
// Each background run has one participant, one answer and one expired invite.
sqlite_review_bench_seed :: proc(store: ^db.Store, n: int) {
	arena: virtual.Arena
	assert(virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	released := SQLITE_REVIEW_BENCH_FORM
	released.released_at = "1"
	payload, err := json.marshal(released)
	assert(err == nil)
	preview, pe := json.marshal(nrc.Review_Form_Preview{title = released.title, build = released.build, released_at = "1"})
	assert(pe == nil)
	assert(db.begin(store) == sql.OK)
	assert(
		sql.exec(store.db, `CREATE TEMP TABLE review_bench_ids(i INTEGER, form BLOB, run BLOB, participant BLOB, answer BLOB, invite BLOB)`, nil, nil, nil) ==
		sql.OK,
	)
	{
		s: ^sql.Statement
		assert(sql.prepare_v2(store.db, `INSERT INTO review_bench_ids VALUES(?1,?2,?3,?4,?5,?6)`, -1, &s, nil) == sql.OK)
		defer sql.finalize(s)
		for i in 1 ..= n {
			assert(sql.bind_int64(s, 1, i64(i)) == sql.OK)
			for offset in 0 ..< 5 do assert(sql.bind_id(s, auto_cast (offset + 2), u64(offset * n + i)) == sql.OK)
			assert(sql.step(s) == sql.DONE)
			assert(sql.reset(s) == sql.OK)
		}
	}
	statement := fmt.aprintf(
		`
CREATE TEMP TABLE review_bench_rows AS
 SELECT CAST('%s' AS BLOB) AS w, i, form, run, participant, answer, invite,
   CASE WHEN i>%d THEN (SELECT form FROM review_bench_ids WHERE i=%d) ELSE form END AS run_form,
   CASE WHEN i>%d THEN CAST('%s' AS BLOB) ELSE CAST(printf('reviewer%%d@example.test', i) AS BLOB) END AS identity,
   CAST(printf('account%%d', i) AS BLOB) AS login,
   CAST(printf('reviewer%%d@example.test', i) AS BLOB) AS requester
 FROM review_bench_ids;
DROP TABLE temp.review_bench_ids;
INSERT INTO assets
 SELECT w,form,%d,0,zeroblob(8),CAST('alice' AS BLOB),1,1,%d,%d,CAST('%s' AS BLOB),CAST('%s' AS BLOB) FROM review_bench_rows;
INSERT INTO review_runs(workspace,id,form_id,label,kind,previous_run,revision)
 SELECT w,run,run_form,CAST('Customer review' AS BLOB),'customer',zeroblob(8),1 FROM review_bench_rows;
INSERT INTO review_participants
 SELECT w,run,participant,'portal',identity,CAST('Reviewer' AS BLOB),1,zeroblob(8) FROM review_bench_rows;
INSERT INTO review_invites(workspace,run_id,id,token_hash,expires_at,can_close)
 SELECT w,run,invite,CAST(printf('%%032d',i) AS BLOB),1,0 FROM review_bench_rows;
WITH replies AS (
 SELECT w,answer,CAST(char(123)||printf('"id":"%%d","participant_id":"%%d","point_id":"9","result":"yes","comment":"Matches","name":"Reviewer","updated_at":"1"}',%d+i,%d+i) AS BLOB) AS body
 FROM review_bench_rows
)
INSERT INTO assets
 SELECT w,answer,%d,0,zeroblob(8),CAST('alice' AS BLOB),1,1,%d,length(body),x'7b7d',body FROM replies;
INSERT INTO review_answers
 SELECT w,run,participant,x'39',answer FROM review_bench_rows;
INSERT INTO portal_accounts(workspace,id,revision,login,requester,name,company_id,contact_id,password_hash,disabled)
 SELECT w,form,1,login,requester,CAST('Reviewer' AS BLOB),zeroblob(8),zeroblob(8),zeroblob(60),i%%2 FROM review_bench_rows;
DROP TABLE temp.review_bench_rows;
`,
		SQLITE_REVIEW_BENCH_WORKSPACE,
		n - 101,
		n,
		n - 101,
		SQLITE_REVIEW_BENCH_PORTAL,
		int(pr.AssetType.ReviewForm),
		int(pr.PayloadEncoding.Plain),
		len(payload),
		string(preview),
		string(payload),
		3 * n,
		2 * n,
		int(pr.AssetType.ReviewAnswer),
		int(pr.PayloadEncoding.Plain),
	)
	query := strings.clone_to_cstring(statement)
	assert(sql.exec(store.db, query, nil, nil, nil) == sql.OK, "review benchmark seed")
	assert(db.advance_floor(store, u64(5 * n), .Asset) == sql.OK)
	assert(db.commit(store) == sql.OK)
}

// The production dispatcher and one real WAL/FULL commit are all that enter
// the stopwatch. Wire preparation, parsing the result and readback are outside.
// All callers use an arena that outlives the returned DTO.
sqlite_review_bench_call :: proc(store: ^db.Store, q: pr.Review_Request, timing: ^SQLite_Review_Bench_Timing = nil, portal := false) -> pr.Review_Response {
	wire: [pr.MAX_REVIEW_FORM_BYTES + 6]byte
	n := pr.serializeReviewRequest(q, 73, wire[:])
	assert(n > 2, q.op)
	request := db.Request {
		operation     = .Command,
		opcode        = .C_Review,
		workspace     = SQLITE_REVIEW_BENCH_WORKSPACE,
		actor         = "alice",
		subject       = "staff:alice",
		timestamp     = 100,
		review_portal = portal,
		body          = wire[2:n],
	}
	output := db.Command_Output {
		limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE,
	}
	defer db.destroy_command_output(&output)
	measure := timing != nil && timing.elapsed < SQLITE_REVIEW_BENCH_SAMPLE_NS
	start: time.Time
	if measure do start = clock.now_monotonic()
	begin_rc := db.begin(store)
	command_rc := nrc.sqlite_execute_task_command(store, &request, &output) if begin_rc == sql.OK else begin_rc
	commit_rc := db.commit(store) if command_rc == sql.OK else command_rc
	if measure {
		timing.elapsed += i64(time.diff(start, clock.now_monotonic()))
		timing.rounds += 1
	}
	if commit_rc != sql.OK {
		why := fmt.aprintf("review %s: SQLite %d (%s)", q.op, commit_rc, sql.errmsg(store.db))
		db.rollback(store)
		assert(false, why)
	}
	assert(output.count >= 1, q.op)
	frame := output.frames[0].payload
	assert(len(frame) >= 6 && pr.get_opcode(frame) == .S_Review, q.op)
	correlation, _ := endian.get_u32(frame[2:], .Big)
	assert(correlation == 73, q.op)
	r: pr.Review_Response
	assert(json.unmarshal(frame[6:], &r) == nil, q.op)
	return r
}

sqlite_review_bench_ok :: proc(store: ^db.Store, q: pr.Review_Request, timing: ^SQLite_Review_Bench_Timing = nil, portal := false) -> pr.Review_Response {
	r := sqlite_review_bench_call(store, q, timing, portal)
	assert(r.status == "ok", fmt.aprintf("review %s: %s", q.op, r.status))
	return r
}

sqlite_review_bench_reads :: proc(store: ^db.Store, n: int) {
	arena, sample: virtual.Arena
	assert(virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	assert(virtual.arena_init_growing(&sample) == nil)
	defer virtual.arena_destroy(&sample)
	context.allocator = virtual.arena_allocator(&arena)
	form_id := fmt.aprintf("%d", n)
	run_id := fmt.aprintf("%d", 2 * n)
	// Add 51 live invitations to the fixed hot run. The older background invite
	// is expired and lies beyond the two measured full 25-item pages.
	invite: pr.Review_Response
	for _ in 0 ..< 51 {
		invite = sqlite_review_bench_ok(store, {op = "invite", run_id = run_id, expires_at = "1000"})
	}
	for label in ([?]string{"get", "run_get_staff", "run_get_portal", "run_list_staff_first", "run_list_staff_next", "run_list_form_first", "run_list_form_next", "run_list_portal_first", "run_list_portal_next", "participant_accounts_first", "participant_accounts_next", "invite_list_first", "invite_list_next", "invitation_info"}) {
		q := pr.Review_Request {
			form_id = form_id,
			run_id  = run_id,
		}
		portal := false
		first, count, stride := 0, 50, 1
		switch label {
		case "get":
			q.op = "get"
		case "run_get_staff", "run_get_portal":
			q.op = "run_get"; portal = label == "run_get_portal"
		case "run_list_staff_first", "run_list_staff_next":
			q.op = "run_list"; q.form_id = ""; first = n + 1
			if label == "run_list_staff_next" do first += count
		case "run_list_form_first", "run_list_form_next", "run_list_portal_first", "run_list_portal_next":
			q.op = "run_list"; first = 2 * n - 100
			portal = label == "run_list_portal_first" || label == "run_list_portal_next"
			if portal do q.form_id = ""
			if label == "run_list_form_next" || label == "run_list_portal_next" do first += count
		case "participant_accounts_first", "participant_accounts_next":
			q.op = "participant_accounts"; count = pr.PORTAL_ACCOUNT_PAGE_SIZE; first = 2; stride = 2
			if label == "participant_accounts_next" do first += count * stride
		case "invite_list_first", "invite_list_next":
			q.op = "invite_list"; first = 5 * n + 51; count = 25; stride = -1
			if label == "invite_list_next" do first -= count
		case "invitation_info":
			q.op = "invitation_info"; q.run_id = ""; portal = true
		}
		if label == "invitation_info" {
			q.source = "guest"; q.token = invite.token
		} else if portal {
			q.source = "portal"; q.identity = SQLITE_REVIEW_BENCH_PORTAL
		}
		if strings.has_suffix(label, "_next") do q.cursor = fmt.aprintf("%d", first - stride)
		timing: SQLite_Review_Bench_Timing
		for warmup := true; timing.elapsed < SQLITE_REVIEW_BENCH_SAMPLE_NS; warmup = false {
			virtual.arena_free_all(&sample)
			context.allocator = virtual.arena_allocator(&sample)
			r := sqlite_review_bench_ok(store, q, nil if warmup else &timing, portal)
			switch q.op {
			case "get":
				assert(
					r.form_id == form_id &&
					r.revision == "1" &&
					r.form.released_at == "1" &&
					r.form.title == SQLITE_REVIEW_BENCH_FORM.title &&
					len(r.form.points) == 1 &&
					r.form.points[0].id == "9",
				)
			case "run_get":
				assert(r.run.id == run_id && r.run.form_id == form_id && r.run.label == "Customer review" && r.run.answered_points == 1)
				assert(len(r.run.participants) == 1 && r.run.participants[0].identity == ("" if portal else SQLITE_REVIEW_BENCH_PORTAL))
				assert(
					len(r.run.answers) == 1 &&
					r.run.answers[0].result == "yes" &&
					r.run.answers[0].point_id == "9" &&
					r.run.answers[0].participant_id == r.run.participants[0].id,
				)
			case "run_list":
				assert(r.has_more && len(r.runs) == count && r.cursor == r.runs[count - 1].id, label)
				for row, i in r.runs {
					assert(row.id == fmt.aprintf("%d", first + i) && row.answered_points == 1 && row.title == SQLITE_REVIEW_BENCH_FORM.title, label)
					if q.form_id != "" || portal do assert(row.form_id == form_id, label)
				}
			case "participant_accounts":
				assert(r.has_more && len(r.accounts) == count && r.cursor == fmt.aprintf("%d", first + (count - 1) * stride), label)
				for row, i in r.accounts do assert(row.login == fmt.aprintf("account%d", first + i * stride) && row.requester == fmt.aprintf("reviewer%d@example.test", first + i * stride), label)
			case "invite_list":
				assert(r.has_more && len(r.invites) == count && r.cursor == r.invites[count - 1].id, label)
				for row, i in r.invites do assert(row.id == fmt.aprintf("%d", first - i) && row.expires_at == "1000" && !row.expired && row.revoked_at == "", label)
			case "invitation_info":
				assert(r.form.title == SQLITE_REVIEW_BENCH_FORM.title && r.form_id == "" && r.run.id == "" && len(r.form.points) == 0, label)
			}
		}
		fmt.printf("SQLITE_REVIEWS,%s,%d,warm,WAL_FULL,%d,%d\n", label, n, timing.rounds, timing.elapsed)
	}
}

SQLite_Review_Bench_Write :: enum {
	create,
	update,
	copy,
	release,
	unrelease,
	archive,
	restore,
	delete_draft,
	run_create,
	participant_add,
	answer_insert,
	answer_replace,
	invite,
	guest_join,
	close,
	revoke,
}

sqlite_review_bench_writes :: proc(store: ^db.Store, n: int) {
	arena: virtual.Arena
	assert(virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	timings: [SQLite_Review_Bench_Write]SQLite_Review_Bench_Timing
	// The untimed first cycle warms up both the write and readback paths. Stop
	// recording each operation independently once it reaches the sample budget.
	for warmup := true;; warmup = false {
		virtual.arena_free_all(&arena)
		sqlite_review_bench_write_cycle(store, nil if warmup else &timings)
		complete := true
		for timing in timings do complete = complete && timing.elapsed >= SQLITE_REVIEW_BENCH_SAMPLE_NS
		if complete do break
	}
	for timing, op in timings do fmt.printf("SQLITE_REVIEWS,%v,%d,warm,WAL_FULL,%d,%d\n", op, n, timing.rounds, timing.elapsed)
}

sqlite_review_bench_write_cycle :: proc(store: ^db.Store, timings: ^[SQLite_Review_Bench_Write]SQLite_Review_Bench_Timing) {
	measure :: proc(timings: ^[SQLite_Review_Bench_Write]SQLite_Review_Bench_Timing, op: SQLite_Review_Bench_Write) -> ^SQLite_Review_Bench_Timing {
		return nil if timings == nil else &timings[op]
	}
	read_form :: proc(store: ^db.Store, expected: pr.Review_Response) {
		r := sqlite_review_bench_ok(store, {op = "get", form_id = expected.form_id})
		assert(r.form_id == expected.form_id && r.revision == expected.revision && r.form.title == expected.form.title && r.form.build == expected.form.build)
		assert(
			r.form.released_at == expected.form.released_at &&
			r.form.archived == expected.form.archived &&
			len(r.form.points) == 1 &&
			r.form.points[0].id == "9",
		)
	}
	get_run :: proc(store: ^db.Store, expected: pr.Review_Response) -> pr.Review_Run {
		r := sqlite_review_bench_ok(store, {op = "run_get", run_id = expected.run.id})
		assert(r.run.id == expected.run.id && r.run.revision == expected.run.revision && r.run.form_id == expected.run.form_id)
		return r.run
	}

	form := SQLITE_REVIEW_BENCH_FORM
	f := sqlite_review_bench_ok(store, {op = "create", form = form}, measure(timings, .create))
	assert(f.form_id != "" && f.form.title == form.title && f.form.build == form.build && f.form.released_at == "" && !f.form.archived)
	read_form(store, f)
	form.build = "build-43"
	updated := sqlite_review_bench_ok(store, {op = "update", form_id = f.form_id, if_revision = f.revision, form = form}, measure(timings, .update))
	assert(updated.form_id == f.form_id && updated.revision != f.revision && updated.form.build == form.build)
	read_form(store, updated)
	released := sqlite_review_bench_ok(store, {op = "release", form_id = f.form_id, if_revision = updated.revision}, measure(timings, .release))
	assert(released.revision != updated.revision && released.form.released_at == released.revision && !released.form.archived)
	read_form(store, released)
	draft := sqlite_review_bench_ok(store, {op = "unrelease", form_id = f.form_id, if_revision = released.revision}, measure(timings, .unrelease))
	assert(draft.revision != released.revision && draft.form.released_at == "")
	read_form(store, draft)
	released = sqlite_review_bench_ok(store, {op = "release", form_id = f.form_id, if_revision = draft.revision})
	copy := sqlite_review_bench_ok(store, {op = "copy", form_id = f.form_id}, measure(timings, .copy))
	assert(copy.form_id != f.form_id && copy.form.released_at == "" && copy.form.build == form.build)
	read_form(store, copy)
	deleted := sqlite_review_bench_ok(store, {op = "delete_draft", form_id = copy.form_id, if_revision = copy.revision}, measure(timings, .delete_draft))
	assert(deleted.form_id == copy.form_id && sqlite_review_bench_call(store, {op = "get", form_id = copy.form_id}).status == "not_found")
	archived := sqlite_review_bench_ok(store, {op = "archive", form_id = f.form_id, if_revision = released.revision}, measure(timings, .archive))
	assert(archived.revision != released.revision && archived.form.archived && archived.form.released_at == released.form.released_at)
	read_form(store, archived)
	restored := sqlite_review_bench_ok(store, {op = "restore", form_id = f.form_id, if_revision = archived.revision}, measure(timings, .restore))
	assert(restored.revision != archived.revision && !restored.form.archived && restored.form.released_at == released.form.released_at)
	read_form(store, restored)

	created := sqlite_review_bench_ok(
		store,
		{op = "run_create", form_id = f.form_id, if_released_at = restored.form.released_at, kind = "customer", label = "Customer review"},
		measure(timings, .run_create),
	)
	run_id := created.run.id
	stored := get_run(store, created)
	assert(
		run_id != "" &&
		stored.form_id == f.form_id &&
		stored.label == "Customer review" &&
		stored.kind == "customer" &&
		stored.decision == "" &&
		len(stored.participants) == 0,
	)
	added := sqlite_review_bench_ok(
		store,
		{op = "participant_add", run_id = run_id, source = "portal", identity = SQLITE_REVIEW_BENCH_PORTAL, name = "Reviewer", can_close = true},
		measure(timings, .participant_add),
	)
	stored = get_run(store, added)
	assert(
		len(stored.participants) == 1 &&
		stored.participants[0].id == added.participant_id &&
		stored.participants[0].identity == SQLITE_REVIEW_BENCH_PORTAL &&
		stored.participants[0].can_close,
	)
	answer := pr.Review_Request {
		op       = "answer",
		run_id   = run_id,
		source   = "portal",
		identity = SQLITE_REVIEW_BENCH_PORTAL,
		point_id = "9",
		result   = "yes",
		comment  = "Matches",
	}
	answered := sqlite_review_bench_ok(store, answer, measure(timings, .answer_insert), portal = true)
	stored = get_run(store, answered)
	assert(
		stored.answered_points == 1 &&
		len(stored.answers) == 1 &&
		stored.answers[0].participant_id == added.participant_id &&
		stored.answers[0].point_id == "9" &&
		stored.answers[0].result == "yes" &&
		stored.answers[0].comment == answer.comment,
	)
	answer_id := stored.answers[0].id
	answer.result = "no"; answer.comment = "Mismatch on second pass"
	answered = sqlite_review_bench_ok(store, answer, measure(timings, .answer_replace), portal = true)
	stored = get_run(store, answered)
	assert(
		stored.answered_points == 1 &&
		len(stored.answers) == 1 &&
		stored.answers[0].id == answer_id &&
		stored.answers[0].result == "no" &&
		stored.answers[0].comment == answer.comment,
	)
	invited := sqlite_review_bench_ok(store, {op = "invite", run_id = run_id, expires_at = "1000"}, measure(timings, .invite))
	info := pr.Review_Request {
		op     = "invitation_info",
		source = "guest",
		token  = invited.token,
	}
	assert(len(invited.token) == 64 && invited.invite_id != "" && sqlite_review_bench_ok(store, info, portal = true).form.title == form.title)
	joined := sqlite_review_bench_ok(
		store,
		{op = "guest_join", source = "guest", token = invited.token, guest_id = "0123456789abcdef0123456789abcdef", name = "Guest"},
		measure(timings, .guest_join),
		portal = true,
	)
	stored = get_run(store, joined)
	assert(
		len(stored.participants) == 2 &&
		stored.participants[1].id == joined.participant_id &&
		stored.participants[1].source == "guest" &&
		stored.participants[1].name == "Guest",
	)
	closed := sqlite_review_bench_ok(
		store,
		{
			op = "close",
			run_id = run_id,
			if_revision = joined.run.revision,
			source = "portal",
			identity = SQLITE_REVIEW_BENCH_PORTAL,
			decision = "conditional",
			comment = "Check export",
		},
		measure(timings, .close),
		portal = true,
	)
	stored = get_run(store, closed)
	assert(
		stored.decision == "conditional" &&
		stored.comment == "Check export" &&
		stored.closed_source == "portal" &&
		stored.closed_by == added.participant_id &&
		len(stored.answers) == 1 &&
		stored.answers[0].id == answer_id,
	)
	sqlite_review_bench_ok(store, {op = "revoke", run_id = run_id, invite_id = invited.invite_id}, measure(timings, .revoke))
	listed := sqlite_review_bench_ok(store, {op = "invite_list", run_id = run_id})
	assert(len(listed.invites) == 1 && listed.invites[0].id == invited.invite_id && listed.invites[0].revoked_at == "100")
	assert(sqlite_review_bench_call(store, info, portal = true).status == "forbidden")

	// All writes committed before readback. Remove just this cycle's rows in
	// FK order, without rewinding durable ID floors or growing the fixture.
	form_key, _ := pr.chronicle_decimal(f.form_id)
	run_key, _ := pr.chronicle_decimal(run_id)
	assert(db.begin(store) == sql.OK)
	for query in ([?]cstring{"DELETE FROM review_answers WHERE workspace=?1 AND run_id=?2", "DELETE FROM review_participants WHERE workspace=?1 AND run_id=?2", "DELETE FROM review_invites WHERE workspace=?1 AND run_id=?2", "DELETE FROM review_runs WHERE workspace=?1 AND id=?2"}) {
		assert(nrc.sqlite_chronicle_execute(store, query, SQLITE_REVIEW_BENCH_WORKSPACE, {run_key}) == sql.OK)
	}
	// Cycle allocations are the only asset IDs at or above its form ID.
	assert(nrc.sqlite_chronicle_execute(store, "DELETE FROM assets WHERE workspace=?1 AND id>=?2", SQLITE_REVIEW_BENCH_WORKSPACE, {form_key}) == sql.OK)
	assert(nrc.sqlite_chronicle_execute(store, "DELETE FROM history WHERE workspace=?1", SQLITE_REVIEW_BENCH_WORKSPACE, {}) == sql.OK)
	assert(db.commit(store) == sql.OK)
}
