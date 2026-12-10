package main

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"
import "core:time"
import pr "protocol"
import sql "sqlite"
import db "workspace_db"

sqlite_execute_customer_project :: proc(store: ^db.Store, request: ^db.Request, output: ^db.Command_Output) -> c.int {
	if store.read_only || sql.get_autocommit(store.db) != 0 do return sql.MISUSE
	backing := context.allocator
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil do return sql.NOMEM
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	q, correlation, err := pr.parseCustomerProjectRequest(request.body, context.allocator)
	r := pr.Customer_Project_Response {
		status = "invalid",
	}
	if err == nil {
		if rc := sqlite_customer_project_dispatch(store, request, q, &r); rc != sql.OK do return rc
	}
	data, marshal_err := json.marshal(r)
	if marshal_err != nil do return sql.ERROR
	// A row limit alone cannot bound escaped JSON. Shorten an oversized page
	// until the encoded reply, including its continuation, fits the frame.
	budget := min(pr.MAX_PROTOCOL_PAYLOAD_SIZE, output.limit - output.bytes - size_of(db.Command_Frame))
	for len(data) + 6 > budget {
		if len(r.tasks) > 1 {
			r.tasks = r.tasks[:(len(r.tasks) + 1) / 2]
			r.cursor = r.tasks[len(r.tasks) - 1].id
		} else if len(r.comments) > 1 {
			r.comments = r.comments[:(len(r.comments) + 1) / 2]
			r.cursor = r.comments[len(r.comments) - 1].id
		} else if q.op == "project_links" && len(r.links) > 1 {
			r.links = r.links[:(len(r.links) + 1) / 2]
			r.cursor = r.links[len(r.links) - 1].id
		} else if len(r.projects) > 1 {
			r.projects = r.projects[:(len(r.projects) + 1) / 2]
			r.cursor = r.projects[len(r.projects) - 1].id
		} else if len(r.groups) > 1 {
			r.groups = r.groups[:(len(r.groups) + 1) / 2]
			r.cursor = r.groups[len(r.groups) - 1].id
		} else {return sql.TOOBIG}
		data, marshal_err = json.marshal(r)
		if marshal_err != nil do return sql.ERROR
	}
	context.allocator = backing
	frame, rc := db.command_frame(output, len(data) + 6, .Requester)
	if rc != sql.OK do return rc
	if pr.writeCustomerProjectResponseFrame(data, correlation, frame) != len(frame) do return sql.ERROR
	return sql.OK
}

