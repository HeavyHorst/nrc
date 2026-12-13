package sqlite_bench

import nrc "../.."
import "../../clock"
import "core:fmt"
import "core:net"
import "core:testing"
import "core:time"

// Zero keeps the complete SQLite matrix. The comparison runner selects a
// representative request per path and the largest fixture to include.
COMPARE_MAX :: #config(NRC_COMPARE_MAX_ROWS, 0)
COMPARE :: COMPARE_MAX > 0

@(test)
benchmark_comparison_fanout :: proc(t: ^testing.T) {
	if !COMPARE do return
	// Busy connections enqueue a shared frame without starting socket I/O.
	COUNT :: 1000
	nrc.worker_state_init_core(nil, 0, COUNT)
	defer nrc.worker_state_destroy_core_for_test()
	conv := nrc.subscriber_test_make_conversation()
	defer nrc.subscriber_test_destroy_conversation(&conv)
	clients: [COUNT]^nrc.NRC_Connection
	for &c, i in clients {
		c = nrc.subscriber_test_set_conn_state(net.TCP_Socket(420_000 + i), .Idle)
		c.is_sending = true
		nrc.conversation_add_subscriber(&conv, c)
	}
	defer {for c in clients do nrc.subscriber_test_uninstall_conn(c)}
	shared := nrc.subscriber_test_make_pooled_shared_buffer(nrc.td.spool, 1)
	if !testing.expect(t, shared != nil) do return
	defer nrc.shared_frame_release(shared)
	elapsed: i64
	rounds := 0
	for elapsed < 600_000_000 {
		nrc.shared_frame_retain(shared)
		start := clock.now_monotonic()
		sent := nrc.send_shared_to_subscriber_entries(&conv, 0, shared)
		duration := i64(time.diff(start, clock.now_monotonic()))
		nrc.discard_deferred_outbox_pumps()
		if !testing.expect_value(t, sent, COUNT) do return
		for c in clients {
			if nrc.send_queue_len(c) != 1 {testing.expect(t, false, "expected one frame per subscriber"); return}
			item := nrc.send_queue_pop(c)
			nrc.frame_lease_dispose(&item.lease)
		}
		if !testing.expect_value(t, shared.ref_count, 1) do return
		if rounds > 0 do elapsed += duration
		rounds += 1
	}
	fmt.printf("FANOUT,enqueue,%d,%d,%d\n", COUNT, rounds - 1, elapsed)
}
