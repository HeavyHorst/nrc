//
// server.odin - Core WebSocket Server Implementation
//
// This file contains the main server implementation including:
// - Server startup, shutdown, and lifecycle management
// - Multi-threaded architecture with worker thread coordination
// - Signal handling for graceful shutdown
// - Connection acceptance and initial routing to worker threads
// - Main application entry point
//
package main

import "base:runtime"

import "core:c/libc"
import "core:container/queue"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:net"
import "core:os"
import "core:reflect"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sync/chan"
import "core:sys/linux"
import "core:thread"
import "core:time"

import "byte_pool"
import "clock"
import nbio "nbio/poly"
import "persistence"
import pr "protocol"
import "spsc"
import db "workspace_db"

// Suppress unused import warnings when ODIN_DEBUG is false.
_ :: mem.tracking_allocator_init

thread_count := 2
server_port := 8080
runtime_storage_layout: Storage_Layout_Manifest

PENDING_QUEUE_CAPACITY :: 16384

NRC_Server :: struct {
	metrics_generation:          [2]u64, // Random incarnation, initialized before worker startup.
	databases:                   []^db.Executor,
	sock:                        net.TCP_Socket,
	threads:                     []^thread.Thread,
	closing:                     bool,
	fatal_storage_error:         bool,
	cached_rss_mb:               u32, // Service-thread sample, accessed atomically.
	shutdown_requested:          bool, // For SIGINT edge detection (first vs second signal)
	main_thread:                 int,
	wg:                          sync.Wait_Group,
	// The queue will hold socket descriptors for handoff.
	pending_connections:         []Pending_Connection_Queue,
	worker_startup:              chan.Chan(bool),
	storage_bulk_jobs:           chan.Chan(Storage_Service_Job),
	storage_control_jobs:        chan.Chan(Storage_Service_Job),
	storage_control_streak:      int, // Service-owned; bounded priority without starving bulk work.
	storage_bulk_executor_count: int,
	storage_bulk_threads:        [MAX_STORAGE_BULK_EXECUTORS]^thread.Thread,
	storage_bulk_results:        chan.Chan(Storage_Service_Result),
	storage_bulk_pending:        [MAX_STORAGE_BULK_EXECUTORS]Storage_Service_Result,
	storage_bulk_pending_valid:  [MAX_STORAGE_BULK_EXECUTORS]bool, // Service-owned backpressure slots.
	// One storage-service producer and one owning-worker consumer per result queue.
	// Main drains leftovers only after the wait group synchronizes completion.
	storage_service_results:     []^spsc.Queue(Storage_Service_Result),
	storage_service_thread:      ^thread.Thread,
}

Server_State :: enum {
	Running,
	Closing,
	Closed,
}

default_worker_thread_count :: proc(available_cpu_count: int) -> int {
	return clamp(available_cpu_count - 1, 1, MAX_SERVER_WORKER_COUNT)
}

configured_thread_count :: proc(default_count: int) -> int {
	thread_count_env := os.get_env_alloc("NRC_THREAD_COUNT", context.allocator)
	defer delete(thread_count_env)
	if thread_count_env == "" {
		return default_count
	}

	parsed, ok := strconv.parse_int(thread_count_env)
	if !ok || parsed <= 0 {
		return default_count
	}

	return int(parsed)
}

configured_service_cpu :: proc() -> (int, bool) {
	service_cpu_env := os.get_env_alloc("NRC_SERVICE_CPU", context.allocator)
	defer delete(service_cpu_env)
	if service_cpu_env == "" do return -1, false
	parsed, ok := strconv.parse_int(service_cpu_env)
	if !ok || parsed < 0 {
		log.warnf("Invalid NRC_SERVICE_CPU %q; using automatic service-core selection", service_cpu_env)
		return -1, false
	}
	return int(parsed), true
}

configured_server_port :: proc(default_port: int) -> int {
	port_env := os.get_env_alloc("NRC_PORT", context.allocator)
	defer delete(port_env)
	if port_env == "" {
		return default_port
	}

	parsed, ok := strconv.parse_int(port_env)
	if !ok || parsed <= 0 || parsed > int(max(u16)) {
		return default_port
	}

	return int(parsed)
}

Worker_Thread_Data :: struct {
	server:       ^NRC_Server,
	thread_index: int,
}

MAX_CONNECTIONS_PER_THREAD :: 65535

