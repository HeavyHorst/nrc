package workspace_db

import pr "../protocol"
import sql "../sqlite"
import "core:c"
import "core:os"
import "core:sync"
import "core:testing"

foreign import fault "fault.o"
@(default_calling_convention = "c")
foreign fault {
	fault_install :: proc() -> c.int ---
	fault_arm :: proc(db: ^sql.Database, code: c.int) -> c.int ---
	fault_take :: proc() -> c.int ---
	fault_restart :: proc(path: cstring, sample: ^byte) -> c.int ---
	sqlite3_txn_state :: proc(db: ^sql.Database, schema: cstring) -> c.int ---
	sqlite3_db_cacheflush :: proc(db: ^sql.Database) -> c.int ---
}

failure_mode: int
failure_ready, snapshot_ready, retry_done: bool

failure_wait :: proc(flag: ^bool) {
	deadline := probe_now() + 5_000_000_000
	for !sync.atomic_load(flag) {
		assert(probe_now() < deadline)
		sync.cpu_relax()
	}
}

FAILURE_ROWS :: `SELECT coalesce(sum(CASE
		WHEN workspace=x'77' AND id=x'0000000000000001' THEN 1
		WHEN workspace=x'77' AND id=x'0000000000000002' THEN 2 ELSE 4 END),0) FROM tasks`

failure_rows :: proc(store: ^Store) -> u64 {
	rows, rc := scalar(store, FAILURE_ROWS)
	assert(rc == sql.OK)
	return u64(rows)
}

failure_output :: proc(e: ^Probe_Event, output: ^Command_Output) {
	e.frames = output.count
	if e.frames != 1 do return
	frame := output.frames[0]
	e.scope, e.audience, e.size = frame.scope, int(frame.audience), len(frame.payload)
	if e.size == 2 do e.payload = 256 * int(frame.payload[0]) + int(frame.payload[1])
}

failure_record :: proc(lane: int, event: Probe_Event) {
	e := event
	if e.stop == 0 do e.stop = probe_now()
	append(&probe_logs[lane], e)
}

failure_gate :: proc() {
	sync.atomic_store(&failure_ready, true)
	if failure_mode >= 4 && failure_mode < 8 {
		probe_rendezvous()
	} else {
		failure_wait(&snapshot_ready)
	}
}

// Called only from the disposable store's writer-side sql.exec hook.
failure_boundary :: proc(store: ^Store, query: string, text: cstring) -> c.int {
	id := executor_tx.job
	if id == 1 && (query == "COMMIT" && failure_mode != 3 || query == "ROLLBACK" && failure_mode == 3) {
		failure_gate()
	}
	assert(sql.get_autocommit(store.db) == 0)
	if id == 1 && failure_mode == 9 && query == "COMMIT" do assert(fault_arm(store.db, 1034) == sql.OK)
	if id == 1 && failure_mode == 10 && query == "ROLLBACK" do assert(fault_arm(store.db, 23) == sql.OK)
	e := Probe_Event {
		op    = query == "COMMIT" ? "commit" : "rollback",
		job   = id,
		start = probe_now(),
	}
	e.status = sql.exec(store.db, text, nil, nil, nil)
	e.stop = probe_now()
	e.trial = int(fault_take())
	e.autocommit = sql.get_autocommit(store.db) != 0
	e.counter = failure_rows(store)
	failure_record(0, e)
	return e.status
}

failure_command :: proc(store: ^Store, r: ^Request, output: ^Command_Output) -> c.int {
	id := r.request_id
	if id == 3 {
		stmt, rc := prepare(store, FAILURE_ROWS)
		assert(rc == sql.OK)
		failure_wait(&failure_ready)
		if failure_mode >= 4 && failure_mode < 8 do probe_rendezvous()
		first := probe_now()
		rc = sql.step(stmt)
		stop := probe_now()
		assert(rc == sql.ROW)
		rows := u64(sql.column_int64(stmt, 0))
		assert(sql.finalize(stmt) == sql.OK)
		failure_record(1, {op = "snapshot", job = id, counter = rows, start = first, stop = stop})
		sync.atomic_store(&snapshot_ready, true)
		failure_wait(&retry_done)
		second := probe_now()
		rows = failure_rows(store)
		failure_record(1, {op = "reread", job = id, counter = rows, start = second})
		return sql.OK
	}
	start := probe_now()
	if rc := put_task(store, r.workspace, &pr.Task{id = id, status = .Todo}); rc != sql.OK do return rc
	data, rc := command_frame(output, 2, .Requester, id)
	assert(rc == sql.OK)
	data[0], data[1] = byte(id), byte(id)
	if id == 1 && failure_mode != 1 && failure_mode != 2 && failure_mode != 8 && failure_mode != 9 {
		if status := execute(store, "INSERT INTO fault_child VALUES(1)"); status != sql.OK do return status
	}
	marker, status := scalar(store, "SELECT count(*) FROM sqlite_temp_schema WHERE name='writer_marker'")
	assert(status == sql.OK)
	stage := Probe_Event {
		op         = "stage",
		job        = id,
		start      = start,
		counter    = failure_rows(store),
		found      = marker == 1,
		autocommit = sql.get_autocommit(store.db) != 0,
	}
	failure_output(&stage, output)
	failure_record(0, stage)
	if id == 1 && failure_mode == 8 {
		failure_gate()
		assert(fault_arm(store.db, 778) == sql.OK)
		e := Probe_Event {
			op    = "flush",
			job   = id,
			start = probe_now(),
		}
		e.status = sqlite3_db_cacheflush(store.db)
		e.stop = probe_now()
		e.trial = int(fault_take())
		e.autocommit = sql.get_autocommit(store.db) != 0
		// A failed spill can leave the pager unreadable until rollback.
		e.txn_state = sqlite3_txn_state(store.db, "main")
		failure_output(&e, output)
		failure_record(0, e)
		return e.status
	}
	if id == 1 && (failure_mode == 1 || failure_mode == 2) {
		failure_gate()
		query := failure_mode == 1 ? "INSERT INTO fault_abort VALUES(0)" : "INSERT INTO fault_auto VALUES(1)"
		before := probe_now()
		status := execute(store, query)
		failure_record(
			0,
			{
				op = "reject",
				job = id,
				start = before,
				stop = probe_now(),
				status = status,
				autocommit = sql.get_autocommit(store.db) != 0,
				counter = failure_rows(store),
			},
		)
		return status
	}
	return sql.OK
}

