package workspace_db

import "../spsc"
import sql "../sqlite"
import "core:c"
import "core:os"
import "core:sync"
import "core:testing"

foreign import crash "crash.o"
@(default_calling_convention = "c")
foreign crash {
	crash_init :: proc() -> c.int ---
	crash_event :: proc(point: c.int, value: i64) ---
	crash_commit :: proc(status: c.int, id: i64, autocommit: c.int) ---
	crash_reopen :: proc(rows, history, receipts: i64, retry: c.int) ---
	crash_receive :: proc(id: i64, empty: c.int) ---
}

crash_published: bool

@(test)
test_crash_recovery :: proc(t: ^testing.T) {
	cut := os.get_env_alloc("NRC_CRASH_CUT", context.allocator)
	defer delete(cut)
	assert(len(cut) > 0 && crash_init() == sql.OK)
	path := cstring("workspace.db")
	recovering := cut == "-1" || cut == "-2"
	store, rc := open(path, !recovering)
	assert(rc == sql.OK)
	if recovering {
		rows, status := scalar(&store, "SELECT count(*) FROM tasks")
		assert(status == sql.OK)
		history, hr := scalar(&store, "SELECT count(*) FROM history")
		receipts, rr := scalar(&store, "SELECT count(*) FROM operation_receipts")
		assert(hr == sql.OK && rr == sql.OK)
		crash_reopen(rows, history, receipts, c.int(cut != "-2"))
	}
	assert(close(&store) == sql.OK)
	if cut == "-2" do return
	paths := [1]cstring{path}
	e, err := start_executor(paths[:], 1, 2, 64 * 1024, 4096, context.allocator)
	assert(err == .None)
	defer destroy_executor(e)
	p := &e.ports[0]
	request := Request {
		operation = .Create_Task,
		request_id = recovering ? 95 : 71,
		ordering_key = 11,
		workspace = "w",
		subject = "subject-1",
		task = {title = transmute([]byte)string("crash"), created_by = transmute([]byte)string("alice"), status = .Todo, created_at = 173, updated_at = 173},
	}
	legacy := os.get_env_alloc("NRC_CRASH_LEGACY", context.allocator)
	defer delete(legacy)
	if legacy != "1" do request.operation_id[15] = 71
	if recovering do request.task.created_at, request.task.updated_at = 294, 294
	assert(submit(p, request))
	for !sync.atomic_load(&crash_published) do sync.cpu_relax()
	job := await_completion(p)
	assert(job.request.request_id == request.request_id && job.result.status == sql.OK && job.result.found)
	assert(job.result.task.created_at == (job.result.replayed ? 173 : request.task.created_at))
	// Only one request per process. No publisher can race this consumer scan.
	empty := p.head == nil && p.tail == nil
	for lane in p.lanes do if spsc.can_pop(lane.completions) do empty = false
	crash_receive(i64(job.result.task.id), c.int(empty))
	release_completion(p, job)
	finish_submissions(p)
	join_executor(e)
	assert(p.in_flight == 0 && p.charged_bytes == 0)
}
