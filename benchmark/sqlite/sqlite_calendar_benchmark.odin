package sqlite_bench

import nrc "../.."

import "../../clock"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import pr "../../protocol"
import sql "../../sqlite"
import db "../../workspace_db"

SQLITE_CALENDAR_BENCH_START :: i64(1_800_000_000_000_000_000)
SQLITE_CALENDAR_BENCH_SECOND :: i64(1_000_000_000)
SQLITE_CALENDAR_BENCH_DURATION :: 3600 * SQLITE_CALENDAR_BENCH_SECOND
SQLITE_CALENDAR_BENCH_MATCHES :: 64
SQLITE_CALENDAR_BENCH_PAGE :: 16
SQLITE_CALENDAR_BENCH_CORRELATION :: 74

@(test)
benchmark_sqlite_calendar :: proc(t: ^testing.T) {
	enabled := os.get_env("BENCH_SQLITE_CALENDAR", context.allocator); defer delete(enabled)
	if enabled != "1" do return
	base := os.get_env("BENCH_SQLITE_DIR", context.allocator); defer delete(base)
	for n in ([3]int{1000, 10000, 100000}) {
		dir, err := os.make_directory_temp(base, "nrc-sqlite-calendar-*", context.allocator)
		if !testing.expect(t, err == nil) do return
		defer {os.remove_all(dir); delete(dir)}
		name := fmt.aprintf("%s/shard.sqlite3", dir); defer delete(name)
		path := strings.clone_to_cstring(name); defer delete(path)
		store, rc := db.open(path, create = true)
		if !testing.expect_value(t, rc, sql.OK) do return
		defer db.close(&store)
		for recurring in ([2]bool{false, true}) {
			workspace := recurring ? "recurring" : "one_off"
			distinct_task_names := recurring ? n / 100 : 1
			sqlite_calendar_bench_seed(&store, workspace, n, distinct_task_names, recurring)
			if !sqlite_calendar_bench_people(t, &store, workspace, n, distinct_task_names, recurring) do return
			if !sqlite_calendar_bench_window(t, &store, workspace, n, recurring, false) do return
			if recurring && !sqlite_calendar_bench_window(t, &store, workspace, n, true, true) do return
		}
	}
}

// Both workspaces have N appointments and N unscheduled tasks. Exactly 64
// appointments match the fixed window and person; one in-window decoy belongs
// to another participant and all the other appointments start after the window.
sqlite_calendar_bench_seed :: proc(store: ^db.Store, workspace: string, n, distinct_task_names: int, recurring: bool) {
	assert(db.begin(store) == sql.OK)
	for i in 1 ..= n {
		start := SQLITE_CALENDAR_BENCH_START + 3 * nrc.APPOINTMENT_DAY + i64(i) * SQLITE_CALENDAR_BENCH_SECOND
		if i <= SQLITE_CALENDAR_BENCH_MATCHES {
			// ID 1 spans the left edge. Daily series are anchored the day before
			// the request, so their expected rows require recurrence expansion.
			start = SQLITE_CALENDAR_BENCH_START + i64(i - 2) * SQLITE_CALENDAR_BENCH_SECOND
			if recurring do start -= nrc.APPOINTMENT_DAY
		} else if i == n {
			start = SQLITE_CALENDAR_BENCH_START
		}
		preview_buf: [512]byte
		preview := fmt.bprintf(
			preview_buf[:],
			`{{"version":2,"title":"Meeting","start_at":"%d","end_at":"%d","assignee":"lead","project":"ops","timezone":"UTC","repeat":"%s","weekdays":[],"until":"","participants":["%s"],"conference":"none","exceptions":[]}}`,
			start,
			start + SQLITE_CALENDAR_BENCH_DURATION,
			recurring ? "daily" : "",
			i == n ? "visitor" : "guest",
		)
		asset := pr.Asset {
			asset_id   = u64(i),
			asset_type = .Appointment,
			owner      = transmute([]byte)string("host"),
			preview    = transmute([]byte)preview,
		}
		assert(nrc.sqlite_put_asset(store, workspace, &asset, insert_only = true) == sql.OK)
		name_buf: [16]byte
		// "lead" is in both sources, so the facet must deduplicate the union.
		assignee := i % 2 == 0 ? "lead" : fmt.bprintf(name_buf[:], "person-%04d", ((i - 1) / 2) % distinct_task_names)
		task := pr.Task {
			id       = u64(i),
			status   = .Todo,
			assignee = transmute([]byte)assignee,
		}
		assert(db.put_task(store, workspace, &task) == sql.OK)
	}
	assert(db.commit(store) == sql.OK)
}

