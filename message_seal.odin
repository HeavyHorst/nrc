package main

import "core:log"
import "core:strings"
import "core:sync/chan"
import "persistence"
import "storage_io"

Message_Seal_Job :: struct {
	message_source_generation: u64, // Immutable retained WAL; zero when deleting.
	message_remove_generation: u64, // Obsolete source excluded by durable manifest.
}

Message_Seal_Result :: struct {
	message_source_generation: u64,
	message_remove_generation: u64,
	message_sealed_bytes:      u64,
}

run_message_seal_job :: proc(job: Storage_Service_Job) -> Storage_Service_Result {
	result := Storage_Service_Result {
		allocator                 = context.allocator,
		owner_worker              = job.owner_worker,
		shard                     = job.shard,
		message_source_generation = job.message_source_generation,
		message_remove_generation = job.message_remove_generation,
	}
	if job.message_remove_generation != 0 {
		path := message_store_path(job.shard_dir, job.message_remove_generation, "wal"); defer delete(path)
		removed := storage_io.remove(job.storage, path) == nil
		synced := storage_io.sync_directory(job.storage, job.shard_dir) == nil
		if !removed || !synced do log.warnf("Obsolete message WAL cleanup failed: generation=%d shard=%d", job.message_remove_generation, job.shard)
		result.ok = removed && synced
		return result
	}
	// Only immutable job inputs, never the worker's live store or indexes.
	build_store := Message_Store {
		directory = job.shard_dir,
		storage   = job.storage,
		shard     = job.shard,
	}
	result.message_sealed_bytes, result.ok = cluster_message_segment_wal(&build_store, job.message_source_generation, job.message_source_generation + 1)
	return result
}

// Refusal keeps the frozen holder for maintenance to retry. No worker memory
// crosses the queue, and shutdown may safely leave the unreferenced file behind.
enqueue_message_source_delete :: proc(store: ^Message_Store, generation: u64) -> bool {
	context.allocator = worker_backing_allocator()
	directory, err := strings.clone(store.directory)
	if err != nil do return false
	job := Storage_Service_Job {
		allocator                 = context.allocator,
		message_remove_generation = generation,
		owner_worker              = td.thread_index,
		shard                     = store.shard,
		storage                   = store.storage,
		shard_dir                 = directory,
	}
	when NRC_SIMULATION {
		if nrc_sim_runtime != nil && nrc_sim_runtime.storage_job_event_submission {
			return(
				sim_world_enqueue_event(
					&nrc_sim_runtime.world,
					nrc_sim_runtime.world.now,
					{kind = .Storage, id = u64(store.shard)},
					.Storage_Job,
					Sim_Event_Payload(Sim_Storage_Job_Event{job = job}),
				) !=
				0 \
			)
		}
	}
	if chan.try_send(td.server.storage_bulk_jobs, job) do return true
	delete(directory)
	return false
}

frozen_message_descriptor :: proc(frozen: ^Message_Store) -> Message_Segment_Descriptor {
	return {
		generation = frozen.active_generation,
		first_seq = frozen.active_first_seq,
		last_seq = frozen.high_water,
		min_time = frozen.active_min_time,
		max_time = frozen.active_max_time,
		bytes = frozen.active_bytes,
	}
}

destroy_frozen_message_store :: proc(store: ^Message_Store, remove_source: bool) {
	frozen := store.frozen
	if frozen == nil do return
	assert(frozen.async_readers == 0)
	assert(!remove_source || store.seal_phase == .Published)
	// Queue the adopted descriptor's close: even if unlink wins the race, the
	// final inode eviction must not run synchronously on the owning worker.
	if frozen.active_read_file != nil {nrc_io_discard_read_file(frozen.active_read_file); frozen.active_read_file = nil}
	if remove_source {
		if message_seal_service_available() {
			if !enqueue_message_source_delete(store, frozen.active_generation) do return
		} else {
			// Standalone stores have no service to take ownership of cleanup.
			path := message_store_path(store.directory, frozen.active_generation, "wal"); defer delete(path)
			_ = storage_io.remove(store.storage, path)
			_ = storage_io.sync_directory(store.storage, store.directory)
		}
	}
	destroy_active_message_indexes(frozen)
	free(frozen)
	store.frozen = nil
	store.seal_phase = .None
	store.seal_bytes = 0
}