// DM_Participants stores the two participants of a DM conversation
DM_Participants :: struct {
	user_a:      string, // alphabetically first
	user_b:      string, // alphabetically second
	owned_names: bool, // SQLite cache owns names; test fixtures may borrow them.
	persistent:  bool,
}

Note_Sort_Key :: struct {
	updated_at: i64,
	asset_id:   pr.AssetID,
}

// Conversations retain live chat/subscriber state, not workspace records.
Conversation_State :: struct {
	subscriber_entries: [dynamic]Subscriber_Entry, // dense socket/handle list for broadcast fanout
	subscriber_index:   map[net.TCP_Socket]int, // socket -> index in subscriber_entries
	subscribers_dirty:  bool, // dense list needs optional re-sort by handle index
	agenda:             string, // agenda content (cloned, owned)
	dm_participants:    ^DM_Participants, // nil for regular rooms, set for DM conversations
}

// Edge_Entity_Key identifies an entity (asset or task) for edge adjacency lookup
Edge_Entity_Key :: struct {
	target_type: pr.TargetType,
	target_id:   u64,
}

User_DMs :: struct {
	username: string, // Owns the map key until the last membership is removed.
	ids:      [dynamic]pr.ConversationID,
}

// Workspace_State holds all per-workspace data
Workspace_State :: struct {
	conversations:                       map[pr.ConversationID]^Conversation_State, // conversation-scoped data
	user_dms:                            map[string]User_DMs, // username -> list of DM conv_ids user is in
	user_connection_head:                map[string]Connection_Handle, // username -> active-connection list head for DM targeting
	user_connection_next:                map[Connection_Handle]Connection_Handle, // links only additional devices; singleton users need no entry
	user_connection_count:               map[string]int, // username -> count of active connections (for online detection)
	user_authenticated_connection_count: map[string]int, // username -> count of authenticated active connections
	user_last_seen:                      map[string]u64, // username -> unix timestamp of last disconnect
}

// Maximum socket file descriptor value (ulimit -n on Linux)
// Used for O(1) socket-to-connection lookup via direct array indexing
MAX_SOCK_FD :: 524288

Server_Thread :: struct {
	using td:                  Worker_Thread_Data,
	connection_handles:        [MAX_SOCK_FD]Connection_Handle, // Socket FD -> generational connection handle (O(1) direct index)
	connections_by_handle:     Connection_Map, // Owns worker connections with stable handles/pointers
	active_sockets:            map[net.TCP_Socket]struct{}, // Set of active sockets for iteration (O(1) add/remove)
	connection_count:          int, // Track active connection count
	retained_connection_count: int, // Handle-map allocations, including physically closed connections retained by I/O
	state:                     Server_State,
	io:                        nbio.IO,

	// Reference to this thread's pending handoff queue
	my_pending_queue:          Pending_Connection_Queue,
	// SQLite executor and bounded request/completion transport.
	database:                  Worker_DB,

	// Consolidated workspace state (replaces 6 separate maps)
	workspaces:                map[string]^Workspace_State,

	// Thread-safe parent heap for infrastructure and cross-thread job ownership.
	backing_allocator:         mem.Allocator,

	// Thread-local send buffer pool
	spool:                     ^byte_pool.BufferPool,

	// Thread-local cache for batch writev metadata (reduces heap churn)
	batch_state_pool:          Batch_State_Pool,
	presence:                  Presence_Work,
	presence_parked:           Presence_Parked_State,
	collect_presence_updates:  bool,
	presence_batches:          [PRESENCE_BATCH_ROOMS]Presence_Batch,
	presence_batch_count:      int,

	// Normal fanout is collected during a callback wave and published afterwards
	// in bounded batches, allowing priority ACKs to reach io_uring first. The
	// depth supports nested fanout scopes. Each connection is queued at most once.
	defer_normal_outbox_pumps: int,
	deferred_outboxes:         Deferred_Outboxes,
	input_budget_active:       bool,
	input_frames_remaining:    int,
	deferred_input_handles:    queue.Queue(Connection_Handle),
	deferred_input_bytes:      uint,
	input_budget_yields:       u64,
	input_pressure_yields:     u64,
	input_pressure_handle:     Connection_Handle, // Weak hint; recheck backlog each turn

	// Dense index of connections that currently own an incomplete transport
	// send. This makes the send watchdog O(in-flight sends), rather than scanning
	// every connection. conn.send_watchdog_slot is its O(1) reverse index.
	inflight_send_handles:     [dynamic]Connection_Handle,

	// Idle maintenance advances through the fixed socket-to-handle table in a
	// bounded slice each tick. The independent deadline runs the less frequent
	// stalled-send scan from the same maintenance timer.
	idle_scan_cursor:          int,
	next_send_watchdog_at:     time.Time,
	message_stores:            Message_Store_Registry,

	// Workspace string interning pool (reduces duplicate allocations)
	workspace_intern:          strings.Intern,

	// Runtime adapter configuration. Empty means production defaults.
	persistence_data_dir:      string,

	// Shared idle-scan/send-watchdog timer, retained so shutdown can cancel it
	// before connection and worker-owned storage is released.
	maintenance_completion:    ^nbio.Completion,
}