sqlite_calendar_bench_people :: proc(t: ^testing.T, store: ^db.Store, workspace: string, n, distinct_task_names: int, growing: bool) -> bool {
	request_buf: [32]byte
	length := pr.serializeListTaskProjectsRequest(0, SQLITE_CALENDAR_BENCH_CORRELATION, request_buf[:], .C_ListCalendarPeople)
	assert(length > 2)
	request := db.Request {
		operation = .Command,
		opcode    = .C_ListCalendarPeople,
		workspace = workspace,
		actor     = "host",
		body      = request_buf[2:length],
	}
	// Expected byte order is guest, host, lead, all numbered people, visitor.
	// The largest fixture has 1004 names, which yields eight 128-name chunks.
	encoded: [8][2048]byte
	frames: [8][]byte
	count := distinct_task_names + 4
	frame_count := (count + 127) / 128
	for frame in 0 ..< frame_count {
		names: [128]string
		name_bufs: [128][16]byte
		first := frame * 128
		for &name, i in names[:min(128, count - first)] {
			index := first + i
			switch index {
			case 0:
				name = "guest"
			case 1:
				name = "host"
			case 2:
				name = "lead"
			case:
				name = index == count - 1 ? "visitor" : fmt.bprintf(name_bufs[i][:], "person-%04d", index - 3)
			}
		}
		size := pr.serializeTaskProjects(
			{projects = names[:min(128, count - first)], has_more = frame + 1 < frame_count, correlation_id = SQLITE_CALENDAR_BENCH_CORRELATION},
			encoded[frame][:],
			.S_CalendarPeople,
		)
		assert(size > 0)
		frames[frame] = encoded[frame][:size]
	}
	return sqlite_calendar_bench_sample(t, store, &request, growing ? "people_growing" : "people_fixed", n, frames[:frame_count])
}

sqlite_calendar_bench_window :: proc(t: ^testing.T, store: ^db.Store, workspace: string, n: int, recurring, deep: bool) -> bool {
	base := SQLITE_CALENDAR_BENCH_START
	kind: u8 = recurring ? 3 : 2
	// ID 1's third occurrence starts exactly on the excluded right edge.
	query := pr.CalendarRequest {
		start          = base,
		end            = base + 2 * nrc.APPOINTMENT_DAY - SQLITE_CALENDAR_BENCH_SECOND,
		limit          = SQLITE_CALENDAR_BENCH_PAGE,
		assignee       = transmute([]byte)string("guest"),
		project        = transmute([]byte)string("ops"),
		correlation_id = SQLITE_CALENDAR_BENCH_CORRELATION,
	}
	first_id := 1
	day := base
	label := recurring ? "recurring_window" : "one_off_window"
	if deep {
		// Skip the whole first in-window cohort and most of the second, then
		// verify the final full page reports no further occurrence.
		label = "recurring_deep_cursor"
		day += nrc.APPOINTMENT_DAY
		first_id = SQLITE_CALENDAR_BENCH_MATCHES - SQLITE_CALENDAR_BENCH_PAGE + 1
		query.has_cursor = true
		query.cursor = {day + i64(first_id - 3) * SQLITE_CALENDAR_BENCH_SECOND, kind, u64(first_id - 1)}
	}
	request_buf: [128]byte
	length := pr.serializeCalendarRequest(query, request_buf[:])
	assert(length > 2)
	request := db.Request {
		operation = .Command,
		opcode    = .C_QueryCalendar,
		workspace = workspace,
		actor     = "host",
		body      = request_buf[2:length],
	}
	rows: [SQLITE_CALENDAR_BENCH_PAGE]pr.CalendarRow
	for &row, i in rows {
		id := first_id + i
		actual := day + i64(id - 2) * SQLITE_CALENDAR_BENCH_SECOND
		row = {
			key             = {max(base, actual), kind, u64(id)},
			title           = transmute([]byte)string("Meeting"),
			assignee        = transmute([]byte)string("lead"),
			project         = transmute([]byte)string("ops"),
			actual_start_at = actual,
			end_at          = actual + SQLITE_CALENDAR_BENCH_DURATION,
			occurrence_at   = recurring ? actual : 0,
		}
	}
	encoded: [2048]byte
	size := pr.serializeCalendarPage(rows[:], !deep, query.correlation_id, encoded[:])
	assert(size > 0)
	return sqlite_calendar_bench_sample(t, store, &request, label, n, {encoded[:size]})
}