// A remains recoverable until the durable manifest explicitly names both A and
// B. Generation A+1 is reserved for clustered output, A+2 for the next writer.
roll_message_store :: proc(store: ^Message_Store, now_ns: i64) -> bool {
	assert(store.frozen == nil && store.async_readers == 0 && !store.fsync_in_flight)
	assert(len(store.pending_appends) == 0 && store.wal.write_offset == 0)
	if store.active_generation > max(u64) - 2 || len(store.segments) >= MESSAGE_MAX_SEGMENTS do return false
	// Publication later appends without moving any descriptor borrowed by a
	// sealed reader. Initial rollover already requires the old readers drained.
	if reserve(&store.segments, len(store.segments) + 1) != nil do return false
	persistence.force_fsync(&store.wal)
	if !store.wal.enabled || store.wal.durable_record_count != store.wal.record_count do return false
	if !persistence.shutdown_wal(&store.wal) do return false
	next := store.active_generation + 2
	path := message_store_path(store.directory, next, "wal"); defer delete(path)
	_ = storage_io.remove(store.storage, path)
	if !create_empty_message_wal_with_storage(store.storage, path) do return false
	if !persistence.init_wal_with_storage(&store.wal, store.storage, path, MESSAGE_WAL_MAGIC, MESSAGE_WAL_VERSION, store.shard, nrc_wal_time_now) do return false
	freeze_message_store_active(store, next, now_ns)
	if !write_message_manifest(store) do return false
	store.rotation_pending = false
	resume_durable_outboxes(&store.durability_waiters)
	return true
}

freeze_message_store_active :: proc(store: ^Message_Store, next: u64, now_ns: i64) {
	assert(store.seal_phase == .None)
	frozen := new(Message_Store)
	frozen^ = {
		directory           = store.directory,
		storage             = store.storage,
		shard               = store.shard,
		active_generation   = store.active_generation,
		active_first_seq    = store.active_first_seq,
		high_water          = store.high_water,
		active_min_time     = store.active_min_time,
		active_max_time     = store.active_max_time,
		active_bytes        = store.active_bytes,
		active_read_file    = store.active_read_file,
		active_index_arena  = store.active_index_arena,
		active_arena_ready  = store.active_arena_ready,
		active_record_arena = store.active_record_arena,
		active_record_ready = store.active_record_ready,
		active_cached_bytes = store.active_cached_bytes,
		active_cache_budget = store.active_cache_budget,
		active_dedup        = store.active_dedup,
		active_offsets      = store.active_offsets,
	}
	store.frozen = frozen
	store.seal_phase = .Frozen
	store.active_generation = next
	store.active_first_seq = 0; store.active_min_time = 0; store.active_max_time = 0; store.active_bytes = 0
	store.active_read_file = nil
	store.active_index_arena = nil; store.active_arena_ready = false
	store.active_record_arena = nil; store.active_record_ready = false; store.active_cached_bytes = 0
	store.active_dedup = nil; store.active_offsets = nil
	store.active_started_day = now_ns / i64(MESSAGE_SEGMENT_INTERVAL)
	store.fsync_snapshot = {}; store.commit_pending = false
}

// B's writer and durability state are untouched. Old history snapshots retain
// the frozen holder until their own borrows end; new snapshots use the index.
publish_frozen_message_seal :: proc(store: ^Message_Store) -> bool {
	if !message_store_enabled(store) || store.seal_phase != .Ready do return false
	descriptor := frozen_message_descriptor(store.frozen)
	descriptor.generation += 1
	if store.seal_bytes != descriptor.bytes do return false
	data := read_validated_message_segment_index(store, descriptor); defer delete(data)
	if data == nil || !load_message_segment_index_metadata(store, &descriptor, true, data) do return false
	assert(len(store.segments) < cap(store.segments))
	append(&store.segments, descriptor)
	if !write_message_manifest(store, replace_frozen = true) {
		destroy_message_segment_metadata(store, store.segments[len(store.segments) - 1:])
		resize(&store.segments, len(store.segments) - 1)
		return false
	}
	store.seal_phase = .Published
	if store.frozen.async_readers == 0 do destroy_frozen_message_store(store, true)
	return true
}