sqlite_customer_project_dispatch :: proc(store: ^db.Store, request: ^db.Request, q: pr.Customer_Project_Request, r: ^pr.Customer_Project_Response) -> c.int {
	w := request.workspace
	project, valid_project := pr.portal_account_id(q.project_id)
	account: u64
	if request.portal_account_bot {
		if q.op == "project_links" || q.op == "project_link" || q.op == "project_unlink" {r.status = "forbidden"; return sql.OK}
		revision: u64
		account, _ = pr.portal_account_id(q.account_id)
		revision, _ = pr.portal_account_id(q.account_revision)
		allowed, rc := sqlite_portal_write_allowed(store, request, {account, revision, q.service_key}, q.requester)
		if rc != sql.OK do return rc
		if !allowed {r.status = "forbidden"; return sql.OK}
	} else if request.subject == "" || q.service_key != "" || q.requester != "" || q.account_revision != "" {
		r.status = "forbidden"
		return sql.OK
	}
	if q.op == "attention" || q.op == "calendar" {
		if account != 0 {r.status = "forbidden"; return sql.OK}
		return sqlite_customer_project_work(store, request, q, r)
	}
	cursor, cursor_ok := pr.portal_account_id(q.cursor)
	if q.cursor != "" && !cursor_ok && q.op != "assignees" && q.op != "directory" do return sql.OK
	if account == 0 && (q.op == "list" || q.op == "create") && request.actor != "" {
		rc := sqlite_chronicle_execute(
			store,
			`INSERT INTO customer_project_people(workspace,subject,name) VALUES(?1,?2,?3) ON CONFLICT(workspace,subject) DO UPDATE SET name=excluded.name WHERE name<>excluded.name`,
			w,
			{request.subject, request.actor},
		)
		if rc != sql.OK do return rc
	}
	if q.op == "list" {
		COLUMNS :: `SELECT p.id,p.company_id,p.title,c.open_count,c.active_count,c.done_count `
		COUNTS :: ` LEFT JOIN customer_project_counts c ON (c.workspace,c.project_id)=(p.workspace,p.id) `
		query: cstring = COLUMNS + `FROM customer_projects p` + COUNTS + `WHERE p.workspace=?1 AND p.id>?2 ORDER BY p.id LIMIT 51`
		values := [?]SQLite_Projection_Value{cursor, account}
		count := 1
		if account != 0 {
			count = 2
			query =
				COLUMNS +
				`FROM customer_project_members m
 CROSS JOIN customer_projects p ON (p.workspace,p.id)=(m.workspace,m.project_id)
 JOIN portal_accounts a ON (a.workspace,a.id,a.company_id)=(m.workspace,m.account_id,p.company_id)` +
				COUNTS +
				`
 WHERE m.workspace=?1 AND m.account_id=?3 AND m.project_id>?2 ORDER BY m.project_id LIMIT 51`
		}
		stmt, rc := sqlite_chronicle_statement(store, query, w, values[:count])
		if rc != sql.OK do return rc
		defer sql.finalize(stmt)
		rows := make([]pr.Customer_Project_Row, 50)
		n := 0
		for {
			rc = sql.step(stmt)
			if rc == sql.DONE do break
			if rc != sql.ROW do return rc
			if n == len(rows) {r.cursor = rows[n - 1].id; break}
			id, id_rc := sql.column_id(stmt, 0)
			company, company_rc := sql.column_id(stmt, 1)
			if id_rc != sql.OK || company_rc != sql.OK do return sql.CORRUPT
			rows[n] = {
				fmt.aprintf("%d", id),
				fmt.aprintf("%d", company),
				strings.clone(string(sql.column_bytes_view(stmt, 2))),
				sql.column_int64(stmt, 3),
				sql.column_int64(stmt, 4),
				sql.column_int64(stmt, 5),
			}
			n += 1
		}
		r.projects = rows[:n]
		r.status = "ok"
		return sql.OK
	}
	if q.op == "create" {
		if account != 0 {r.status = "forbidden"; return sql.OK}
		company, ok := pr.portal_account_id(q.company_id)
		if !ok || !sqlite_customer_project_title(q.title) do return sql.OK
		bound, rc := sqlite_portal_account_binding(store, w, company, 0)
		if rc != sql.OK || !bound do return rc
		id, next_rc := sqlite_customer_project_next(store, w, `SELECT id FROM customer_projects WHERE workspace=?1 ORDER BY id DESC LIMIT 1`, nil)
		if next_rc != sql.OK do return next_rc
		rc = sqlite_chronicle_execute(store, `INSERT INTO customer_projects VALUES(?1,?2,?3,CAST(?4 AS TEXT))`, w, {id, company, q.title})
		if rc == sql.OK {r.status = "ok"; r.id = fmt.aprintf("%d", id)}
		return rc
	}
	if !valid_project do return sql.OK
	{
		stmt, rc := sqlite_chronicle_statement(
			store,
			`SELECT title FROM customer_projects p WHERE (p.workspace,p.id)=(?1,?2)
 AND (?3=zeroblob(8) OR EXISTS (SELECT 1 FROM customer_project_members m
 JOIN portal_accounts a ON (a.workspace,a.id)=(m.workspace,m.account_id)
 WHERE (m.workspace,m.project_id,m.account_id)=(?1,?2,?3) AND a.company_id=p.company_id))`,
			w,
			{project, account},
		)
		if rc != sql.OK do return rc
		defer sql.finalize(stmt)
		rc = sql.step(stmt)
		if rc == sql.DONE {r.status = "not_found"; return sql.OK}
		if rc != sql.ROW do return rc
		r.project_title = strings.clone(string(sql.column_bytes_view(stmt, 0)))
	}
	group: u64
	if (q.op == "tasks" || q.op == "task_create" || q.op == "task_update") && q.group_id != "" && q.group_id != "0" {
		ok: bool; group, ok = pr.portal_account_id(q.group_id); if !ok do return sql.OK
		s, rc := sqlite_chronicle_statement(
			store,
			`SELECT 1 FROM customer_project_groups WHERE (workspace,project_id,id)=(?1,?2,?3) AND title IS NOT NULL`,
			w,
			{project, group},
		); if rc != sql.OK do return rc
		defer sql.finalize(s); rc = sql.step(s); if rc == sql.DONE {r.status = "not_found"; return sql.OK}; if rc != sql.ROW do return rc
	}
	switch q.op {
	case "groups", "group_create", "group_rename", "group_delete":
		return sqlite_customer_project_groups(store, w, project, cursor, q, r)
	case "project_links", "project_link", "project_unlink":
		return sqlite_customer_project_targets(store, w, project, cursor, q, r)
	case "assignees":
		staff_after: u64
		portal_page := strings.has_prefix(q.cursor, "portal:")
		if q.cursor != "" && !portal_page {
			if !strings.has_prefix(q.cursor, "nrc:") do return sql.OK
			ok: bool; staff_after, ok = pr.portal_account_id(q.cursor[4:]); if !ok || staff_after > u64(max(i64)) do return sql.OK
		}
		portal_after: u64
		if portal_page {if len(q.cursor) != 23 do return sql.OK; ok: bool; portal_after, ok = strconv.parse_u64(q.cursor[7:], 16); if !ok do return sql.OK}
		people := make(type_of(r.people), 50); n := 0
		for is_portal in ([2]bool{false, true}) {
			if portal_page && !is_portal do continue
			query: cstring = `SELECT 'nrc:'||s.person,p.name FROM customer_project_staff s CROSS JOIN customer_project_people p ON (p.workspace,p.id)=(s.workspace,s.person) WHERE s.workspace=?1 AND s.project_id=?2 AND s.person>?3 ORDER BY s.person LIMIT 51`
			after: SQLite_Projection_Value = i64(staff_after)
			if is_portal {
				query = `SELECT 'portal:'||lower(hex(m.account_id)),a.name FROM customer_project_members m CROSS JOIN portal_accounts a ON (a.workspace,a.id)=(m.workspace,m.account_id) WHERE m.workspace=?1 AND m.project_id=?2 AND m.account_id>?3 AND a.disabled=0 AND a.company_id=(SELECT company_id FROM customer_projects WHERE workspace=?1 AND id=?2) ORDER BY m.account_id LIMIT 51`
				after = portal_after
			}
			s, rc := sqlite_chronicle_statement(store, query, w, {project, after}); if rc != sql.OK do return rc
			defer sql.finalize(s)
			for {rc = sql.step(s); if rc == sql.DONE do break; if rc != sql.ROW do return rc; if n == len(people) {r.cursor = people[n - 1].key; break}; people[n] = {strings.clone(string(sql.column_bytes_view(s, 0))), strings.clone(string(sql.column_bytes_view(s, 1)))}; n += 1}
			if r.cursor != "" do break
		}
		r.people = people[:n]; r.status = "ok"; return sql.OK
	case "directory":
		if account != 0 {r.status = "forbidden"; return sql.OK}
		query: cstring = `SELECT 'nrc:'||id AS key,name FROM customer_project_people WHERE workspace=?1 AND ?2 IS NOT NULL AND ('nrc:'||id)>CAST(?3 AS TEXT) ORDER BY key LIMIT 51`
		stmt, rc := sqlite_chronicle_statement(store, query, w, {project, q.cursor}); if rc != sql.OK do return rc
		defer sql.finalize(stmt)
		people := make(type_of(r.people), 50); n := 0
		for {rc = sql.step(stmt); if rc == sql.DONE do break; if rc != sql.ROW do return rc; if n == 50 {r.cursor = people[n - 1].key; break}; people[n] = {strings.clone(string(sql.column_bytes_view(stmt, 0))), strings.clone(string(sql.column_bytes_view(stmt, 1)))}; n += 1}
		r.people = people[:n]; r.status = "ok"; return sql.OK
	case "staff_add", "staff_remove":
		if account != 0 {r.status = "forbidden"; return sql.OK}
		if !strings.has_prefix(q.assignee, "nrc:") do return sql.OK
		person, ok := pr.portal_account_id(q.assignee[4:]); if !ok || person > u64(max(i64)) do return sql.OK
		query: cstring = `INSERT INTO customer_project_staff SELECT workspace,?2,id FROM customer_project_people WHERE workspace=?1 AND id=?3 ON CONFLICT DO UPDATE SET person=excluded.person`
		if q.op == "staff_remove" {query = `DELETE FROM customer_project_staff WHERE workspace=?1 AND project_id=?2 AND person=?3`}
		rc := sqlite_chronicle_execute(store, query, w, {project, i64(person)}); if rc != sql.OK do return rc
		changed, crc := sqlite_slice_name_migration_scalar(
			store.db,
			"SELECT changes()",
		); if crc != sql.OK do return crc; if changed > 0 do r.status = "ok"; return sql.OK
	case "grant", "revoke":
		if account != 0 {r.status = "forbidden"; return sql.OK}
		member, ok := pr.portal_account_id(q.account_id)
		if !ok do return sql.OK
		rc: c.int
		if q.op == "grant" {
			rc = sqlite_chronicle_execute(
				store,
				`INSERT INTO customer_project_members
 SELECT p.workspace,p.id,a.id FROM customer_projects p JOIN portal_accounts a
 ON a.workspace=p.workspace AND a.company_id=p.company_id AND a.disabled=0
 WHERE (p.workspace,p.id,a.id)=(?1,?2,?3) ON CONFLICT DO UPDATE SET account_id=excluded.account_id`,
				w,
				{project, member},
			)
			if rc == sql.OK {
				changed, change_rc := sqlite_slice_name_migration_scalar(store.db, "SELECT changes()")
				if change_rc != sql.OK do return change_rc
				if changed == 0 {r.status = "not_granted"; return sql.OK}
			}
		} else {
			rc = sqlite_chronicle_execute(
				store,
				`DELETE FROM customer_project_members WHERE (workspace,project_id,account_id)=(?1,?2,?3)`,
				w,
				{project, member},
			)
		}
		if rc == sql.OK do r.status = "ok"
		return rc
	case "comment_add", "comments", "links", "link", "unlink", "attach", "files":
		task, ok := pr.portal_account_id(q.task_id)
		if !ok do return sql.OK
		stmt, rc := sqlite_chronicle_statement(store, `SELECT 1 FROM customer_project_tasks WHERE (workspace,project_id,id)=(?1,?2,?3)`, w, {project, task})
		if rc != sql.OK do return rc
		defer sql.finalize(stmt)
		rc = sql.step(stmt)
		if rc == sql.DONE {r.status = "not_found"; return sql.OK}
		if rc != sql.ROW do return rc
		if q.op == "attach" {
			if !attachment_file_id_is_valid(q.file_id) || !pr.review_text_valid(q.filename, 255, true) || strings.contains_any(q.filename, "/\\\r\n") || q.size < 0 || q.size > 104857600 do return sql.OK
			rc = sqlite_chronicle_execute(
				store,
				`INSERT INTO customer_project_files SELECT ?1,?2,?3,?4,?5,?6 WHERE (SELECT count(*) FROM customer_project_files WHERE (workspace,project_id,task_id)=(?1,?2,?3))<10 ON CONFLICT DO NOTHING`,
				w,
				{project, task, q.file_id, q.filename, q.size},
			); if rc != sql.OK do return rc
			changed, crc := sqlite_slice_name_migration_scalar(
				store.db,
				"SELECT changes()",
			); if crc != sql.OK do return crc; if changed == 0 {r.status = "file_limit_or_duplicate"; return sql.OK}
		} else if q.op == "files" {
			s, src := sqlite_chronicle_statement(
				store,
				`SELECT file_id,filename,size FROM customer_project_files WHERE (workspace,project_id,task_id)=(?1,?2,?3) ORDER BY file_id`,
				w,
				{project, task},
			); if src != sql.OK do return src
			defer sql.finalize(s)
			rows := make(type_of(r.files), 10); n := 0
			for {rc = sql.step(s); if rc == sql.DONE do break; if rc != sql.ROW do return rc; if n == len(rows) do return sql.CORRUPT
				rows[n] = {
					strings.clone(string(sql.column_bytes_view(s, 0))),
					strings.clone(string(sql.column_bytes_view(s, 1))),
					sql.column_int64(s, 2),
				}; n += 1}
			r.files = rows[:n]
		} else if q.op == "links" {
			// Match DecodeTicketGroups: a malformed group anywhere invalidates the
			// entire sharing set; two overlapping groups are not transitive.
			group_peers :: proc(preview: []byte, self: u64) -> map[u64]bool {
				if !json.is_valid(preview, .JSON, true) do return nil
				v, err := json.parse(preview, .JSON, true, context.allocator)
				obj, ok := v.(json.Object)
				if err != .None || !ok do return nil
				version, vok := obj["version"].(json.Integer)
				groups, gok := obj["ticket_groups"].(json.Array)
				if !vok || version != 1 || !gok do return nil
				seen := make(map[string]bool)
				peers := make(map[u64]bool)
				for item in groups {
					g, object := item.(json.Object)
					if !object || len(g) != 3 do return nil
					id, iok := g["id"].(json.String)
					name, nok := g["name"].(json.String)
					contacts, cok := g["contact_ids"].(json.Array)
					if !iok || len(id) == 0 || len(id) > 64 || seen[id] || !nok || len(name) == 0 || len(name) > 256 || strings.trim_space(name) != name || strings.contains_any(name, "\x00\r\n") || !cok do return nil
					for ch in id {
						if !(ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= '0' && ch <= '9' || ch == '_' || ch == '-') do return nil
					}
					seen[id] = true
					members := make(map[u64]bool)
					for contact in contacts {
						text, tok := contact.(json.String)
						cid, valid := pr.portal_account_id(text)
						if !tok || !valid || members[cid] do return nil
						members[cid] = true
					}
					if members[self] {
						for cid in members do peers[cid] = true
					}
				}
				return peers
			}
			company: u64
			peers: map[u64]bool
			if account != 0 {
				a, arc := sqlite_chronicle_statement(
					store,
					`SELECT a.company_id,a.contact_id,c.preview FROM portal_accounts a JOIN assets c
 ON (c.workspace,c.id,c.asset_type)=(a.workspace,a.company_id,?3) WHERE (a.workspace,a.id)=(?1,?2) AND a.disabled=0`,
					w,
					{account, i64(pr.AssetType.CustomerCompany)},
				)
				if arc != sql.OK do return arc
				defer sql.finalize(a)
				arc = sql.step(a)
				if arc == sql.ROW {
					var_rc: c.int
					company, var_rc = sql.column_id(a, 0)
					if var_rc != sql.OK do return var_rc
					self, self_rc := sql.column_id(a, 1)
					if self_rc != sql.OK do return self_rc
					if self != 0 {
						bound, brc := sqlite_portal_account_binding(store, w, company, self)
						if brc != sql.OK do return brc
						if bound do peers = group_peers(sql.column_bytes_view(a, 2), self)
					}
				} else if arc != sql.DONE do return arc
			}
			s, src := sqlite_chronicle_statement(
				store,
				`SELECT l.kind,l.target_id,a.preview,coalesce(mapped.contact_id,zeroblob(8)),mapped.requester
 FROM customer_project_links l
 LEFT JOIN ticket_metadata t ON l.kind='ticket' AND (t.workspace,t.asset_id)=(l.workspace,l.target_id)
 LEFT JOIN assets a ON (a.workspace,a.id,a.asset_type)=(t.workspace,t.asset_id,?7)
 LEFT JOIN portal_accounts mapped ON (mapped.workspace,mapped.requester,mapped.company_id)=(t.workspace,t.requester,?6)
 WHERE (l.workspace,l.project_id,l.task_id)=(?1,?2,?3) AND (
   (a.id IS NOT NULL AND (?4=zeroblob(8) OR (a.parent_type=0 AND a.parent_id=zeroblob(8)))) OR
   (l.kind='review' AND EXISTS(SELECT 1 FROM review_runs r WHERE (r.workspace,r.id)=(l.workspace,l.target_id)
     AND (?4=zeroblob(8) OR EXISTS(SELECT 1 FROM review_participants p
       WHERE (p.workspace,p.run_id,p.source,p.identity)=(r.workspace,r.id,'portal',?5))))))
 ORDER BY l.kind,l.target_id`,
				w,
				{project, task, account, q.requester, company, i64(pr.AssetType.Ticket)},
			)
			if src != sql.OK do return src
			defer sql.finalize(s)
			rows := make(type_of(r.links), 32); n := 0
			for {rc = sql.step(s); if rc == sql.DONE do break; if rc != sql.ROW do return rc; if n == len(rows) do return sql.CORRUPT
				if account != 0 && string(sql.column_bytes_view(s, 0)) == "ticket" {
					preview := sql.column_bytes_view(s, 2)
					v: struct {
						version:        int `json:"version"`,
						title:          string `json:"title"`,
						requester:      string `json:"requester"`,
						requester_name: string `json:"requester_name"`,
						status:         string `json:"status"`,
						company_id:     string `json:"company_id"`,
						contact_id:     string `json:"contact_id"`,
						category:       string `json:"category"`,
						assignee:       string `json:"assignee"`,
					}
					if !json.is_valid(preview, .JSON, true) || json.unmarshal(preview, &v, spec = .JSON) != nil || v.version != 1 do continue
					switch v.status {
					case "open", "in_progress", "waiting_customer", "resolved", "closed":
					case:
						continue
					}
					if v.requester != q.requester {
						cid, valid := pr.portal_account_id(v.company_id)
						if !valid || cid != company || len(peers) == 0 do continue
						contact, _ := pr.portal_account_id(v.contact_id)
						if v.contact_id == "" && v.requester != "" && v.requester == string(sql.column_bytes_view(s, 4)) {
							contact, rc = sql.column_id(s, 3)
							if rc != sql.OK do return rc
						}
						if !peers[contact] do continue
						bound, brc := sqlite_portal_account_binding(store, w, company, contact)
						if brc != sql.OK do return brc
						if !bound do continue
					}
				}
				id, irc := sql.column_id(s, 1); if irc != sql.OK do return irc
				rows[n] = {
					kind = strings.clone(string(sql.column_bytes_view(s, 0))),
					id   = fmt.aprintf("%d", id),
				}; n += 1}
			r.links = rows[:n]
		} else if q.op == "link" || q.op == "unlink" {
			if account != 0 {r.status = "forbidden"; return sql.OK}
			target, valid := pr.portal_account_id(q.target_id); if !valid || (q.kind != "ticket" && q.kind != "review") do return sql.OK
			query: cstring = `DELETE FROM customer_project_links WHERE (workspace,project_id,task_id,kind,target_id)=(?1,?2,?3,CAST(?4 AS TEXT),?5)`
			if q.op ==
			   "link" {query = `INSERT INTO customer_project_links SELECT ?1,?2,?3,CAST(?4 AS TEXT),?5 WHERE (SELECT count(*) FROM customer_project_links WHERE (workspace,project_id,task_id)=(?1,?2,?3))<32 AND ((CAST(?4 AS TEXT)='ticket' AND EXISTS(SELECT 1 FROM ticket_metadata WHERE (workspace,asset_id)=(?1,?5))) OR (CAST(?4 AS TEXT)='review' AND EXISTS(SELECT 1 FROM review_runs WHERE (workspace,id)=(?1,?5)))) ON CONFLICT DO NOTHING`}
			rc = sqlite_chronicle_execute(store, query, w, {project, task, q.kind, target}); if rc != sql.OK do return rc
			if q.op ==
			   "link" {changed, crc := sqlite_slice_name_migration_scalar(store.db, "SELECT changes()"); if crc != sql.OK do return crc; if changed == 0 {r.status = "not_linked"; return sql.OK}}
		} else if q.op == "comment_add" {
			if !pr.review_text_valid(q.description, 4096, true) || strings.trim_space(q.description) == "" do return sql.OK
			id, next_rc := sqlite_customer_project_next(
				store,
				w,
				`SELECT id FROM customer_project_comments WHERE (workspace,project_id,task_id)=(?1,?2,?3) ORDER BY id DESC LIMIT 1`,
				{project, task},
			)
			if next_rc != sql.OK do return next_rc
			author := account == 0 ? request.actor : q.requester
			rc = sqlite_chronicle_execute(
				store,
				`INSERT INTO customer_project_comments VALUES(?1,?2,?3,?4,CAST(?5 AS TEXT),CAST(?6 AS TEXT),?7,
 (SELECT CASE WHEN staff_subject=?7 THEN previous_other ELSE id END FROM customer_project_comments WHERE (workspace,project_id,task_id)=(?1,?2,?3) ORDER BY id DESC LIMIT 1))`,
				w,
				{project, task, id, author, q.description, account == 0 ? request.subject : ""},
			)
			if rc != sql.OK do return rc
			r.id = fmt.aprintf("%d", id)
		} else {
			s, src := sqlite_chronicle_statement(
				store,
				`SELECT id,author,body FROM customer_project_comments WHERE (workspace,project_id,task_id)=(?1,?2,?3) AND id>?4 ORDER BY id LIMIT 21`,
				w,
				{project, task, cursor},
			)
			if src != sql.OK do return src
			defer sql.finalize(s)
			rows := make(type_of(r.comments), 20); n := 0
			for {rc = sql.step(s); if rc == sql.DONE do break; if rc != sql.ROW do return rc
				if n == len(rows) {r.cursor = rows[n - 1].id; break}
				id, irc := sql.column_id(s, 0); if irc != sql.OK do return irc
				rows[n] = {
					fmt.aprintf("%d", id),
					strings.clone(string(sql.column_bytes_view(s, 1))),
					strings.clone(string(sql.column_bytes_view(s, 2))),
				}; n += 1
			}
			r.comments = rows[:n]
		}
		r.status = "ok"
	case "tasks", "task_get":
		TASK_COLUMNS :: `SELECT id,revision,title,description,status,urgent,tags,assignee,due_date,group_id FROM customer_project_tasks `
		SCOPE :: `WHERE (workspace,project_id)=(?1,?2)`
		query: cstring = TASK_COLUMNS + SCOPE + ` AND id>?3 ORDER BY id LIMIT 21`
		if q.urgent_only do query = TASK_COLUMNS + `INDEXED BY customer_project_urgent ` + SCOPE + ` AND urgent=1 AND id>?3 ORDER BY id LIMIT 21`
		nargs := 2
		if q.op == "tasks" && q.group_id != "" {
			nargs = 3
			query = TASK_COLUMNS + SCOPE + ` AND group_id=?4 AND id>?3 ORDER BY id LIMIT 21`
			if q.urgent_only do query = TASK_COLUMNS + `INDEXED BY project_group_urgent ` + SCOPE + ` AND group_id=?4 AND urgent=1 AND id>?3 ORDER BY id LIMIT 21`
		}
		if q.op == "tasks" && q.assignee != "" {
			ASSIGNED :: TASK_COLUMNS + `INDEXED BY customer_project_assigned ` + SCOPE
			FILTER :: ` AND assignee=CAST(?5 AS TEXT) AND id>?3`
			PAGE :: ` ORDER BY id LIMIT 21`
			query = ASSIGNED + FILTER + PAGE
			if q.urgent_only do query = ASSIGNED + FILTER + ` AND urgent=1` + PAGE
			if q.group_id != "" {
				query = ASSIGNED + FILTER + ` AND group_id=?4` + PAGE
				if q.urgent_only do query = ASSIGNED + FILTER + ` AND group_id=?4 AND urgent=1` + PAGE
			}
			nargs = 4
		}
		if q.op == "task_get" {
			ok: bool
			cursor, ok = pr.portal_account_id(q.task_id)
			if !ok do return sql.OK
			query = TASK_COLUMNS + SCOPE + ` AND id=?3`
		}
		values := [?]SQLite_Projection_Value{project, cursor, group, q.assignee}
		stmt, rc := sqlite_chronicle_statement(store, query, w, values[:nargs])
		if rc != sql.OK do return rc
		defer sql.finalize(stmt)
		rows := make([]pr.Customer_Project_Task, 20)
		n := 0
		for {
			rc = sql.step(stmt)
			if rc == sql.DONE do break
			if rc != sql.ROW do return rc
			if n == len(rows) {r.cursor = rows[n - 1].id; break}
			id, id_rc := sql.column_id(stmt, 0)
			if id_rc != sql.OK do return id_rc
			group_id, grc := sql.column_id(stmt, 9); if grc != sql.OK do return grc
			rows[n] = {
				fmt.aprintf("%d", id),
				fmt.aprintf("%d", sql.column_int64(stmt, 1)),
				strings.clone(string(sql.column_bytes_view(stmt, 2))),
				strings.clone(string(sql.column_bytes_view(stmt, 3))),
				int(sql.column_int64(stmt, 4)),
				sql.column_int64(stmt, 5) != 0,
				nil,
				strings.clone(string(sql.column_bytes_view(stmt, 7))),
				strings.clone(string(sql.column_bytes_view(stmt, 8))),
				fmt.aprintf("%d", group_id),
			}
			if json.unmarshal(sql.column_bytes_view(stmt, 6), &rows[n].tags, spec = .JSON) != nil do return sql.CORRUPT
			n += 1
		}
		r.tasks = rows[:n]
		if account != 0 && n > 0 {
			// Resolve labels for this portal page only. Each lookup uses the group's or member's key.
			s, src := sqlite_chronicle_statement(
				store,
				`SELECT g.title,g.open_count,g.active_count,g.done_count,coalesce(u.name,a.name)
 FROM customer_projects p
 LEFT JOIN customer_project_groups g ON (g.workspace,g.project_id,g.id)=(p.workspace,p.id,?3)
 LEFT JOIN customer_project_staff f ON (f.workspace,f.project_id,f.person)=(p.workspace,p.id,CAST(substr(?4,5) AS INTEGER)) AND CAST(?4 AS TEXT) LIKE 'nrc:%'
 LEFT JOIN customer_project_people u ON (u.workspace,u.id)=(f.workspace,f.person)
 LEFT JOIN customer_project_members m ON (m.workspace,m.project_id,m.account_id)=(p.workspace,p.id,?5)
 LEFT JOIN portal_accounts a ON (a.workspace,a.id,a.company_id)=(m.workspace,m.account_id,p.company_id) AND a.disabled=0
 WHERE (p.workspace,p.id)=(?1,?2)`,
				w,
				{project},
			)
			if src != sql.OK do return src
			defer sql.finalize(s)
			groups := make(type_of(r.groups), n); people := make(type_of(r.people), n)
			ng, np := 0, 0
			for row in r.tasks {
				gid, _ := pr.portal_account_id(row.group_id)
				sql.reset(s)
				if rc = sql.bind_id(s, 3, gid); rc != sql.OK do return rc
				if rc = sql.bind_bytes(s, 4, transmute([]byte)row.assignee); rc != sql.OK do return rc
				member: u64; if strings.has_prefix(row.assignee, "portal:") {member, _ = strconv.parse_u64(row.assignee[7:], 16)}
				if rc = sql.bind_id(s, 5, member); rc != sql.OK do return rc
				rc = sql.step(s); if rc != sql.ROW do return rc
				if title := string(sql.column_bytes_view(s, 0)); title != "" {
					seen := false; for g in groups[:ng] {if g.id == row.group_id {seen = true; break}}
					if !seen {groups[ng] = {row.group_id, strings.clone(title), sql.column_int64(s, 1), sql.column_int64(s, 2), sql.column_int64(s, 3)}; ng += 1}
				}
				if name := string(sql.column_bytes_view(s, 4)); name != "" {
					seen := false; for person in people[:np] {if person.key == row.assignee {seen = true; break}}
					if !seen {people[np] = {row.assignee, strings.clone(name)}; np += 1}
				}
			}
			r.groups, r.people = groups[:ng], people[:np]
		}
		r.status = q.op == "task_get" && n == 0 ? "not_found" : "ok"
	case "task_create", "task_update":
		if !pr.review_text_valid(q.assignee, 128, false) do return sql.OK
		if q.assignee != "" {
			stmt, rc := sqlite_chronicle_statement(
				store,
				`SELECT 1 FROM customer_project_choices WHERE workspace=?1 AND project_id=?2 AND key=CAST(?3 AS TEXT)`,
				w,
				{project, q.assignee},
			); if rc != sql.OK do return rc
			defer sql.finalize(stmt); rc = sql.step(stmt); if rc == sql.DONE do return sql.OK; if rc != sql.ROW do return rc
		}
		if q.due_date != "" && !sqlite_project_day(q.due_date) do return sql.OK
		if len(q.tags) > 12 do return sql.OK
		for tag, i in q.tags {
			if !pr.review_text_valid(tag, 48, true) || strings.trim_space(tag) != tag || strings.contains(tag, ",") do return sql.OK
			for prev in q.tags[:i] {if prev == tag do return sql.OK}
		}
		tags := "[]"
		if len(q.tags) > 0 {
			encoded, err := json.marshal(q.tags)
			if err != nil do return sql.ERROR
			tags = string(encoded)
		}
		if !sqlite_customer_project_title(q.title) || !pr.review_text_valid(q.description, 4096, false) || q.status < 0 || q.status > 2 do return sql.OK
		rc: c.int
		task: u64
		if q.op == "task_create" {
			task, rc = sqlite_customer_project_next(
				store,
				w,
				`SELECT id FROM customer_project_tasks
 WHERE (workspace,project_id)=(?1,?2) ORDER BY id DESC LIMIT 1`,
				{project},
			)
			if rc != sql.OK do return rc
			rc = sqlite_chronicle_execute(
				store,
				`INSERT INTO customer_project_tasks VALUES(?1,?2,?3,1,CAST(?4 AS TEXT),CAST(?5 AS TEXT),0,?6,CAST(?7 AS TEXT),CAST(?8 AS TEXT),CAST(?9 AS TEXT),?10)`,
				w,
				{project, task, q.title, q.description, i64(q.urgent), tags, q.assignee, q.due_date, group},
			)
		} else {
			valid: bool
			task, valid = pr.portal_account_id(q.task_id)
			revision, ok := pr.portal_account_id(q.if_revision)
			if !valid || !ok || revision >= u64(max(i64)) do return sql.OK
			rc = sqlite_chronicle_execute(
				store,
				`UPDATE customer_project_tasks SET revision=revision+1,title=CAST(?4 AS TEXT),description=CAST(?5 AS TEXT),status=?6,urgent=?7,tags=CAST(?9 AS TEXT),assignee=CAST(?10 AS TEXT),due_date=CAST(?11 AS TEXT),group_id=CASE WHEN ?12 THEN ?13 ELSE group_id END
 WHERE (workspace,project_id,id,revision)=(?1,?2,?3,?8)`,
				w,
				{
					project,
					task,
					q.title,
					q.description,
					i64(q.status),
					i64(q.urgent),
					i64(revision),
					tags,
					q.assignee,
					q.due_date,
					i64(q.group_id != ""),
					group,
				},
			)
			if rc == sql.OK {
				changed, change_rc := sqlite_slice_name_migration_scalar(store.db, "SELECT changes()")
				if change_rc != sql.OK do return change_rc
				if changed == 0 {r.status = "conflict"; return sql.OK}
			}
		}
		if rc != sql.OK do return rc
		r.status = "ok"
		r.id = fmt.aprintf("%d", task)
	}
	return sql.OK
}

