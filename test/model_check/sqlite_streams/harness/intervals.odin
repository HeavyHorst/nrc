package workspace_db

import pr "../protocol"
import sql "../sqlite"
import "core:c"
import "core:encoding/json"
import "core:os"
import "core:sync"
import "core:sys/linux"
import "core:testing"

Stream_Call :: struct {
	owner, start, stop: i64,
	job, key, sequence: u64,
	more, charged:      bool,
	credits:            int,
	values:             [dynamic]i64,
}

stream_arrivals: int
stream_queries: [2]Stream_Call

stream_now :: proc() -> i64 {
	ts, err := linux.clock_gettime(.MONOTONIC_RAW)
	assert(err == .NONE)
	return i64(ts.time_sec) * 1e9 + i64(ts.time_nsec)
}

// The writer and reader each own one slot until join. Time only the SQLite
// reads and frame construction, never the rendezvous or completion waits.
stream_query :: proc(store: ^Store, r: ^Request, output: ^Command_Output) -> c.int {
	assert(r.request_id == 1 || r.request_id == 2)
	assert(store.read_only == (r.request_id == 2))
	if !store.read_only {
		task := pr.Task {
			id         = 7,
			updated_at = 7,
		}
		assert(put_task(store, r.workspace, &task) == sql.OK)
	}
	e := &stream_queries[r.request_id - 1]
	e^ = {
		owner = i64(linux.gettid()),
		job   = r.request_id,
		key   = r.ordering_key,
	}
	deadline := stream_now() + 5_000_000_000
	sync.atomic_add(&stream_arrivals, 1)
	for sync.atomic_load(&stream_arrivals) < 2 {
		assert(stream_now() < deadline)
		sync.cpu_relax()
	}
	e.start = stream_now()
	for i in 1 ..= 200 {
		task, found, rc := get_task(store, r.workspace, 0, r.scope + u64(i))
		assert(rc == sql.OK && found)
		defer destroy_task(&task)
		// Frame contents come from the stored revision, not the lookup key.
		msg := pr.AssetDeletedMessage {
			asset_id = u64(task.updated_at),
		}
		payload, status := command_frame(output, pr.getSizeAssetDeletedMessage(msg))
		assert(status == sql.OK)
		pr.serializeAssetDeletedMessage(msg, payload)
	}
	e.stop = stream_now()
	return sql.OK
}

stream_release :: proc(p: ^Worker_Port, job: ^Completion) -> Stream_Call {
	assert(job.result.status == sql.OK && !job.result.delivery_failed)
	output := &job.result.command
	e := Stream_Call {
		owner    = i64(linux.gettid()),
		job      = job.request.request_id,
		key      = job.request.ordering_key,
		sequence = job.sequence,
		more     = output.more,
	}
	if job.request.operation == .Get_Task {
		assert(job.result.found && job.result.task.id == 7)
		append(&e.values, job.result.task.updated_at)
	} else {
		assert(output.spool.open && output.reading)
		for frame in output.frames[:output.count] {
			msg, err := pr.parseAssetDeletedMessage(frame.payload)
			assert(err == nil && frame.audience == .Requester)
			append(&e.values, i64(msg.asset_id))
		}
	}
	e.start = stream_now()
	release_completion(p, job)
	e.stop = stream_now()
	e.credits = p.in_flight
	e.charged = p.charged_bytes != 0
	return e
}

@(test)
test_stream_intervals :: proc(t: ^testing.T) {
	dir, path := test_database_path(t)
	defer test_remove_database(dir, path)
	store, rc := open(path, create = true)
	assert(rc == sql.OK && begin(&store) == sql.OK)
	for base in ([2]u64{0, 1000}) {
		for i in 1 ..= 200 {
			id := base + u64(i)
			task := pr.Task {
				id         = id,
				updated_at = id == 7 ? 0 : i64(id),
			}
			assert(put_task(&store, "w", &task) == sql.OK)
		}
	}
	assert(commit(&store) == sql.OK && close(&store) == sql.OK)
	paths := [1]cstring{path}
	stream_arrivals = 0
	e, err := start_executor(paths[:], 1, 3, 64 * 1024, 4096, context.allocator, command_handler = stream_query)
	assert(err == .None)
	defer destroy_executor(e)
	p := &e.ports[0]
	assert(submit(p, {request_id = 1, ordering_key = 71, operation = .Command, workspace = "w", opcode = .C_ApplyTransaction}))
	assert(submit(p, {request_id = 3, ordering_key = 71, operation = .Get_Task, workspace = "w", task_id = 7}))
	assert(submit(p, {request_id = 2, ordering_key = 93, operation = .Command, workspace = "w", opcode = .C_QueryTasks, scope = 1000}))
	finish_submissions(p)
	// Hold A's first chunk until B drains. B must bypass the blocked read,
	// while the read itself must not bypass A's outstanding spool.
	a, b := await_completion(p), await_completion(p)
	if a.request.request_id == 2 do a, b = b, a
	assert(a.request.request_id == 1 && b.request.request_id == 2)
	log: [17]Stream_Call
	defer for event in log do delete(event.values)
	for &event, i in log[2:] {
		job: ^Completion
		if i == 0 {job = b} else if i == 7 {job = a} else {job = await_completion(p)}
		event = stream_release(p, job)
	}
	join_executor(e)
	log[0], log[1] = stream_queries[0], stream_queries[1]
	data, status := json.marshal(log)
	assert(status == nil)
	defer delete(data)
	file := os.get_env_alloc("NRC_STREAM_INTERVALS", context.allocator)
	defer delete(file)
	testing.expect_value(t, os.write_entire_file(file, data), nil)
}