// Startup has no readers or admitted writes. Finish a pending immutable source
// synchronously, but never replay it as active or infer an orphan into the set.
recover_frozen_message_seal :: proc(store: ^Message_Store) -> bool {
	if store.seal_phase == .None do return true
	assert(store.seal_phase == .Frozen)
	path := message_store_path(store.directory, store.active_generation, "wal"); defer delete(path)
	exists, err := storage_io.exists(store.storage, path)
	if err != nil || !exists do return false
	bytes, ok := cluster_message_segment_wal(store, store.frozen.active_generation, store.frozen.active_generation + 1)
	if !ok || bytes != store.frozen.active_bytes do return false
	descriptor := frozen_message_descriptor(store.frozen)
	descriptor.generation += 1
	data := read_validated_message_segment_index(store, descriptor); defer delete(data)
	if data == nil do return false
	if _, append_err := append(&store.segments, descriptor); append_err != nil do return false
	if !write_message_manifest(store, replace_frozen = true) do return false
	store.seal_phase = .Published
	destroy_frozen_message_store(store, true)
	return true
}

message_seal_service_available :: proc() -> bool {
	when NRC_SIMULATION {
		if nrc_sim_runtime != nil && nrc_sim_runtime.storage_job_event_submission do return true
	}
	// Standalone stores/tests without a service retain direct rotation.
	return td.server != nil && td.server.storage_bulk_jobs.impl != nil
}

cancel_message_seals :: proc(registry: ^Message_Store_Registry) {
	for &store in registry.stores {
		store.rotation_pending = false
		// Do not unfreeze the source while the service may still be reading it.
		// Job-owned paths survive store destruction; unreferenced output is safe
		// to leave for recovery, which trusts only the old manifest.
		retained_message_fail_deferred(&store)
		if store.lifecycle_in_flight {
			assert(!store.write_in_flight && store.wal.write_offset == 0)
			// Only duplicate completions can enter the batch under this gate.
			// Release their pins without treating ordinary shutdown as corruption.
			for pending in store.pending_appends {
				assert(pending.duplicate && len(pending.dedup_key) == 0)
				finish_retained_send((^Retained_Dedup_Context)(pending.ctx), .Poisoned, 0)
			}
			clear(&store.pending_appends)
		}
	}
}

// One seal per store; queue rejection is retried while B continues appending.
enqueue_message_seal :: proc(store: ^Message_Store, now_ns: i64) -> bool {
	switch store.seal_phase {
	case .None:
		if storage_lifecycle_available() {
			// A full queue retains A and the rotation gate for maintenance to retry.
			_ = enqueue_message_lifecycle(store, .Message_Roll, now_ns)
			return true
		}
		if !roll_message_store(store, now_ns) {
			store.poisoned = true
			return false
		}
	case .Frozen:
	case .Sealing, .Ready, .Publishing, .Published:
		return true
	case .Failed:
		return false
	}
	// Only immutable job inputs cross to the service; the frozen store above
	// remains worker-owned and uses the worker's long-lived allocator.
	context.allocator = worker_backing_allocator()
	directory, err := strings.clone(store.directory)
	if err != nil {store.poisoned = true; return false}
	job := Storage_Service_Job {
		allocator                 = context.allocator,
		message_source_generation = store.frozen.active_generation,
		owner_worker              = td.thread_index,
		shard                     = store.shard,
		storage                   = store.storage,
		shard_dir                 = directory,
	}
	submitted := false
	when NRC_SIMULATION {
		if nrc_sim_runtime != nil {
			id := sim_world_enqueue_event(
				&nrc_sim_runtime.world,
				nrc_sim_runtime.world.now,
				{kind = .Storage, id = u64(store.shard)},
				.Storage_Job,
				Sim_Event_Payload(Sim_Storage_Job_Event{job = job}),
			)
			// Rejected events consume their payload, including the directory.
			if id == 0 do return true
			submitted = true
		}
	}
	if !submitted && !chan.try_send(td.server.storage_bulk_jobs, job) {
		delete(directory)
		return true
	}
	store.seal_phase = .Sealing
	return true
}

process_message_seal_result :: proc(result: Storage_Service_Result) -> bool {
	// Results own no live store memory or file handles. Ignore duplicates and
	// stale identities without deleting files a newer manifest may reference.
	if result.owner_worker != td.thread_index || result.shard < 0 || result.shard >= LOGICAL_SHARD_COUNT do return true
	i := td.message_stores.store_index[result.shard]
	if i < 0 || int(i) >= len(td.message_stores.stores) do return true
	store := &td.message_stores.stores[i]
	if store.shard != result.shard || store.seal_phase != .Sealing || store.frozen.active_generation != result.message_source_generation do return true
	if !result.ok {
		store.seal_phase = .Failed
		store.poisoned = true
		retained_message_fail_deferred(store)
		server_shutdown_after_storage_error(td.server)
		return false
	}
	store.seal_bytes = result.message_sealed_bytes
	store.seal_phase = .Ready
	retained_message_schedule_store_flush(store)
	return true
}
