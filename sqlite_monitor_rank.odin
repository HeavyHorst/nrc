package main

import "core:c"
import "core:fmt"
import "core:strings"
import pr "protocol"
import sql "sqlite"
import db "workspace_db"

// Rebuild once after all source writes to this monitor. At time zero the
// instance rank is static except failing (1), which expires at its last sighting.
SQLITE_MONITOR_RANK_REFRESH :: MONITOR_STATUS_CFG + ` AND a.id=?2
), facts AS (
 SELECT c.*,min(CASE WHEN i.id IS NOT NULL THEN nullif(` + MONITOR_INSTANCE_RANK + `,1) END) base,
 min(CASE WHEN i.retired=0 AND i.paused=0 AND i.incident_open=0 AND i.freshness!=0
 AND i.observation NOT IN (3,4) AND i.has_value=1 THEN i.seen_at+c.stale END) first_stale,
 max(CASE WHEN i.retired=0 AND i.paused=0 AND i.incident_open=0 AND i.freshness!=0
 AND i.observation=1 AND i.has_value=1 THEN i.seen_at+c.stale END) failure_end,
 CASE WHEN c.run_at>0 THEN c.run_at+c.stale END run_end
 FROM cfg c LEFT JOIN monitor_instances i ON i.workspace=?1 AND unlikely(i.monitor_id=c.id) GROUP BY c.id
), boundaries(t) AS (
 VALUES(0) UNION SELECT first_stale FROM facts UNION SELECT failure_end FROM facts UNION SELECT run_end FROM facts
), evaluated AS (
 SELECT t,CASE WHEN NOT enabled THEN 7 WHEN base=0 THEN 0 WHEN run_revision!=revision THEN 4
 WHEN run_failed THEN 2 WHEN t>=run_end THEN 3 WHEN t<failure_end THEN 1 WHEN base=2 THEN 2
 WHEN t>=first_stale THEN 3 ELSE coalesce(nullif(base,8),4) END rank
 FROM facts CROSS JOIN boundaries WHERE typeof(t)='integer'
), changes AS (
 SELECT *,lag(rank) OVER(ORDER BY t) previous FROM evaluated
)
INSERT INTO monitor_rank_intervals SELECT ?1,rank,?2,t,lead(t) OVER(ORDER BY t)
 FROM changes WHERE rank IS NOT previous`

sqlite_refresh_monitor_rank :: proc(store: ^db.Store, workspace: string, id: u64) -> c.int {
	asset := pr.Asset{asset_id = id}
	if rc := sqlite_projection_write(store, "DELETE FROM monitor_rank_intervals WHERE workspace=?1 AND id=?2", workspace, &asset, nil); rc != sql.OK do return rc
	if rc := sqlite_projection_write(store, SQLITE_MONITOR_RANK_REFRESH, workspace, &asset, {i64(0), i64(0), i64(0), i64(0), i64(0), i64(pr.AssetType.Monitor)}); rc != sql.OK do return rc
	return sqlite_projection_write(store, "DELETE FROM monitor_rank_backfill WHERE workspace=?1 AND id=?2", workspace, &asset, nil)
}

sqlite_monitor_rank_backfill :: proc(store: ^db.Store) -> c.int {
	// The maintenance command owns the arena and writer transaction. Copy a
	// bounded page before deleting from the queue through the refresh path.
	rows: [16]struct {workspace: string, id: u64}
	count := 0
	{
		s: ^sql.Statement
		rc := sql.prepare_v2(store.db, "SELECT workspace,id FROM monitor_rank_backfill ORDER BY workspace,id LIMIT 16", -1, &s, nil)
		if rc != sql.OK do return rc
		defer sql.finalize(s)
		for {
			rc = sql.step(s); if rc == sql.DONE do break
			if rc != sql.ROW do return rc
			rows[count].workspace = strings.clone(string(sql.column_bytes_view(s, 0)))
			if rows[count].id, rc = sql.column_id(s, 1); rc != sql.OK do return rc
			count += 1
		}
	}
	for row in rows[:count] {
		if rc := sqlite_refresh_monitor_rank(store, row.workspace, row.id); rc != sql.OK do return rc
	}
	return sql.OK
}

sqlite_monitor_rank_page_sql :: proc(state: int) -> string {
	lo, hi := 0, 7
	switch state {
	case 1: hi = 5
	case 2: lo, hi = 6, 6
	case 3: lo = 7
	}
	// Start one rank before the first eligible rank. Seek one ID at a time,
	// advancing ranks only on NULL (exhausted). Each non-NULL ID consumes one
	// slot, including lookahead; the final slot stops the walk before any
	// more probes. Picks and exact counts still share one statement snapshot.
	query := fmt.aprintf(`WITH RECURSIVE walk(id,rank,remaining) AS (
 SELECT NULL,max(%d,?5)-1,?6
 UNION ALL
 SELECT CASE WHEN EXISTS(SELECT 1 FROM monitor_rank_intervals INDEXED BY monitor_rank_start
 WHERE workspace=?1 AND rank=w.rank+(w.id IS NULL) AND since<=?3)
 THEN (SELECT p.id FROM monitor_rank_intervals p
 WHERE p.workspace=?1 AND p.rank=w.rank+(w.id IS NULL)
 AND p.id>coalesce(w.id,CASE WHEN w.rank+1=?5 THEN ?4 ELSE zeroblob(8) END)
 AND p.since<=?3 AND (p.until IS NULL OR p.until>?3)
 AND (length(?10)=0 OR p.id=?11 OR EXISTS(SELECT 1 FROM assets a WHERE a.workspace=?1 AND a.id=p.id
 AND instr(lower(json_extract(CAST(a.preview AS TEXT),'$.name')),lower(CAST(?10 AS TEXT)))>0))
 ORDER BY p.id LIMIT 1) END, w.rank+(w.id IS NULL), w.remaining-(w.id IS NOT NULL)
 FROM walk w WHERE w.remaining>(w.id IS NOT NULL) AND w.rank+(w.id IS NULL)<=%d
), picked AS MATERIALIZED (SELECT id,rank FROM walk WHERE id IS NOT NULL), cfg AS MATERIALIZED (`, lo, hi)
	return fmt.aprint(query, MONITOR_STATUS_CFG[len("WITH cfg AS ("):], ` AND a.id IN (SELECT id FROM picked)
), ranked AS MATERIALIZED (
 SELECT c.id,CASE WHEN i.id IS NOT NULL THEN ` + MONITOR_INSTANCE_RANK + ` END rank
 FROM cfg c LEFT JOIN monitor_instances i ON i.workspace=?1 AND unlikely(i.monitor_id=c.id)
), counts AS (
 SELECT id,count(CASE WHEN rank=0 THEN 1 END) n0,count(CASE WHEN rank=1 THEN 1 END) n1,
 count(CASE WHEN rank=2 THEN 1 END) n2,count(CASE WHEN rank=3 THEN 1 END) n3,
 count(CASE WHEN rank=4 THEN 1 END) n4,count(CASE WHEN rank=5 THEN 1 END) n5,
 count(CASE WHEN rank=6 THEN 1 END) n6,count(CASE WHEN rank=7 THEN 1 END) n7,count(CASE WHEN rank=8 THEN 1 END) n8
 FROM ranked GROUP BY id
) SELECT p.id,p.rank,c.name,c.revision,c.run_sequence,c.run_at,n0,n1,n2,n3,n4,n5,n6,n7,n8
 FROM picked p JOIN cfg c ON c.id=p.id JOIN counts n ON n.id=p.id ORDER BY p.rank,p.id`)
}
