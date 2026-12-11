package main

import pr "../../../protocol"
import "core:encoding/json"
import "core:fmt"
import "core:os"

row :: proc(fields: []any) {
	b, err := json.marshal(fields)
	assert(err == nil)
	fmt.println(string(b))
	delete(b)
}

main :: proc() {
	tasks := make([]pr.Task, pr.MAX_TASK_PAGE_SIZE)
	attachments := make([]pr.Attachment, pr.MAX_TASK_PAGE_SIZE * pr.MAX_ATTACHMENTS_PER_TASK)
	defer delete(tasks)
	defer delete(attachments)
	for path in os.args[1:] {
		frame, err := os.read_entire_file(path, context.allocator)
		assert(err == nil)
		defer delete(frame)
		p, parse_err := pr.parseTaskListPage(frame, tasks, attachments)
		if parse_err != nil {
			fmt.println("null")
			continue
		}
		row({p.conv_id, p.success, len(p.tasks), p.has_more, p.next_cursor_sort_at, p.next_cursor_task_id, p.total_count, string(p.error), p.correlation_id})
		for t in p.tasks {
			row(
				{
					t.id,
					t.conv_id,
					string(t.title),
					string(t.description),
					u8(t.status),
					t.order_index,
					string(t.assignee),
					t.priority,
					u8(t.color),
					string(t.created_by),
					t.created_at,
					t.updated_at,
					string(t.external_ref),
					t.due_at,
					t.blocked_by,
					t.completed_at,
					string(t.completed_by),
					string(t.project),
					len(t.attachments),
				},
			)
			for a in t.attachments do row({string(a.file_id), string(a.filename), a.size, string(a.mime_type), a.uploaded_at})
		}
	}
}
