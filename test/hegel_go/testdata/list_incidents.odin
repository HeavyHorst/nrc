package main

import pr "../../../protocol"
import "core:bytes"
import "core:fmt"
import "core:os"

main :: proc() {
	for path in os.args[1:] {
		frame, e := os.read_entire_file(path, context.allocator)
		assert(e == nil)
		defer delete(frame)
		assert(pr.get_opcode(frame) == .C_ListIncidents)
		r, err := pr.parseListIncidentsRequest(frame[2:])
		if err != nil {
			fmt.println("invalid")
			continue
		}
		buf: [24]byte
		n := pr.serializeListIncidentsRequest(r, buf[:])
		assert(n == len(frame) && bytes.equal(buf[:n], frame))
		fmt.printf("%d %d %d %d %d\n", r.correlation_id, r.cursor_opened_at, r.cursor_id, r.limit, r.cursor_priority)
	}
}