failure_submit :: proc(p: ^Worker_Port, id: u64) {
	assert(submit(p, {ordering_key = id == 3 ? 22 : 11, request_id = id, operation = .Command, opcode = id == 3 ? .C_GetTasks : .C_ListDMs, workspace = "w"}))
}

failure_observe :: proc(store: ^Store, id: u64) {
	start := probe_now()
	rows := failure_rows(store)
	children, rc := scalar(store, "SELECT count(*) FROM fault_child")
	assert(rc == sql.OK)
	failure_record(2, {op = "observe", job = id, start = start, counter = rows, children = int(children), autocommit = sql.get_autocommit(store.db) != 0})
}

@(test)
test_failure_timeboxes :: proc(t: ^testing.T) {
	out := os.get_env_alloc("NRC_EXECUTOR_TRACES", context.allocator)
	defer delete(out)
	probe_batch = true
	assert(fault_install() == sql.OK)
	for mode in 0 ..< 11 {
		probe_logs = {}
		probe_arrivals = 0
		failure_mode = mode
		failure_ready, snapshot_ready, retry_done = false, false, false
		dir, path := test_database_path(t)
		defer test_remove_database(dir, path)
		observer, rc := open(path, true)
		assert(rc == sql.OK)
		defer close(&observer)
		assert(
			execute(
				&observer,
				`CREATE TABLE fault_parent(id INTEGER PRIMARY KEY);
CREATE TABLE fault_child(id INTEGER REFERENCES fault_parent(id) DEFERRABLE INITIALLY DEFERRED);
CREATE TABLE fault_abort(id INTEGER CHECK(id>0));
CREATE TABLE fault_auto(id INTEGER);
CREATE TRIGGER auto_fail BEFORE INSERT ON fault_auto BEGIN SELECT RAISE(ROLLBACK,'fixture'); END;`,
			) ==
			sql.OK,
		)
		paths := [1]cstring{path}
		e, err := start_executor(paths[:], 1, 8, 128 * 1024, 1024, context.allocator, true, failure_command)
		assert(err == .None)
		defer destroy_executor(e)
		p := &e.ports[0]
		failure_submit(p, 1)
		failure_submit(p, 3)
		for id in 1 ..= 3 {
			job := await_completion(p)
			assert(job.request.request_id == u64(id))
			assert(job.charge == size_of(Completion) + size_of(Order_Stream) + len("w") + 1024)
			event := probe_begin("receive", job)
			event.counter = job.order.received
			event.credits = p.in_flight
			if event.frames == 1 {
				frame := job.result.command.frames[0]
				assert(frame.scope == u64(id) && frame.audience == .Requester)
				assert(len(frame.payload) == 2 && frame.payload[0] == byte(id) && frame.payload[1] == byte(id))
			}
			failure_record(2, event)
			if id == 1 {
				failure_wait(&snapshot_ready)
				failure_observe(&observer, 1)
				start := probe_now()
				failure_submit(p, 2)
				failure_record(2, {op = "retry", job = 2, start = start, credits = p.in_flight, sequence = p.orders[11].submitted})
			}
			remaining := p.charged_bytes - job.charge
			writer_remaining := p.writer_charged_bytes - (id == 3 ? 0 : job.charge)
			start := probe_now()
			release_completion(p, job)
			assert(p.charged_bytes == remaining && p.writer_charged_bytes == writer_remaining)
			if id == 1 {
				order, ok := p.orders[11]
				assert(ok && order.outstanding == 1 && order.writes_outstanding == 1 && order.charged_bytes == writer_remaining)
			}
			failure_record(
				2,
				{op = "release", job = u64(id), start = start, credits = p.in_flight, writers = p.writer_in_flight, counter = u64(len(p.orders))},
			)
			if id == 2 {
				failure_observe(&observer, 2)
				sync.atomic_store(&retry_done, true)
			}
		}
		finish_submissions(p)
		join_executor(e)
		if mode >= 8 {
			assert(close(&observer) == sql.OK)
			start := probe_now()
			sample: [2]byte
			status := fault_restart(path, &sample[0])
			failure_record(2, {op = "restart", job = 2, start = start, status = status, counter = u64(sample[0]), children = int(sample[1])})
		}
		failure_record(
			2,
			{
				op = "check",
				job = 3,
				start = probe_now(),
				credits = p.in_flight,
				bytes = p.charged_bytes,
				writer_bytes = p.writer_charged_bytes,
				writers = p.writer_in_flight,
				counter = u64(len(p.orders)),
			},
		)
		probe_flush(t, out, mode)
	}
}