BUILD_VERSION :: "dev-2026-12:f6beb077"
PROTOCOL_VERSION :: 10 // Calendar kind 3 carries a stable series occurrence identity.

jwt_auth_secret: string
jwt_expected_issuer: string
jwt_expected_audience: string
workspace_access_enabled: bool

bot_auth_secret: string

@(thread_local)
td: Server_Thread

parse_log_level :: proc(value: string) -> (log.Level, bool) {
	switch value {
	case "debug", "DEBUG", "Debug":
		return .Debug, true
	case "info", "INFO", "Info":
		return .Info, true
	case "warn", "WARN", "Warn", "warning", "WARNING", "Warning":
		return .Warning, true
	case "error", "ERROR", "Error":
		return .Error, true
	case "fatal", "FATAL", "Fatal":
		return .Fatal, true
	}

	return .Info, false
}

main :: proc() {
	when #config(NRC_SQLITE_PROJECTION_BUILDER, false) {
		sqlite_projection_builder_main()
		return
	}
	if len(os.args) > 1 &&
	   (os.args[1] == "migrate-slice-name-search" ||
			   os.args[1] == "migrate-ticket-search-rank" ||
			   os.args[1] == "migrate-customer-projects" ||
			   os.args[1] == "migrate-project-inspector" ||
			   os.args[1] == "migrate-operation-receipts") {
		if len(os.args) != 3 {
			fmt.eprintf("Usage: server %s <data-directory>\n", os.args[1])
			os.exit(2)
		}
		target: i64 = 41 if os.args[1] == "migrate-ticket-search-rank" else 40
		if os.args[1] == "migrate-customer-projects" do target = 42
		if os.args[1] == "migrate-project-inspector" do target = 43
		if os.args[1] == "migrate-operation-receipts" do target = 44
		if !sqlite_migrate_slice_name_search(os.args[2], target) do os.exit(1)
		return
	}
	defer jwt_validation_scratch_destroy()
	if !chronicle_auth_init() {
		log.error("Invalid Chronicle subject authorization configuration")
		os.exit(2)
	}
	defer chronicle_auth_destroy()
	gc_options, gc_requested, gc_args_ok := attachment_gc_parse_command(os.args)
	if gc_requested && !gc_args_ok {
		attachment_gc_print_usage()
		os.exit(2)
	}
	if gc_requested && gc_options.help {
		attachment_gc_print_usage()
		return
	}

	// Use one affinity snapshot for both the automatic worker count and role
	// placement. A concurrent cgroup/cpuset change must not make those disagree.
	cpu_topology := detect_cpu_topology()
	available_cpu_count := cpu_topology.entry_count
	if available_cpu_count == 0 do available_cpu_count = os.get_processor_core_count()
	available_worker_cores := available_cpu_count
	if cpu_topology.complete && cpu_topology.physical_core_count > 0 do available_worker_cores = cpu_topology.physical_core_count
	thread_count = configured_thread_count(default_worker_thread_count(available_worker_cores))
	server_port = configured_server_port(server_port)

	// Authentication for users is validated from proxy-issued JWTs in X-NRC-Auth.

	log_level := log.Level.Info
	log_level_env := os.get_env_alloc("NRC_LOG_LEVEL", context.allocator)
	defer delete(log_level_env)
	if log_level_env != "" {
		parsed_level, ok := parse_log_level(log_level_env)
		if ok {
			log_level = parsed_level
		}
	}

	logger := log.create_console_logger(log_level)
	context.logger = logger
	if log_level_env != "" {
		_, ok := parse_log_level(log_level_env)
		if !ok {
			log.warnf("Invalid NRC_LOG_LEVEL %q, using info", log_level_env)
		}
	}

	service_cpu_override, has_service_cpu_override := configured_service_cpu()
	bulk_count_text := os.get_env_alloc("NRC_STORAGE_BULK_EXECUTORS", context.allocator); defer delete(bulk_count_text)
	bulk_cpus_text := os.get_env_alloc("NRC_STORAGE_BULK_CPUS", context.allocator); defer delete(bulk_cpus_text)
	bulk_ok: bool
	storage_bulk_config, bulk_ok = parse_storage_bulk_config(bulk_count_text, bulk_cpus_text)
	if !bulk_ok ||
	   (storage_bulk_config.cpu_count > 0 && cpu_affinity_disabled()) ||
	   !reserve_storage_bulk_cpus(&cpu_topology, &storage_bulk_config, service_cpu_override) {
		log.error(
			"Invalid storage bulk configuration: use 1–64 executors and unique allowed CPUs, leave worker/control CPUs available, and do not combine a bulk CPU list with disabled affinity or an overlapping service CPU",
		)
		os.exit(2)
	}
	if storage_bulk_config.cpu_count > 0 {
		available_worker_cores = cpu_topology.entry_count
		if cpu_topology.complete do available_worker_cores = cpu_topology.physical_core_count
		thread_count = configured_thread_count(default_worker_thread_count(available_worker_cores))
	}
	cpu_role_plan = build_topology_cpu_role_plan(&cpu_topology, thread_count, service_cpu_override)
	if has_service_cpu_override && cpu_role_plan.service_cpu != service_cpu_override {
		log.warnf("NRC_SERVICE_CPU %d is outside the allowed CPU set; using CPU %d", service_cpu_override, cpu_role_plan.service_cpu)
	}
	if cpu_role_plan.allowed_cpu_count > 0 {
		log.infof(
			"CPU roles: %d logical CPUs, %d physical cores, %d NUMA nodes, %d P-cores, %d E-cores; %d worker CPUs, service CPU %d, dedicated service core: %v, topology-aware: %v",
			cpu_role_plan.allowed_cpu_count,
			cpu_role_plan.physical_core_count,
			cpu_role_plan.numa_node_count,
			cpu_role_plan.performance_cores,
			cpu_role_plan.efficiency_cores,
			cpu_role_plan.worker_cpu_count,
			cpu_role_plan.service_cpu,
			cpu_role_plan.dedicated_service_core,
			cpu_role_plan.topology_aware,
		)
	}
	log.infof(
		"Storage bulk: %d executors, CPUs %v (empty: share service CPU %d)",
		storage_bulk_config.executor_count,
		storage_bulk_config.cpus[:storage_bulk_config.cpu_count],
		cpu_role_plan.service_cpu,
	)

	// Initialize clock package (logs TSC availability)
	clock.init()

	bot_auth_secret = os.get_env_alloc("NRC_BOT_SECRET", context.allocator)
	if bot_auth_secret == "" {
		bot_auth_secret = "change-me-in-production"
		log.warnf("NRC_BOT_SECRET not set, using default (NOT SAFE FOR PRODUCTION)")
	}

	jwt_auth_secret = os.get_env_alloc("NRC_JWT_SECRET", context.allocator)
	if jwt_auth_secret == "" {
		jwt_auth_secret = "dev-insecure-nrc-jwt-secret"
		log.warnf("NRC_JWT_SECRET not set, using default (NOT SAFE FOR PRODUCTION)")
	}

	jwt_expected_issuer = os.get_env_alloc("NRC_JWT_ISSUER", context.allocator)
	jwt_expected_audience = os.get_env_alloc("NRC_JWT_AUDIENCE", context.allocator)

	if !portal_account_auth_init(bot_auth_secret, jwt_auth_secret) {
		log.error("Invalid portal account authorization configuration")
		os.exit(2)
	}
	defer portal_account_auth_destroy()

	workspace_access_config := os.get_env_alloc("NRC_WORKSPACE_ACCESS", context.allocator)
	workspace_access_enabled = workspace_access_config_enabled(workspace_access_config)
	delete(workspace_access_config)
	if workspace_access_enabled && jwt_auth_secret == "dev-insecure-nrc-jwt-secret" {
		log.error("NRC_WORKSPACE_ACCESS requires a non-default NRC_JWT_SECRET")
		os.exit(1)
	}

	log.infof("running with thread_count: %d", thread_count)

	when ODIN_DEBUG {
		init_debug_logger()

		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		context.allocator = mem.tracking_allocator(&track)

		defer {
			if len(track.allocation_map) > 0 {
				fmt.eprintf("=== %v allocations not freed: ===\n", len(track.allocation_map))
				for _, entry in track.allocation_map {
					fmt.eprintf("- %v bytes @ %v\n", entry.size, entry.location)
				}
			}
			if len(track.bad_free_array) > 0 {
				fmt.eprintf("=== %v incorrect frees: ===\n", len(track.bad_free_array))
				for entry in track.bad_free_array {
					fmt.eprintf("- %p @ %v\n", entry.memory, entry.location)
				}
			}
			mem.tracking_allocator_destroy(&track)
		}
	}

	init_cpu_info()
	if gc_requested {
		storage_lock, locked := acquire_data_directory_lock(persistence.DATA_DIR)
		if !locked {
			log.error("Attachment GC requires exclusive storage access; stop the WebSocket server before running it")
			os.exit(1)
		}
		defer release_data_directory_lock(&storage_lock)
		manifest, found, valid := load_storage_layout_manifest(persistence.DATA_DIR)
		if !found || !valid || manifest.mode != .SQLite_V1 || !sqlite_generation_valid(persistence.DATA_DIR, manifest.generation) {
			log.error("Attachment GC refused to run because the SQLite storage layout is absent or invalid")
			os.exit(1)
		}
		runtime_storage_layout = manifest
		if !run_attachment_gc(gc_options) do os.exit(1)
		return
	}
	storage_lock, storage_ok := sqlite_storage_layout_gate(persistence.DATA_DIR, thread_count)
	if !storage_ok {
		log.error(
			"SQLite storage layout validation failed. Existing WAL layouts require offline migration and explicit activation; startup never converts or repairs them",
		)
		os.exit(1)
	}
	defer release_data_directory_lock(&storage_lock)
	runtime_storage_layout, _, storage_ok = load_storage_layout_manifest(persistence.DATA_DIR)
	if !storage_ok do os.exit(1)
	if !start_server() do os.exit(1)
}

