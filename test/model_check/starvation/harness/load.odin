package main

import "core:sys/linux"
import "core:testing"
import "nbio"
import db "workspace_db"

LOAD_TURNS :: 16
load_flags: [LOAD_TURNS * WORKER_CALLBACK_BUDGET]bool

load_submit :: proc() {
	budget_replacement(budget_count + 1, "submit")
}

load_after_pre :: proc() {
	loop_boundary("pre")
	if loop_round > LOAD_TURNS do return
	if loop_round == 1 do budget_open()
	submit := loop_round > 1 && (budget_mode == 1 || loop_round % 2 == 1)
	if submit && !db.probe_contended do load_submit()
	end := loop_round * WORKER_CALLBACK_BUDGET
	loop_backlog(load_flags[end - WORKER_CALLBACK_BUDGET:end])
	if submit && db.probe_contended do load_submit()
	if loop_round == 1 do loop_receive(true)
}

load_before_tick :: proc() -> i64 {
	id := int(td.database.next_request)
	if id <= budget_count || !db.budget_tick_job(id) do return 0
	db.executor_tx.trial = (id - 65) / 2
	db.probe_rendezvous()
	loop_dispatch_job = id
	return db.probe_now()
}

load_after_tick :: proc(start: i64) {
	stop: i64
	if start != 0 {
		stop = db.probe_now()
		budget_wait(1)
	}
	loop_tick_event(load_flags[:(loop_round - 1) * WORKER_CALLBACK_BUDGET], start, stop)
}

load_drive :: proc() {
	loop_sent, loop_received = 0, 0
	db.budget_dispatch = 0
	load_flags = {}
	worker_fast_tick_budget = 0
	assert(linux.socketpair(.UNIX, .STREAM, linux.Protocol(0), &loop_pair) == .NONE)
	defer for fd in loop_pair do linux.close(fd)
	assert(nbio.pbuf_ring_init(&td.io, 2, allocator = worker_backing_allocator()) == .NONE)
	nbio.loop_before_poll = proc() {unreachable()}
	defer nbio.loop_before_poll = nil
	for turn in 1 ..= LOAD_TURNS + 1 {
		loop_round = turn
		if turn > 1 && turn <= LOAD_TURNS && (budget_mode == 1 || turn % 2 == 0) do load_submit()
		loop_turn()
	}
	assert(nbio.num_waiting(&td.io) == 0)
	budget_target = 63 + (LOAD_TURNS - 1) * (budget_mode + 1)
}

@(test)
test_load_timeboxes :: proc(t: ^testing.T) {
	// Keep callback-driven replacements off. The driver submits at turn boundaries.
	db.budget_load = true
	budget_cases(t, []int{63, 63})
}