sqlite_customer_project_title :: proc(text: string) -> bool {
	return pr.review_text_valid(text, 256, true) && strings.trim_space(text) == text
}

sqlite_project_day :: proc(day: string) -> bool {
	if len(day) != 10 do return false
	_, _, _, n := time.rfc3339_to_components(fmt.aprintf("%sT00:00:00Z", day)); return n == 20
}

sqlite_customer_project_work :: proc(store: ^db.Store, request: ^db.Request, q: pr.Customer_Project_Request, r: ^pr.Customer_Project_Response) -> c.int {
	project, task: u64
	day := ""
	if q.cursor != "" {
		parts := strings.split(q.cursor, "/"); if len(parts) != 3 do return sql.OK
		ok: bool; project, ok = pr.portal_account_id(parts[1]); if !ok do return sql.OK
		task, ok = pr.portal_account_id(parts[2]); if !ok do return sql.OK
		day = parts[0]
		if q.op == "attention" && day != "0" || q.op == "calendar" && (!sqlite_project_day(day) || day < q.start_day || day >= q.end_day) do return sql.OK
	}
	query: cstring = `SELECT t.project_id,p.title,t.id,t.title,t.due_date,u.name,t.urgent,t.status,1,
 (SELECT CASE WHEN c.staff_subject=?2 THEN c.previous_other ELSE c.id END FROM customer_project_comments c WHERE (c.workspace,c.project_id,c.task_id)=(t.workspace,t.project_id,t.id) ORDER BY c.id DESC LIMIT 1)
 FROM customer_project_people u CROSS JOIN customer_project_tasks t INDEXED BY customer_project_assigned ON t.workspace=u.workspace AND t.assignee='nrc:'||u.id
 JOIN customer_project_staff s ON (s.workspace,s.project_id,s.person)=(t.workspace,t.project_id,u.id)
 JOIN customer_projects p ON (p.workspace,p.id)=(t.workspace,t.project_id)
 WHERE (u.workspace,u.subject)=(?1,?2) AND (t.project_id,t.id)>(?3,?4) ORDER BY t.project_id,t.id LIMIT 21`
	values := [?]SQLite_Projection_Value{request.subject, project, task, day, q.start_day, q.end_day}
	nargs := 3
	if q.op == "calendar" {
		if !sqlite_project_day(q.start_day) || !sqlite_project_day(q.end_day) || q.start_day >= q.end_day do return sql.OK
		nargs = 6
		query = `SELECT t.project_id,p.title,t.id,t.title,t.due_date,coalesce(u.name,a.name),t.urgent,t.status,u.subject=?2,NULL
 FROM customer_project_tasks t INDEXED BY customer_project_deadlines CROSS JOIN customer_projects p ON (p.workspace,p.id)=(t.workspace,t.project_id)
 LEFT JOIN customer_project_staff s ON (s.workspace,s.project_id,s.person)=(t.workspace,t.project_id,CAST(substr(t.assignee,5) AS INTEGER)) AND t.assignee LIKE 'nrc:%'
 LEFT JOIN customer_project_people u ON (u.workspace,u.id)=(s.workspace,s.person)
 LEFT JOIN customer_project_members m INDEXED BY customer_project_member_key ON (m.workspace,m.project_id,'portal:'||lower(hex(m.account_id)))=(t.workspace,t.project_id,t.assignee)
 LEFT JOIN portal_accounts a ON (a.workspace,a.id,a.company_id)=(m.workspace,m.account_id,p.company_id) AND a.disabled=0
 WHERE t.workspace=?1 AND t.status<2 AND t.due_date!='' AND t.due_date<CAST(?7 AS TEXT)
 AND (t.due_date,t.project_id,t.id)>(max(CAST(?5 AS TEXT),CAST(?6 AS TEXT)),?3,?4) ORDER BY t.due_date,t.project_id,t.id LIMIT 21`
	}
	s, rc := sqlite_chronicle_statement(store, query, request.workspace, values[:nargs]); if rc != sql.OK do return rc
	defer sql.finalize(s)
	rows := make(type_of(r.work), 20); n := 0
	for {
		rc = sql.step(s); if rc == sql.DONE do break; if rc != sql.ROW do return rc
		if n == len(rows) {last := rows[n - 1]; r.cursor = fmt.aprintf("%s/%s/%s", q.op == "calendar" ? last.due_date : "0", last.project_id, last.id); break}
		pid, a := sql.column_id(s, 0); id, b := sql.column_id(s, 2); if a != sql.OK || b != sql.OK do return sql.CORRUPT
		row := &rows[n]; n += 1; row.project_id = fmt.aprintf("%d", pid); row.id = fmt.aprintf("%d", id)
		row.project_title = strings.clone(
			string(sql.column_bytes_view(s, 1)),
		); row.title = strings.clone(string(sql.column_bytes_view(s, 3))); row.due_date = strings.clone(string(sql.column_bytes_view(s, 4))); row.person = strings.clone(string(sql.column_bytes_view(s, 5)))
		row.urgent = sql.column_int64(s, 6) != 0; row.done = sql.column_int64(s, 7) == 2; row.mine = sql.column_int64(s, 8) != 0
		if len(sql.column_bytes_view(s, 9)) != 0 {last, e := sql.column_id(s, 9); if e != sql.OK do return e; row.last_comment = fmt.aprintf("%d", last)}
	}
	r.work = rows[:n]; r.status = "ok"; return sql.OK
}

sqlite_customer_project_next :: proc(store: ^db.Store, workspace: string, query: cstring, values: []SQLite_Projection_Value) -> (u64, c.int) {
	stmt, rc := sqlite_chronicle_statement(store, query, workspace, values)
	if rc != sql.OK do return 0, rc
	defer sql.finalize(stmt)
	rc = sql.step(stmt)
	if rc == sql.DONE do return 1, sql.OK
	if rc != sql.ROW do return 0, rc
	last, id_rc := sql.column_id(stmt, 0)
	if id_rc != sql.OK do return 0, id_rc
	if last == max(u64) do return 0, sql.FULL
	return last + 1, sql.OK
}