sqlite_calendar_bench_sample :: proc(t: ^testing.T, store: ^db.Store, request: ^db.Request, label: string, n: int, expected: [][]byte) -> bool {
	want := u64(len(expected))
	for payload in expected do for b in payload do want = want * 31 + u64(b)
	{
		// Validate every wire frame once before warming/timing the same dispatch.
		output := db.Command_Output {
			limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE + size_of(db.Command_Frame),
		}
		defer db.destroy_command_output(&output)
		if !testing.expectf(t, sqlite_calendar_bench_dispatch(store, request, &output), "%s N=%d dispatch failed", label, n) do return false
		if !testing.expect_value(t, output.count, len(expected)) do return false
		for payload, i in expected {
			if !testing.expectf(t, string(output.frames[i].payload) == string(payload), "%s N=%d unexpected frame %d", label, n, i) do return false
		}
	}
	pilot_rounds := 1
	pilot: i64
	for {
		start := clock.now_monotonic()
		for _ in 0 ..< pilot_rounds do _ = sqlite_calendar_bench_once(store, request)
		pilot = max(i64(time.diff(start, clock.now_monotonic())), 1)
		if pilot >= 50_000_000 do break
		pilot_rounds *= 2
	}
	rounds := max(1, int(600_000_000 * i64(pilot_rounds) / pilot))
	checksum: u64
	start := clock.now_monotonic()
	for _ in 0 ..< rounds do checksum += sqlite_calendar_bench_once(store, request)
	elapsed := i64(time.diff(start, clock.now_monotonic()))
	if !testing.expectf(t, checksum == want * u64(rounds), "%s N=%d changed response", label, n) do return false
	fmt.printf("SQLITE_CALENDAR,%s,%d,warm,WAL_FULL,%d,%d\n", label, n, rounds, elapsed)
	return true
}

sqlite_calendar_bench_dispatch :: proc(store: ^db.Store, request: ^db.Request, output: ^db.Command_Output) -> bool {
	if db.begin(store) != sql.OK do return false
	if nrc.sqlite_execute_task_command(store, request, output) != sql.OK {
		db.rollback(store)
		return false
	}
	return db.commit(store) == sql.OK
}

sqlite_calendar_bench_once :: proc(store: ^db.Store, request: ^db.Request) -> u64 {
	output := db.Command_Output {
		limit = pr.MAX_PROTOCOL_PAYLOAD_SIZE + size_of(db.Command_Frame),
	}
	defer db.destroy_command_output(&output)
	if !sqlite_calendar_bench_dispatch(store, request, &output) do return 0
	checksum := u64(output.count)
	for frame in output.frames[:output.count] do for b in frame.payload do checksum = checksum * 31 + u64(b)
	return checksum
}
