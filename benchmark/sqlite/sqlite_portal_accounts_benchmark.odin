package sqlite_bench

import nrc "../.."

import "../../clock"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import pr "../../protocol"
import sql "../../sqlite"
import db "../../workspace_db"

@(test)
benchmark_sqlite_portal_accounts :: proc(t: ^testing.T) {
	enabled := os.get_env("BENCH_SQLITE_PORTAL_ACCOUNTS", context.allocator); defer delete(enabled)
	if enabled != "1" do return
	base := os.get_env("BENCH_SQLITE_DIR", context.allocator); defer delete(base)
	previous_key := nrc.portal_account_service_key
	nrc.portal_account_service_key = nrc.PORTAL_TEST_KEY
	defer nrc.portal_account_service_key = previous_key
	for n in ([3]int{1000, 10000, 100000}) {
		dir, err := os.make_directory_temp(base, "nrc-portal-benchmark-*", context.allocator)
		if !testing.expect(t, err == nil) do return
		defer {os.remove_all(dir); delete(dir)}
		name := fmt.aprintf("%s/shard.sqlite3", dir); defer delete(name)
		path := strings.clone_to_cstring(name); defer delete(path)
		store, rc := db.open(path, create = true)
		if !testing.expect_value(t, rc, sql.OK) do return
		defer db.close(&store)
		assert(db.begin(&store) == sql.OK)
		for i in 1 ..= n {
			a := sqlite_portal_bench_account(i); defer {delete(a.login); delete(a.requester)}
			assert(nrc.sqlite_chronicle_execute(&store, `INSERT INTO portal_accounts
 (workspace,id,revision,login,requester,name,company_id,contact_id,password_hash,disabled)
 VALUES(?1,?2,1,?3,?4,?5,?6,?6,?7,0)`, "bench", {u64(i), a.login, a.requester, a.name, u64(0), nrc.PORTAL_TEST_HASH}) == sql.OK)
		}
		assert(db.commit(&store) == sql.OK)
		if !sqlite_portal_bench_cases(t, &store, n) do return
	}
}

sqlite_portal_bench_account :: proc(i: int) -> pr.Portal_Account {
	return {login = fmt.aprintf("account%06d", i), requester = fmt.aprintf("person%06d@example.test", i), name = "Example", password_hash = nrc.PORTAL_TEST_HASH}
}

