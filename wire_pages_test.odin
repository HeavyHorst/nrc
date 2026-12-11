package main

import "core:encoding/json"
import "core:testing"
import pr "protocol"

wire_pages :: proc(t: ^testing.T, dir: string) {
	b :: proc(s: string) -> []byte {return transmute([]byte)s}
	buf: [4096]byte
	save :: proc(t: ^testing.T, dir: string, buf: []byte, n: int) {
		if testing.expect(t, n >= 2 && n <= len(buf)) do wire_save(t, dir, buf[:n])
	}
	conv :: 0x0102030405060708
	results := []pr.TransactionOperationResult{{.TaskCreate, 0x1122334455667788}, {.EdgeCreate, 751}, {.TaskPatch, 0}}
	save(t, dir, buf[:], pr.serializeTransactionResult(0xa0123401, .Committed, 0xffff, results, buf[:]))

	tasks := []pr.Task {
		{id = 103, conv_id = conv, title = b("Gate"), status = .Todo, order_index = 318, assignee = b("Mae"), blocked_by = 71},
		{
			id = 218,
			conv_id = conv,
			title = b("Verify café"),
			description = b("second"),
			status = .InProgress,
			priority = 3,
			color = .Gold,
			project = b("tools"),
			due_at = 9876543210,
			blocked_by = 71,
		},
	}
	save(
		t,
		dir,
		buf[:],
		pr.serializeTaskQueryPage(
			{
				conv_id = conv,
				success = true,
				tasks = tasks,
				has_more = true,
				next_cursor_number = -1543,
				next_cursor_task_id = 218,
				next_cursor_text = b("Verify café"),
				total_count = 913,
				correlation_id = 0xa0123402,
			},
			buf[:],
		),
	)
	save(
		t,
		dir,
		buf[:],
		pr.serializeTaskDependentsPage({conv_id = conv, task_id = 71, success = true, tasks = tasks, next_task_id = 218, correlation_id = 0xa0123403}, buf[:]),
	)

	rows := []pr.CalendarRow {
		{key = {1357, 0, 103}, blocked = true, title = b("Gate"), assignee = b("Mae")},
		{key = {2910, 3, 401}, title = b("Review"), project = b("release"), actual_start_at = 2800, end_at = 3100, occurrence_at = 2550},
	}
	save(t, dir, buf[:], pr.serializeCalendarPage(rows, true, 0xa0123404, buf[:]))
	save(
		t,
		dir,
		buf[:],
		pr.serializeWorkspaceOverview(
			{
				conv_id = conv,
				success = true,
				sampled_at = 12345678901,
				status_counts = {101, 204, 309, 418},
				assigned_tasks = 721,
				unassigned_tasks = 311,
				open_slices = 54,
				size_buckets = {13, 11, 9, 7, 14},
				blocked_buckets = {15, 16, 23},
				age_buckets = {10, 8, 12, 18, 6},
				correlation_id = 0xa0123405,
			},
			buf[:],
		),
	)

	edges := []pr.Edge {
		{
			edge_id = 751,
			conv_id = conv,
			source_type = .Task,
			source_id = 103,
			target_type = .Asset,
			target_id = 401,
			relation = .DependsOn,
			created_at = 437,
			created_by = b("Li"),
		},
		{
			edge_id = 802,
			conv_id = conv,
			source_type = .Asset,
			source_id = 401,
			target_type = .Task,
			target_id = 218,
			relation = .References,
			created_at = 519,
			created_by = b("Helen"),
		},
	}
	save(
		t,
		dir,
		buf[:],
		pr.serializeEdgeListPageMessage(
			{
				conv_id = conv,
				target_type = .Asset,
				target_id = 401,
				has_more = true,
				next_edge_id = 802,
				total_count = 39,
				edges = edges,
				correlation_id = 0xa0123406,
			},
			buf[:],
		),
	)
	companies := []pr.Asset {
		{asset_type = .CustomerCompany, asset_id = 401, conv_id = conv, owner = b("Mae"), preview = b("Astor"), created_at = 153, updated_at = 614},
		{asset_type = .CustomerCompany, asset_id = 811, conv_id = conv, owner = b("Li"), preview = b("Dune GmbH"), payload_raw_len = 345},
	}
	save(
		t,
		dir,
		buf[:],
		pr.serializeCustomerSearchPageMessage(
			{conv_id = conv, has_more = true, next_company_id = 811, total_count = 67, assets = companies, correlation_id = 0xa0123407},
			buf[:],
		),
	)
	tickets := []pr.Asset {
		{
			asset_type = .Ticket,
			asset_id = 911,
			conv_id = conv,
			parent_type = .Asset,
			parent_id = 401,
			preview = b("Fix"),
			payload_raw_len = 5,
			payload = b("first"),
		},
		{
			asset_type = .TicketEntry,
			asset_id = 933,
			conv_id = conv,
			parent_type = .Asset,
			parent_id = 911,
			owner = b("Joe"),
			payload_raw_len = 7,
			payload = b("updated"),
		},
	}
	metadata, err := json.marshal(Ticket_Page_Metadata{has_more = true, total_count = 17, cursor = {"933", "-37", "café"}})
	if !testing.expect(t, err == nil) do return
	defer delete(metadata)
	save(t, dir, buf[:], pr.serializeTicketPage({correlation_id = 0xa0123408, metadata = metadata, assets = tickets, full_content = true}, buf[:]))

	entries := []pr.GraphRankEntry {
		{target_type = .Task, target_id = 218, score = 0.8125, paths = {{anchor_index = 3, depth = 2, edge_ids = {751, 802}}}},
		{target_type = .Asset, target_id = 401, score = 0.375, paths = {{anchor_index = 3, depth = 1, edge_ids = {751}}}},
	}
	rank_edges := []pr.GraphRankEdge{{751, .Task, 103, .Asset, 401, .DependsOn}, {802, .Asset, 401, .Task, 218, .References}}
	save(
		t,
		dir,
		buf[:],
		pr.serializeGraphRankResult({conv_id = conv, truncated = true, entries = entries, edges = rank_edges, correlation_id = 0xa0123409}, buf[:]),
	)
}
