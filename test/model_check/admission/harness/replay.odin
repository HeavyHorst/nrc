package workspace_db

import sql "../sqlite"
import "core:c"
import "core:encoding/json"
import "core:mem/virtual"
import "core:os"
import "core:sync"
import "core:testing"

// Attempt-only TLC prefixes leave every accepted job pending. Neither lane
// may publish until the worker has sampled the last submit.
replay_gate: sync.One_Shot_Event

replay_command :: proc(store: ^Store, request: ^Request, output: ^Command_Output) -> c.int {
	sync.one_shot_event_wait(&replay_gate)
	return admission_command(store, request, output)
}

@(test)
test_admission_replay :: proc(t: ^testing.T) {
	Attempt :: struct {
		job:          int,
		key:          u64,
		write, extra: bool,
	}
	plan: struct {
		mode, slots, budget, reserved_bytes: int,
		attempts:                            []Attempt,
		releases:                            []int,
	}
	arena: virtual.Arena
	assert(virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	data, err := os.read_entire_file(#config(NRC_REPLAY_PLAN, "inputs.json"), context.allocator)
	if !testing.expect(t, err == nil) do return
	defer delete(data)
	if !testing.expect(t, json.unmarshal(data, &plan, allocator = virtual.arena_allocator(&arena)) == nil) do return
	keys: [11]u64
	assert(len(plan.attempts) > 0 && len(plan.attempts) <= len(keys))
	scenario := Admission_Case {
		keys = keys[:],
	}
	for step, i in plan.attempts {
		assert(step.job == i + 1)
		keys[i] = step.key
		if step.write do scenario.writes += {step.job}
		if step.extra do scenario.extra += {step.job}
	}
	dir, path := test_database_path(t)
	defer test_remove_database(dir, path)
	store, rc := open(path, true)
	if !testing.expect_value(t, rc, sql.OK) do return
	defer close(&store)
	paths := [1]cstring{path}
	e, start_err := start_executor(
		paths[:],
		1,
		plan.slots,
		plan.budget,
		1024 * 1024 - size_of(Completion) - size_of(Order_Stream) - 1,
		context.allocator,
		command_handler = replay_command,
		read_reserved_requests = plan.mode == 5 ? 1 : 0,
		read_reserved_bytes = plan.reserved_bytes,
	)
	if !testing.expect_value(t, start_err, .None) do return
	defer destroy_executor(e)
	p := &e.ports[0]
	burst := plan.mode == 5 ? 6 : len(plan.attempts)
	for step in plan.attempts[:burst] do admission_attempt(p, scenario, step.job)
	sync.one_shot_event_signal(&replay_gate)
	held: Admission_Held
	if plan.mode == 5 {
		for _ in 0 ..< p.in_flight do admission_receive(p, &held)
		for id in plan.releases do admission_release(p, &held, id)
		admission_attempt(p, scenario, 7)
	}
	finish_submissions(p)
	remaining := p.in_flight
	for job in held do if job != nil do remaining -= 1
	for _ in 0 ..< remaining do admission_receive(p, &held)
	for job, id in held do if job != nil do admission_release(p, &held, id)
	join_executor(e)
	out := os.get_env_alloc("NRC_EXECUTOR_TRACES", context.allocator)
	defer delete(out)
	probe_flush(t, out, plan.mode)
}
