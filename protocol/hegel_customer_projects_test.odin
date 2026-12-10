package protocol

import hgl "../hegel"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:testing"

@(test)
test_hegel_customer_project_wire :: proc(t: ^testing.T) {
	if !hgl.can_run() do return
	result, err := hgl.run(prop_customer_project_wire, nil, {test_cases = 100})
	testing.expectf(t, err == nil, "customer project wire: %v %v", err, result.interesting_test_cases)
}

prop_customer_project_wire :: proc(tc: ^hgl.Test_Case, _: rawptr) -> hgl.Body_Result {
	seed, res, ok := draw_i64_or_result(tc, 0, i64(max(u32)), "project correlation")
	if !ok do return res
	status, status_res, status_ok := draw_i64_or_result(tc, 0, 2, "task status")
	if !status_ok do return status_res
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil do return hgl.interesting("allocate project wire arena")
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	id := fmt.aprintf("%d", u64(1) << 53 + u64(seed))
	// Independently construct a client request, including JSON escapes that must be decoded.
	payload := fmt.aprintf(
		"%s%s%s%d%s",
		`{"op":"task_update","project_id":"`,
		id,
		`","task_id":"42","if_revision":"3","title":"\"α\"\n","status":`,
		status,
		`,"tags":["a\\b"]}`,
	)
	body: [MAX_CUSTOMER_PROJECT_REQUEST_BYTES + 5]byte
	copy(body[:], transmute([]byte)payload)
	for &b in body[len(payload):] do b = ' '
	for length in ([3]int{len(payload), MAX_CUSTOMER_PROJECT_REQUEST_BYTES, MAX_CUSTOMER_PROJECT_REQUEST_BYTES + 1}) {
		endian.put_u32(body[length:], .Big, u32(seed))
		q, correlation, err := parseCustomerProjectRequest(body[:length + 4], context.allocator)
		if correlation != u32(seed) do return hgl.interesting("project request correlation")
		if length > MAX_CUSTOMER_PROJECT_REQUEST_BYTES {
			if err != .ContentLengthExceedsMax do return hgl.interesting("project request oversized")
		} else if err != nil ||
		   q.op != "task_update" ||
		   q.project_id != id ||
		   q.task_id != "42" ||
		   q.if_revision != "3" ||
		   q.title != "\"α\"\n" ||
		   q.status != int(status) ||
		   len(q.tags) != 1 ||
		   q.tags[0] != "a\\b" {
			return hgl.interesting(fmt.tprintf("project request fields: length=%d err=%v got=%v payload=%s", length, err, q, payload))
		}
		for &b in body[length:length + 4] do b = ' '
	}
	response := Customer_Project_Response {
		status = "ok",
		cursor = id,
		tasks  = {{id = id, revision = "3", title = "\"α\"\n", tags = {"a\\b"}, status = int(status)}},
	}
	data, je := json.marshal(response)
	if je != nil do return hgl.interesting("marshal project response")
	n := writeCustomerProjectResponseFrame(data, u32(seed), body[:len(data) + 6])
	if n != len(data) + 6 || writeCustomerProjectResponseFrame(data, u32(seed), body[:n - 1]) != 0 || get_opcode(body[:n]) != .S_CustomerProject do return hgl.interesting("project response frame size or opcode")
	corr, _ := endian.get_u32(body[2:], .Big)
	decoded: Customer_Project_Response
	if corr != u32(seed) || json.unmarshal(body[6:n], &decoded, spec = .JSON) != nil || decoded.status != "ok" || decoded.cursor != id || len(decoded.tasks) != 1 do return hgl.interesting("project response register")
	task := decoded.tasks[0]
	if task.id != id || task.revision != "3" || task.title != "\"α\"\n" || task.status != int(status) || len(task.tags) != 1 || task.tags[0] != "a\\b" do return hgl.interesting("project response task fields")
	return hgl.valid()
}