sqlite_portal_bench_cases :: proc(t: ^testing.T, store: ^db.Store, n: int) -> bool {
	row_id, revision := n / 2, 1
	account := sqlite_portal_bench_account(row_id); defer {delete(account.login); delete(account.requester)}
	id := fmt.aprintf("%d", row_id); defer delete(id)
	last := n
	for label in ([?]string{"list_first", "list_next", "get", "login", "mapping", "reset_password", "change_password", "disable", "enable", "import_dry_run", "import_replay", "create", "import_commit"}) {
		elapsed: i64; rounds := 0
		for elapsed < 600_000_000 {
			arena: virtual.Arena
			assert(virtual.arena_init_growing(&arena) == nil)
			defer virtual.arena_destroy(&arena)
			context.allocator = virtual.arena_allocator(&arena)
			q := pr.Portal_Account_Request{op = label}
			batch: [16]pr.Portal_Account
			request := db.Request{operation = .Command, opcode = .C_PortalAccount, workspace = "bench", subject = "bench", portal_account_admin = true, timestamp = i64(rounds + 1)}
			switch label {
			case "list_first", "list_next":
				q.op = "list"; if label == "list_next" do q.cursor = id
			case "get": q.id = id
			case "login": q.login = account.login
			case "mapping": q.requester = account.requester
			case "reset_password", "change_password", "disable", "enable":
				q.id = id
				q.if_revision = fmt.aprintf("%d", revision)
				if label == "reset_password" || label == "change_password" do q.password_hash = revision % 2 == 0 ? nrc.PORTAL_TEST_NEW_HASH : nrc.PORTAL_TEST_SELF_HASH
				if label == "change_password" do q.requester = account.requester
			case "create", "import_dry_run", "import_replay", "import_commit":
				first, count := last + 1, len(batch)
				if label == "create" {count = 1} else {q.op = "import"}
				if label == "import_replay" do first = 1
				q.dry_run = label == "import_dry_run"
				for i in 0 ..< count do batch[i] = sqlite_portal_bench_account(first + i)
				q.accounts = batch[:count]
			}
			if label == "login" || label == "mapping" || label == "change_password" {
				request.portal_account_admin = false; request.portal_account_bot = true; q.service_key = nrc.PORTAL_TEST_KEY
			}
			if label == "enable" && rounds == 0 {
				// The preceding disable samples leave this record disabled.
				assert(revision > 1)
			}
			// Reset the disabled bit before repeated toggles, outside the timer.
			if (label == "disable" || label == "enable") && rounds > 0 {
				assert(nrc.sqlite_chronicle_execute(store, "UPDATE portal_accounts SET disabled=?3 WHERE workspace=?1 AND id=?2", "bench", {u64(row_id), i64(label == "enable" ? 1 : 0)}) == sql.OK)
			}
			payload, err := json.marshal(q); assert(err == nil)
			wire := make([]byte, len(payload) + 4)
			copy(wire, payload); endian.put_u32(wire[len(payload):], .Big, 71); request.body = wire
			output := db.Command_Output{limit = pr.PORTAL_ACCOUNT_FRAME_MAX}
			defer db.destroy_command_output(&output)
			start := clock.now_monotonic()
			assert(db.begin(store) == sql.OK)
			assert(nrc.sqlite_execute_task_command(store, &request, &output) == sql.OK)
			assert(db.commit(store) == sql.OK)
			elapsed += i64(time.diff(start, clock.now_monotonic()))
			if !testing.expect(t, output.count == 1 && pr.get_opcode(output.frames[0].payload) == .S_PortalAccount) do return false
			r: pr.Portal_Account_Response
			if !testing.expect(t, json.unmarshal(output.frames[0].payload[6:], &r) == nil && r.status == "ok", fmt.aprintf("portal %s: %s", label, r.status)) do return false
			switch label {
			case "list_first", "list_next":
				offset := label == "list_first" ? 0 : row_id
				if !testing.expect(t, len(r.accounts) == pr.PORTAL_ACCOUNT_PAGE_SIZE && r.accounts[0].id == fmt.aprintf("%d", offset + 1) && r.cursor == fmt.aprintf("%d", offset + pr.PORTAL_ACCOUNT_PAGE_SIZE)) do return false
			case "get", "login", "mapping":
				if !testing.expect(t, r.account.id == id && r.account.requester == account.requester && r.account.password_hash == (label == "login" ? nrc.PORTAL_TEST_HASH : "")) do return false
			case "reset_password", "change_password", "disable", "enable":
				revision += 1
				s, rc := nrc.sqlite_chronicle_statement(store, "SELECT revision,disabled,password_hash FROM portal_accounts WHERE workspace=?1 AND id=?2", "bench", {u64(row_id)})
				assert(rc == sql.OK); defer sql.finalize(s)
				if !testing.expect(t, sql.step(s) == sql.ROW && sql.column_int64(s, 0) == i64(revision) && (sql.column_int64(s, 1) != 0) == (label == "disable")) do return false
				if q.password_hash != "" && !testing.expect(t, string(sql.column_bytes_view(s, 2)) == q.password_hash) do return false
			case "create", "import_commit", "import_replay", "import_dry_run":
				if label == "create" || label == "import_commit" do last += len(q.accounts)
				if label == "create" && !testing.expect(t, r.account.id == fmt.aprintf("%d", last) && r.account.revision == "1") do return false
				s, rc := nrc.sqlite_chronicle_statement(store, "SELECT id FROM portal_accounts WHERE workspace=?1 ORDER BY id DESC LIMIT 1", "bench", nil)
				assert(rc == sql.OK); defer sql.finalize(s)
				assert(sql.step(s) == sql.ROW)
				persisted, read_rc := sql.column_id(s, 0)
				if !testing.expect(t, read_rc == sql.OK && persisted == u64(last)) do return false
			}
			rounds += 1
		}
		fmt.printf("SQLITE_PORTAL_ACCOUNTS,%s,%d,%d,%d\n", label, n, rounds, elapsed)
	}
	return true
}
