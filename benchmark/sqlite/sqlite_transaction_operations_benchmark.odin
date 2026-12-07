package sqlite_bench

import nrc "../.."

import "../../clock"
import "core:fmt"
import "core:testing"
import "core:time"
import pr "../../protocol"
import sql "../../sqlite"
import db "../../workspace_db"

sqlite_transaction_bench_operations :: proc(t: ^testing.T, store, reader: ^db.Store, n: int) -> bool {
	for op in pr.TransactionOperationType {
		if !sqlite_transaction_bench_case(t, store, reader, n, op, "single", 1, 0) do return false
	}
	if !sqlite_transaction_bench_case(t, store, reader, n, .TaskCreate, "fixed_batch", 16, 0) do return false
	if !sqlite_transaction_bench_case(t, store, reader, n, .TaskCreate, "growing_batch", n / 500, 0) do return false
	if !sqlite_transaction_bench_case(t, store, reader, n, .TaskDelete, "fixed_cascade", 1, 8) do return false
	return sqlite_transaction_bench_case(t, store, reader, n, .TaskDelete, "growing_cascade", 1, n / 250)
}

sqlite_transaction_bench_case :: proc(
	t: ^testing.T,
	store, reader: ^db.Store,
	n: int,
	op: pr.TransactionOperationType,
	label: string,
	width, fanout: int,
) -> bool {
	workspace :: "bench"
	old :: "Before transaction"
	new :: "After transaction"
	old_preview :: `{"project":"before"}`
	new_preview :: `{"project":"after"}`
	kind: pr.TransactionEntityType
	domain: db.ID_Domain
	domain_name: string
	canonical, matching, clear: cstring
	switch op {
	case .TaskCreate, .TaskPatch, .TaskDelete:
		kind, domain, domain_name = .Task, .Task, "task"
		canonical = "SELECT count(*) FROM tasks WHERE workspace=?1 AND id BETWEEN ?2 AND ?3"
		matching = "SELECT count(*) FROM tasks WHERE workspace=?1 AND id BETWEEN ?2 AND ?3 AND title=?4 AND updated_at=?5"
		clear = "DELETE FROM tasks WHERE workspace=?1 AND id BETWEEN ?2 AND ?3"
	case .AssetCreate, .AssetPatch, .AssetDelete:
		kind, domain, domain_name = .Asset, .Asset, "asset"
		canonical = "SELECT count(*) FROM assets WHERE workspace=?1 AND id BETWEEN ?2 AND ?3"
		matching = "SELECT count(*) FROM assets WHERE workspace=?1 AND id BETWEEN ?2 AND ?3 AND preview=?4 AND updated_at=?5"
		clear = "DELETE FROM assets WHERE workspace=?1 AND id BETWEEN ?2 AND ?3"
	case .EdgeCreate, .EdgeDelete:
		kind, domain, domain_name = .Edge, .Edge, "edge"
		canonical = "SELECT count(*) FROM edges WHERE workspace=?1 AND id BETWEEN ?2 AND ?3"
		matching = "SELECT count(*) FROM edges WHERE workspace=?1 AND id BETWEEN ?2 AND ?3 AND source_type=?4 AND source_id=?5 AND target_type=?4 AND target_id=?6 AND relation=?7"
		clear = "DELETE FROM edges WHERE workspace=?1 AND id BETWEEN ?2 AND ?3"
	}
	creating := op == .TaskCreate || op == .AssetCreate || op == .EdgeCreate
	deleting := op == .TaskDelete || op == .AssetDelete || op == .EdgeDelete
	action := creating ? "created" : (deleting ? "deleted" : "updated")
	elapsed: i64
	rounds := 0
	for elapsed < 600_000_000 {
		first := sqlite_write_bench_floor(reader, domain_name) + 1
		last := first + u64(width - 1)
		child_first, edge_first: u64
		if !creating {
			// A fresh pre-image per round keeps the guard, history and cardinality
			// independent of earlier rounds. Fixture persistence is not measured.
			assert(db.begin(store) == sql.OK)
			assert(db.advance_floor(store, last, domain) == sql.OK)
			switch kind {
			case .Task:
				task := pr.Task {
					id         = first,
					title      = transmute([]byte)string(old),
					updated_at = 1,
				}
				assert(db.put_task(store, workspace, &task) == sql.OK)
			case .Asset:
				asset := pr.Asset {
					asset_id   = first,
					asset_type = .Note,
					preview    = transmute([]byte)string(old_preview),
					updated_at = 1,
				}
				assert(nrc.sqlite_put_asset(store, workspace, &asset, insert_only = true) == sql.OK)
			case .Edge:
				key := pr.Asset {
					asset_id = first,
				}
				assert(
					nrc.sqlite_projection_write(
						store,
						"INSERT INTO edges VALUES(?1,?2,?3,?4,?3,?5,?6,1,x'')",
						workspace,
						&key,
						{i64(pr.TargetType.Task), u64(1), u64(2), i64(pr.RelationType.RelatedTo)},
					) ==
					sql.OK,
				)
			}
			if fanout > 0 {
				child_first = sqlite_write_bench_floor(reader, "asset") + 1
				edge_first = sqlite_write_bench_floor(reader, "edge") + 1
				for j in 0 ..< fanout {
					// A flat parent index fanout and one incident edge per child;
					// only the root appears in the transaction request.
					child := pr.Asset {
						asset_id    = child_first + u64(j),
						asset_type  = .Document,
						parent_type = .Task,
						parent_id   = first,
					}
					assert(nrc.sqlite_put_asset(store, workspace, &child, insert_only = true) == sql.OK)
					key := pr.Asset {
						asset_id = edge_first + u64(j),
					}
					assert(
						nrc.sqlite_projection_write(
							store,
							"INSERT INTO edges VALUES(?1,?2,?3,?4,?5,?6,?7,1,x'')",
							workspace,
							&key,
							{i64(pr.TargetType.Asset), child.asset_id, i64(pr.TargetType.Task), u64(2), i64(pr.RelationType.RelatedTo)},
						) ==
						sql.OK,
					)
				}
				assert(db.advance_floor(store, edge_first + u64(fanout - 1), .Edge) == sql.OK)
			}
			assert(db.commit(store) == sql.OK)
		}
		body: [256]byte
		length: int
		entity := pr.TransactionReference{.Existing, kind, first}
		switch op {
		case .TaskCreate:
			length = pr.serializeTransactionTaskCreate({title = transmute([]byte)string(new), blocked_by = {.Existing, .Task, 0}}, body[:])
		case .TaskPatch:
			length = pr.serializeTransactionTaskPatch(
				{task = entity, if_updated_at = 1, present = pr.TRANSACTION_TASK_PATCH_TITLE, title = transmute([]byte)string(new)},
				body[:],
			)
		case .AssetCreate:
			length = pr.serializeTransactionAssetCreate({asset_type = .Note, preview = transmute([]byte)string(new_preview)}, body[:])
		case .AssetPatch:
			length = pr.serializeTransactionAssetPatch(
				{asset = entity, if_updated_at = 1, present = pr.TRANSACTION_ASSET_PATCH_PREVIEW, preview = transmute([]byte)string(new_preview)},
				body[:],
			)
		case .EdgeCreate:
			length = pr.serializeTransactionEdgeCreate({source = {.Existing, .Task, 1}, target = {.Existing, .Task, 2}, relation = .RelatedTo}, body[:])
		case .TaskDelete, .AssetDelete, .EdgeDelete:
			length = pr.serializeTransactionDelete({entity = entity, if_updated_at = kind == .Edge ? 0 : 1}, body[:], kind)
		}
		assert(length > 0)
		ops: [pr.MAX_TRANSACTION_OPERATIONS]pr.TransactionOperation
		results: [pr.MAX_TRANSACTION_OPERATIONS]pr.TransactionOperationResult
		for i in 0 ..< width {
			ops[i] = {op, body[:length]}
			results[i] = {op, first + u64(i)}
		}
		wire: [32 * 1024]byte
		size := pr.serializeApplyTransactionRequest(71, ops[:width], wire[:])
		assert(size > 2)
		at := i64(2)
		request := db.Request {
			opcode    = .C_ApplyTransaction,
			workspace = workspace,
			actor     = "bench",
			subject   = "bench",
			timestamp = at,
			body      = wire[2:size],
		}
		output := db.Command_Output {
			limit = 256 * 1024,
		}
		defer db.destroy_command_output(&output)
		start := clock.now_monotonic()
		assert(db.begin(store) == sql.OK)
		assert(nrc.sqlite_execute_task_command(store, &request, &output) == sql.OK)
		assert(db.commit(store) == sql.OK)
		if rounds > 0 do elapsed += i64(time.diff(start, clock.now_monotonic()))
		want: [4096]byte
		size = pr.serializeTransactionResult(71, .Committed, max(u16), results[:width], want[:])
		if !testing.expect(t, output.count > 0 && string(output.frames[output.count - 1].payload) == string(want[:size]), label) do return false
		if !sqlite_write_bench_count(t, reader, canonical, workspace, {first, last}, deleting ? 0 : i64(width)) do return false
		if !sqlite_write_bench_history(t, reader, workspace, i64(kind), first, last, action, i64(width)) do return false
		if !deleting {
			switch kind {
			case .Task, .Asset:
				if !sqlite_write_bench_count(t, reader, matching, workspace, {first, last, kind == .Task ? new : new_preview, at}, i64(width)) do return false
				if kind == .Asset && !sqlite_write_bench_count(t, reader, "SELECT count(*) FROM note_metadata WHERE workspace=?1 AND asset_id=?2 AND project=?3", workspace, {first, "after"}, 1) do return false
			case .Edge:
				if !sqlite_write_bench_count(t, reader, matching, workspace, {first, last, i64(pr.TargetType.Task), u64(1), u64(2), i64(pr.RelationType.RelatedTo)}, i64(width)) do return false
			}
			assert(db.begin(store) == sql.OK)
			assert(nrc.sqlite_chronicle_execute(store, clear, workspace, {first, last}) == sql.OK)
			assert(db.commit(store) == sql.OK)
		}
		if op == .AssetDelete && !sqlite_write_bench_count(t, reader, "SELECT count(*) FROM note_metadata WHERE workspace=?1 AND asset_id=?2", workspace, {first}, 0) do return false
		if fanout > 0 {
			child_last := child_first + u64(fanout - 1)
			edge_last := edge_first + u64(fanout - 1)
			if !sqlite_write_bench_count(t, reader, "SELECT count(*) FROM assets WHERE workspace=?1 AND id BETWEEN ?2 AND ?3", workspace, {child_first, child_last}, 0) do return false
			if !sqlite_write_bench_count(t, reader, "SELECT count(*) FROM edges WHERE workspace=?1 AND id BETWEEN ?2 AND ?3", workspace, {edge_first, edge_last}, 0) do return false
			if !sqlite_write_bench_history(t, reader, workspace, 2, child_first, child_last, "deleted", i64(fanout)) do return false
			if !sqlite_write_bench_history(t, reader, workspace, 3, edge_first, edge_last, "deleted", i64(fanout)) do return false
		}
		rounds += 1
	}
	fmt.printf("SQLITE_TRANSACTION_OPERATION,%s,%v,%d,%d,%d,%d,%d\n", label, op, n, width, fanout, rounds - 1, elapsed)
	return true
}