on_interrupt_server: ^NRC_Server
on_interrupt_context: runtime.Context

// Registers a signal handler to shutdown the server gracefully on interrupt signal.
// Can only be called once in the lifetime of the program because of a hacky interaction with libc.
server_shutdown_on_interrupt :: proc(s: ^NRC_Server) {
	on_interrupt_server = s
	on_interrupt_context = context

	// Ignore SIGPIPE to prevent crashes when writing to closed sockets
	SIGPIPE :: 13
	SIG_IGN := transmute(proc "cdecl" (_: i32))uintptr(1)
	libc.signal(SIGPIPE, SIG_IGN)

	libc.signal(
		libc.SIGINT,
		proc "cdecl" (_: i32) {
			context = on_interrupt_context

			// First SIGINT: request graceful shutdown
			// Second SIGINT: force exit
			// Note: We use shutdown_requested instead of td.state because td is thread-local
			// and the signal handler can execute on any thread.
			if sync.atomic_exchange(&on_interrupt_server.shutdown_requested, true) {
				os.exit(1)
			}

			server_shutdown(on_interrupt_server)
		},
	)
}

start_server :: proc() -> bool {
	server: ^NRC_Server = new(NRC_Server)
	server.storage_bulk_executor_count = storage_bulk_config.executor_count
	server.main_thread = sync.current_thread_id()
	// Note: td (thread-local) for the *main* thread is not fully initialized
	// as a worker thread here. The main thread doesn't run the worker_thread loop.
	defer free(server)
	generation_bytes := ([^]byte)(&server.metrics_generation)[:size_of(server.metrics_generation)]
	for offset := 0; offset < len(generation_bytes); {
		n, err := linux.getrandom(generation_bytes[offset:], {})
		if err == .EINTR do continue
		if err != .NONE || n <= 0 {
			log.error("Unable to initialize metrics process generation")
			return false
		}
		offset += n
	}
	if !start_server_databases(server, persistence.DATA_DIR, runtime_storage_layout.generation, thread_count) {
		log.error("SQLite shard validation failed before worker/listener startup")
		return false
	}
	defer stop_server_databases(server)

	server_shutdown_on_interrupt(server)

	// --- Initialize pending connection channels ---
	server.pending_connections = make([]Pending_Connection_Queue, thread_count)
	for i in 0 ..< thread_count {
		err: runtime.Allocator_Error
		server.pending_connections[i], err = pending_queue_create(PENDING_QUEUE_CAPACITY)
		if err != .None {
			log.fatalf("Failed to allocate channel for thread %d: %v", i, err)
			return false
		}
	}
	defer {
		for pending_queue in server.pending_connections do pending_queue_destroy(pending_queue)
		delete(server.pending_connections)
	}

	{
		err: runtime.Allocator_Error
		server.worker_startup, err = chan.create_buffered(chan.Chan(bool), thread_count, context.allocator)
		if err != .None {
			log.fatalf("Failed to allocate worker startup channel: %v", err)
			return false
		}
	}
	defer chan.destroy(server.worker_startup)
	{
		err: runtime.Allocator_Error
		server.storage_bulk_jobs, err = chan.create_buffered(chan.Chan(Storage_Service_Job), LOGICAL_SHARD_COUNT, context.allocator)
		if err != .None {
			log.fatalf("Failed to allocate storage bulk job channel: %v", err)
			return false
		}
	}
	defer chan.destroy(server.storage_bulk_jobs)
	{
		err: runtime.Allocator_Error
		server.storage_control_jobs, err = chan.create_buffered(chan.Chan(Storage_Service_Job), LOGICAL_SHARD_COUNT, context.allocator)
		if err != .None {
			log.fatalf("Failed to allocate storage control job channel: %v", err)
			return false
		}
	}
	defer chan.destroy(server.storage_control_jobs)
	{
		err: runtime.Allocator_Error
		server.storage_bulk_results, err = chan.create_buffered(chan.Chan(Storage_Service_Result), server.storage_bulk_executor_count, context.allocator)
		if err != .None {
			log.fatalf("Failed to allocate bulk completion channel: %v", err)
			return false
		}
	}
	defer chan.destroy(server.storage_bulk_results)
	server.storage_service_results = make([]^spsc.Queue(Storage_Service_Result), thread_count)
	defer delete(server.storage_service_results)
	defer {
		for result_queue in server.storage_service_results {
			// Allocation can fail before every worker's queue is initialized.
			if result_queue != nil do spsc.destroy(result_queue)
		}
	}
	for i in 0 ..< thread_count {
		err: runtime.Allocator_Error
		// Retained lifecycle/seal completions and disk probes share this queue.
		server.storage_service_results[i], err = spsc.create(Storage_Service_Result, 2 * LOGICAL_SHARD_COUNT, context.allocator)
		if err != .None {
			log.fatalf("Failed to allocate storage service result queue for worker %d: %v", i, err)
			return false
		}
	}

	// Main thread's nbio for accepting connections
	errno := nbio.init(&td.io)
	td.thread_index = -1 // main thread
	fmt.assertf(errno == linux.Errno.NONE, "Failed to initialize main thread IO: %v", errno)

	// Initialize provided buffer ring for main thread (HTTP processing)
	if init_err := nbio.pbuf_ring_init(&td.io); init_err != linux.Errno.NONE {
		log.fatalf("Failed to initialize buffer ring for main thread: %v", init_err)
		os.exit(1)
	}

	// Start worker threads
	log.infof("Starting server with %d worker threads...", thread_count)
	sync.wait_group_add(&server.wg, thread_count + 1 + server.storage_bulk_executor_count)
	server.storage_service_thread = thread.create_and_start_with_poly_data(Storage_Service_Thread_Data{server = server}, storage_service_thread, context)
	for &bulk_thread, i in server.storage_bulk_threads[:server.storage_bulk_executor_count] {
		bulk_thread = thread.create_and_start_with_poly_data(Storage_Service_Thread_Data{server = server, bulk_index = i}, storage_bulk_thread, context)
	}
	server.threads = make([]^thread.Thread, thread_count)
	for i in 0 ..< thread_count {
		worker_data := Worker_Thread_Data {
			server       = server,
			thread_index = i,
		}

		server.threads[i] = thread.create_and_start_with_poly_data(worker_data, worker_thread, context)
	}
	// Children inherit the broad allowed mask and narrow themselves to their
	// assigned role. Pin main only after creation so a failed child affinity call
	// falls back to the allowed set rather than the service-only CPU.
	if !cpu_affinity_disabled() && cpu_role_plan.service_cpu >= 0 {
		set_thread_cpu_affinity(cpu_role_plan.service_cpu)
	}
	workers_ready := true
	for _ in 0 ..< thread_count {
		ready, received := chan.recv(server.worker_startup)
		if !received || !ready do workers_ready = false
	}
	if !workers_ready {
		log.error("Worker persistence startup failed before listener publication")
		server_shutdown(server)
	} else {
		sock, err := nbio.open_and_listen_tcp(&td.io, net.Endpoint{address = net.IP4_Any, port = server_port})
		fmt.assertf(err == nil, "Error opening and listening on port %d: %v", server_port, err)
		server.sock = sock
		log.infof("Listening on 0.0.0.0:%d (socket fd=%d)", server_port, sock)
		// Start single multishot accept only after every worker has published readiness.
		nbio.accept(&td.io, server.sock, server, on_accept, true)
	}

	_ = false // shutdown_started tracking removed
	for {
		errno = nbio.tick(&td.io, 100 * time.Millisecond)
		if errno != linux.Errno.NONE {
			log.errorf("Main thread nbio tick error: %v", errno)
			break
		}

		if sync.atomic_load(&server.closing) {
			break
		}
	}

	log.info("Waiting for worker threads...")

	// Wait for all worker threads to finish.
	sync.wait(&server.wg)
	discard_queued_pending_connections(server)
	// A worker can race the storage service's shutdown drain after cloning a job
	// path but before publishing it. Once every producer has joined, this final
	// drain closes that ownership window before the channel is destroyed.
	discard_queued_storage_service_jobs(server)
	discard_queued_storage_service_results(server)
	log.debug("server threads are done, shutting down")

	for t in server.threads do thread.destroy(t)
	delete(server.threads)
	thread.destroy(server.storage_service_thread)
	for t in server.storage_bulk_threads[:server.storage_bulk_executor_count] do thread.destroy(t)
	return workers_ready && !sync.atomic_load(&server.fatal_storage_error)
}

