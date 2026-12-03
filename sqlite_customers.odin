package main

import "core:c"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import pr "protocol"
import sql "sqlite"
import db "workspace_db"

sqlite_search_customers :: proc(store: ^db.Store, request: ^db.Request, output: ^db.Command_Output) -> c.int {
	req, err := pr.parseSearchCustomersRequest(request.body)
	if err != nil || req.conv_id != 0 do return sql.CONSTRAINT
	query := strings.to_lower(string(req.query)); defer delete(query)
	register := query == ""
	numeric := !register && len(query) <= 20
	for c in query {if c < '0' || c > '9' {numeric = false; break}}
	total: u32
	s: ^sql.Statement
	// Deduplicate direct and contact-derived IDs before looking up company metadata.
	scan :: `WITH matched AS MATERIALIZED (
 SELECT asset_id,is_company FROM customer_metadata WHERE workspace=?1 AND instr(search_text,?4)>0`
	// A small workspace on a shared shard can avoid walking global FTS postings.
	// Bound the probe and the fallback so a large workspace never trades a rare
	// trigram lookup for a full metadata scan. The branches share one snapshot.
	trigram :: `WITH scope AS MATERIALIZED (
 SELECT CASE WHEN EXISTS(SELECT 1 FROM customer_search_docs WHERE workspace<?1)
               OR EXISTS(SELECT 1 FROM customer_search_docs WHERE workspace>?1)
 THEN NOT EXISTS(SELECT 1 FROM customer_search_docs WHERE workspace=?1 LIMIT 1 OFFSET 128)
 ELSE 0 END AS scan_local
), matched AS MATERIALIZED (
 SELECT m.asset_id,m.is_company FROM scope CROSS JOIN customer_trigrams
 CROSS JOIN customer_search_docs d ON d.docid=customer_trigrams.rowid
 CROSS JOIN customer_metadata m ON m.workspace=d.workspace AND m.asset_id=d.asset_id
 WHERE NOT scope.scan_local AND customer_trigrams MATCH ('"'||replace(CAST(?4 AS TEXT),'"','""')||'"')
 AND d.workspace=?1 AND instr(m.search_text,?4)>0
 UNION ALL
 SELECT m.asset_id,m.is_company FROM scope CROSS JOIN customer_metadata m
 WHERE scope.scan_local AND m.workspace=?1 AND instr(m.search_text,?4)>0`
	hits :: `
), contacts AS MATERIALIZED (
 SELECT m.asset_id FROM matched m CROSS JOIN assets a ON a.workspace=?1 AND a.id=m.asset_id
 WHERE m.is_company=0 AND a.asset_type=?2
), candidates(id) AS (
 SELECT asset_id FROM matched WHERE is_company=1
 UNION SELECT e.target_id FROM contacts c CROSS JOIN edges e INDEXED BY edges_source WHERE e.workspace=?1 AND e.source_type=?5 AND e.source_id=c.asset_id AND e.target_type=?5 AND e.relation=?6
 UNION SELECT e.source_id FROM contacts c CROSS JOIN edges e INDEXED BY edges_target WHERE e.workspace=?1 AND e.target_type=?5 AND e.target_id=c.asset_id AND e.source_type=?5 AND e.relation=?6
), hits(id) AS (
 SELECT c.id FROM candidates c CROSS JOIN customer_metadata m ON m.workspace=?1 AND m.asset_id=c.id
 WHERE m.is_company=1 AND (?3 OR m.archived=0)
) `
	rows :: `SELECT id,1 FROM hits ORDER BY id`
	statement: cstring = scan + hits + rows
	// MATCH needs three code points and does not accept embedded NULs.
	if !numeric && strings.rune_count(query) >= 3 && !strings.contains(query, "\x00") {
		statement = trigram + hits + rows
	}
	if numeric {
		// Numeric queries can also match the decimal spelling of any company ID.
		statement = scan + hits + `SELECT asset_id,asset_id IN (SELECT id FROM hits)
 FROM customer_metadata INDEXED BY customer_company_page
 WHERE workspace=?1 AND is_company=1 AND (?3 OR archived=0) ORDER BY asset_id`
	}
	if register {
		counts: ^sql.Statement
		rc := sql.prepare_v2(store.db, "SELECT active+CASE WHEN ?2 THEN archived ELSE 0 END FROM customer_company_counts WHERE workspace=?1", -1, &counts, nil)
		if rc != sql.OK do return rc
		defer sql.finalize(counts)
		if rc = sql.bind_bytes(counts, 1, transmute([]byte)request.workspace); rc != sql.OK do return rc
		if rc = sql.bind_int64(counts, 2, req.include_archived ? 1 : 0); rc != sql.OK do return rc
		rc = sql.step(counts)
		if rc == sql.ROW {
			value := sql.column_int64(counts, 0)
			if value > i64(max(u32)) do return sql.TOOBIG
			total = u32(value)
		} else if rc != sql.DONE {return rc}
		statement = `SELECT asset_id,1 FROM customer_metadata INDEXED BY customer_company_page
 WHERE workspace=?1 AND asset_id>?2 AND is_company=1 AND (?3 OR archived=0) ORDER BY asset_id LIMIT ?4`
	}
	limit := req.limit == 0 ? CUSTOMER_READ_DEFAULT_LIMIT : min(int(req.limit), CUSTOMER_READ_MAX_LIMIT)
	rc := sql.prepare_v2(store.db, statement, -1, &s, nil)
	if rc != sql.OK do return rc
	defer sql.finalize(s)
	if rc = sql.bind_bytes(s, 1, transmute([]byte)request.workspace); rc != sql.OK do return rc
	if rc = sql.bind_int64(s, 3, req.include_archived ? 1 : 0); rc != sql.OK do return rc
	if register {
		if rc = sql.bind_id(s, 2, req.after_company_id); rc != sql.OK do return rc
		if rc = sql.bind_int64(s, 4, i64(limit + 1)); rc != sql.OK do return rc
	} else {
		if rc = sql.bind_int64(s, 2, i64(pr.AssetType.CustomerContact)); rc != sql.OK do return rc
		if rc = sql.bind_bytes(s, 4, transmute([]byte)query); rc != sql.OK do return rc
		if rc = sql.bind_int64(s, 5, i64(pr.TargetType.Asset)); rc != sql.OK do return rc
		if rc = sql.bind_int64(s, 6, i64(pr.RelationType.MemberOf)); rc != sql.OK do return rc
	}
	backing := context.allocator
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil do return sql.NOMEM
	defer virtual.arena_destroy(&arena)
	assets: [CUSTOMER_READ_MAX_LIMIT]pr.Asset
	count := 0
	msg := pr.CustomerSearchPageMessage {
		correlation_id = req.correlation_id,
		total_count = total,
	}
	size := pr.getSizeCustomerSearchPageMessage(msg)
	byte_limit := min(pr.MAX_PROTOCOL_PAYLOAD_SIZE, output.limit - size_of(db.Command_Frame))
	for {
		rc = sql.step(s); if rc == sql.DONE do break
		if rc != sql.ROW do return rc
		id, id_rc := sql.column_id(s, 0); if id_rc != sql.OK do return id_rc
		matched := sql.column_int64(s, 1) != 0
		if !matched && numeric {
			// Decimal IDs must retain their unsigned meaning above INT64_MAX.
			text := fmt.aprint(id)
			matched = strings.contains(text, query); delete(text)
		}
		if !matched do continue
		if !register {
			if msg.total_count == max(u32) do return sql.TOOBIG
			msg.total_count += 1
			if id <= req.after_company_id || msg.has_more do continue
		}
		if count == limit {msg.has_more = true; if register do break; continue}
		a: pr.Asset
		found: bool
		{
			context.allocator = virtual.arena_allocator(&arena)
			a, found, rc = sqlite_read_asset(store, request.workspace, request.actor, id, false)
		}
		if rc != sql.OK do return rc
		if !found do return sql.CORRUPT
		if pr.getSizeAssetHeader(a) > byte_limit - size {
			if count == 0 do return sqlite_command_error(output, request.opcode, req.correlation_id, "Company exceeds page byte limit")
			msg.has_more = true; if register do break; continue
		}
		assets[count] = a; count += 1; size += pr.getSizeAssetHeader(a); msg.next_company_id = id
	}
	context.allocator = backing
	msg.assets = assets[:count]
	buf, frame_rc := db.command_frame(output, size); if frame_rc != sql.OK do return frame_rc
	return pr.serializeCustomerSearchPageMessage(msg, buf) == len(buf) ? sql.OK : sql.CONSTRAINT
}
