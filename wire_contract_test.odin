package main

import "core:fmt"
import "core:os"
import "core:testing"
import pr "protocol"

// The regular matrix gives this test a fresh directory shared only with its
// client decoder tests. Files contain the NRC frame, without the WebSocket header.
wire_save :: proc(t: ^testing.T, dir: string, frame: []byte) {
	op := pr.get_opcode(frame)
	path := fmt.aprintf("%s/%d.bin", dir, u16(op))
	defer delete(path)
	testing.expect_value(t, os.write_entire_file_from_bytes(path, frame), nil)
}

@(test)
test_client_wire_contracts :: proc(t: ^testing.T) {
	dir := os.get_env_alloc("NRC_WIRE_DIR", context.allocator)
	defer delete(dir)
	if dir == "" do return
	for op, i in ([?]pr.Opcode{.S_TaskProjects, .S_TaskAssignees, .S_SliceOwners, .S_TicketAssignees, .S_CalendarPeople}) {
		label := fmt.aprintf("Größe/%v", i)
		defer delete(label)
		buf: [128]byte
		n := pr.serializeTaskProjects(
			{conv_id = 1 << 53 + 17, projects = {label, "Z"}, has_more = i % 2 == 0, correlation_id = 0xef010203 + u32(i)},
			buf[:],
			op,
		)
		if testing.expect(t, n > 0) do wire_save(t, dir, buf[:n])
	}
	replay: [16]byte
	n := pr.serializeOperationReplay(.C_DeleteEdge, 0xf123456789abcdef, 0x89abcdef, replay[:])
	if testing.expect(t, n == len(replay)) do wire_save(t, dir, replay[:])
	wire_pages(t, dir)
	wire_monitoring(t, dir)
	wire_documents(t, dir)
}
