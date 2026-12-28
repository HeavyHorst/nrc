package main

import pr "protocol"
import sql "sqlite"
import db "workspace_db"

// Copied only into the monitoring campaign's frozen test checkout. Read the
// same lane after commit (or rollback), before issuing the next command.
Monitor_Lane_Sample :: struct {
	version, lost, head, generation, token, until, receipt, receipt_gen: i64,
	open:                                                                [dynamic]u64,
	request_id:                                                          u64,
	request_generation:                                                  i64,
	response_id, response_token:                                         string,
	incidents, routes:                                                   []string,
}

monitor_lane_sample :: proc(
	store: ^db.Store,
	route: string,
	request := pr.MonitorDeliveryRequest{},
	id := "",
	token := "",
	incidents: []string = nil,
	routes: []string = nil,
) -> (
	sample: Monitor_Lane_Sample,
) {
	sample.request_id, sample.request_generation = request.id, request.generation
	sample.response_id, sample.response_token = id, token
	sample.incidents, sample.routes = incidents, routes
	loss, rc := db.monitor_delivery_loss(store, "w", 1, 1, route)
	assert(rc == sql.OK)
	sample.version, sample.lost = loss.version, loss.lost
	head, found, status := db.monitor_delivery_head(store, "w", 1, 1, route)
	assert(status == sql.OK)
	if found {
		sample.head, sample.generation = i64(head.id), head.generation
		sample.token, sample.until = head.sync_version, head.lease_until
		if head.generation > 0 {
			assert(head.actor == "checker" && (route == "ops" || head.subject == "worker"))
		}
	}
	s: ^sql.Statement
	assert(
		sql.prepare_v2(
			store.db,
			`SELECT id,generation,route,subject FROM monitor_delivery_receipts
 WHERE workspace=x'77' AND monitor_id=x'0000000000000001' AND stream=1 AND action=2 AND actor=x'636865636B6572'`,
			-1,
			&s,
			nil,
		) ==
		sql.OK,
	)
	rc = sql.step(s)
	if rc == sql.ROW {
		key, err := sql.column_id(s, 0)
		assert(err == sql.OK && string(sql.column_bytes_view(s, 2)) == route)
		assert(string(sql.column_bytes_view(s, 3)) == (route == "ops" ? "b" : "worker"))
		sample.receipt, sample.receipt_gen = i64(key), sql.column_int64(s, 1)
		rc = sql.step(s)
	}
	assert(rc == sql.DONE)
	sql.finalize(s)
	assert(
		sql.prepare_v2(
			store.db,
			`SELECT e.incident_id FROM monitor_episodes e JOIN monitor_instances i
 ON i.workspace=e.workspace AND i.id=e.instance_id WHERE e.workspace=x'77' AND i.monitor_id=x'0000000000000001'
 AND e.close_reason=0 ORDER BY e.incident_id`,
			-1,
			&s,
			nil,
		) ==
		sql.OK,
	)
	defer sql.finalize(s)
	for {
		rc = sql.step(s)
		if rc == sql.DONE do break
		assert(rc == sql.ROW)
		key, err := sql.column_id(s, 0)
		assert(err == sql.OK)
		append(&sample.open, key)
	}
	return
}