discard_queued_pending_connections :: proc(server: ^NRC_Server) {
	for pending_queue in server.pending_connections {
		for {
			pending, ok := pending_queue_try_recv(pending_queue)
			if !ok do break
			if pending.upgrade == nil do continue
			net.close(pending.upgrade.sock)
			http_temp_connection_free(pending.upgrade)
		}
	}
}

server_shutdown :: proc(s: ^NRC_Server) {
	sync.atomic_store(&s.closing, true)
}

server_shutdown_after_storage_error :: proc(s: ^NRC_Server) {
	sync.atomic_store(&s.fatal_storage_error, true)
	server_shutdown(s)
}

// --- on_accept (Runs on Main Thread with multishot semantics) ---
// Creates temporary Echo_Connection, calls nbio.recv_provided with on_recv_http_upgrade
on_accept :: proc(server: ^NRC_Server, client: net.TCP_Socket, source: net.Endpoint, err: net.Network_Error) {
	if err != nil {
		fmt.println(reflect.union_variant_typeid(err))
		log.errorf("[T%d Main] Error accepting a connection: %v", server.main_thread, err)
		// Multishot accept encountered a terminal error, re-arm if not shutting down
		if !sync.atomic_load(&server.closing) {
			time.sleep(100 * time.Millisecond)
			log.infof("[T%d Main] Re-arming multishot accept after error", server.main_thread)
			nbio.accept(&td.io, server.sock, server, on_accept, true)
		}
		return
	}

	// If shutting down, reject new connections immediately
	if sync.atomic_load(&server.closing) {
		when ODIN_DEBUG do debug_log("[T%d Main] Shutting down - closing newly accepted socket %v", server.main_thread, client)
		net.close(client)
		return
	}

	when ODIN_DEBUG do debug_log("[T%d Main] Accepted connection from %v:%v (socket %v)", server.main_thread, source.address, source.port, client)

	// Create temporary HTTP upgrade connection struct
	c := new(HTTP_Upgrade_Connection)
	c.allocator = context.allocator
	c.server = server
	c.sock = client
	c.state = .New
	c.http_received = 0 // Initialize HTTP tracking

	nbio.recv_provided(&td.io, client, c, on_recv_http_upgrade)
}
