package main

import (
	"errors"
	"fmt"
	"strconv"
	"strings"

	"github.com/heavyhorst/nrc/cli/pkg/conn"
	"github.com/heavyhorst/nrc/cli/pkg/output"
	"github.com/heavyhorst/nrc/cli/pkg/upload"
	p "github.com/heavyhorst/nrc/protocol-go"
	"github.com/spf13/cobra"
)

func init() {
	root := &cobra.Command{Use: "project", Short: "Manage shared customer projects (separate from internal tasks)"}
	tasks := &cobra.Command{Use: "task", Short: "Work on shared project tasks"}
	groups := &cobra.Command{Use: "group", Short: "Organize tasks in a shared project"}
	for _, spec := range []struct {
		parent        *cobra.Command
		use, op, help string
		args          int
	}{
		{root, "list", "list", "List customer projects", 0}, {root, "create <company-id> <title>", "create", "Create a project for a customer company", 2},
		{groups, "list <project-id>", "groups", "List groups and their task counts", 1}, {groups, "create <project-id> <title>", "group_create", "Create a task group", 2},
		{groups, "rename <project-id> <group-id> <title>", "group_rename", "Rename a task group", 3}, {groups, "delete <project-id> <group-id>", "group_delete", "Delete a group and keep its tasks ungrouped", 2},
		{root, "links <project-id> <ticket|review>", "project_links", "List direct and task-linked records", 2},
		{root, "link <project-id> <ticket|review> <target-id>", "project_link", "Link a record directly without changing access", 3},
		{root, "unlink <project-id> <ticket|review> <target-id>", "project_unlink", "Remove only the direct project link", 3},
		{root, "grant <project-id> <account-id>", "grant", "Grant a portal account access to this project", 2}, {root, "revoke <project-id> <account-id>", "revoke", "Remove a portal account from this project", 2},
		{root, "directory <project-id>", "directory", "List known NRC staff", 1}, {root, "assignees <project-id>", "assignees", "List eligible project assignees", 1},
		{root, "attention", "attention", "Read assigned project work and latest comments from others", 0}, {root, "calendar <start-day> <end-day>", "calendar", "List open project deadlines (exclusive end day)", 2},
		{root, "staff-add <project-id> <key>", "staff_add", "Name a colleague for this project", 2}, {root, "staff-remove <project-id> <key>", "staff_remove", "Remove a named colleague", 2},
		{tasks, "list <project-id>", "tasks", "List tasks and revisions", 1}, {tasks, "get <project-id> <task-id>", "task_get", "Read one shared task", 2},
		{tasks, "create <project-id> <title>", "task_create", "Create an open task", 2}, {tasks, "update <project-id> <task-id>", "task_update", "Update only the supplied fields", 2},
		{tasks, "comment <project-id> <task-id> <text>", "comment_add", "Post a customer-visible comment", 3}, {tasks, "comments <project-id> <task-id>", "comments", "Read shared comments", 2},
		{tasks, "attach <project-id> <task-id> <path>", "attach", "Upload and attach a file", 3}, {tasks, "files <project-id> <task-id>", "files", "List task attachments", 2},
		{tasks, "links <project-id> <task-id>", "links", "List linked records", 2}, {tasks, "link <project-id> <task-id> <ticket|review> <target-id>", "link", "Link a record without changing access", 4}, {tasks, "unlink <project-id> <task-id> <ticket|review> <target-id>", "unlink", "Remove a record link", 4},
	} {
		c := &cobra.Command{Use: spec.use, Short: spec.help, Args: cobra.ExactArgs(spec.args), Run: func(c *cobra.Command, args []string) {
			if err := runCustomerProject(c, spec.op, args); err != nil {
				conn.Fail(err)
			}
		}}
		if spec.op == "list" || spec.op == "tasks" || spec.op == "comments" || spec.op == "directory" || spec.op == "assignees" || spec.op == "calendar" || spec.op == "attention" || spec.op == "project_links" || spec.op == "groups" {
			c.Flags().String("cursor", "", "Continue from the previous cursor")
		} else if spec.op != "task_get" && spec.op != "links" && spec.op != "files" {
			c.Annotations = map[string]string{"mutation": "true"}
		}
		if spec.op == "task_create" || spec.op == "task_update" {
			c.Flags().String("group-id", "", "Assign this project group (0 clears the assignment)")
			c.Flags().String("assignee", "", "Person key from project assignees (empty clears it)")
			c.Flags().String("due-date", "", "Due date, YYYY-MM-DD")
			c.Flags().StringSlice("tags", nil, "Comma-separated task tags (empty clears them)")
			c.Flags().String("description", "", "Task description")
			c.Flags().Bool("urgent", false, "Mark the task urgent")
		}
		if spec.op == "task_update" {
			c.Flags().String("title", "", "New title")
			c.Flags().String("status", "", "open, in-progress or done")
			c.Flags().String("if-revision", "", "Require a specific revision")
		}
		if spec.op == "tasks" {
			c.Flags().String("group-id", "", "Only list tasks in this group (0 for ungrouped)")
			c.Flags().Bool("urgent-only", false, "Only list urgent tasks")
		}
		spec.parent.AddCommand(c)
	}
	root.AddCommand(tasks, groups)
	rootCmd.AddCommand(root)
}

func runCustomerProject(c *cobra.Command, op string, args []string) error {
	q := p.CustomerProjectRequest{Op: op}
	f := c.Flags()
	if len(args) > 0 {
		q.ProjectID = args[0]
	}
	switch op {
	case "group_create":
		q.Title = args[1]
	case "group_rename", "group_delete":
		q.GroupID = args[1]
		if op == "group_rename" {
			q.Title = args[2]
		}
	case "project_links", "project_link", "project_unlink":
		q.Kind = args[1]
		if q.Kind != "ticket" && q.Kind != "review" {
			return &conn.InvalidArgumentError{Err: errors.New("kind must be ticket or review")}
		}
		if len(args) == 3 {
			q.TargetID = args[2]
		}
	case "calendar":
		q.ProjectID, q.StartDay, q.EndDay = "", args[0], args[1]
	case "staff_add", "staff_remove":
		q.Assignee = args[1]
	case "create":
		q.CompanyID, q.Title, q.ProjectID = args[0], args[1], ""
	case "grant", "revoke":
		q.AccountID = args[1]
	case "comment_add":
		q.TaskID, q.Description = args[1], args[2]
	case "link", "unlink":
		q.TaskID, q.Kind, q.TargetID = args[1], args[2], args[3]
	case "task_get", "task_update", "comments", "links", "attach", "files":
		q.TaskID = args[1]
	case "task_create":
		q.Title = args[1]
	}
	if f.Lookup("cursor") != nil {
		q.Cursor, _ = f.GetString("cursor")
	}
	if f.Changed("if-revision") {
		q.IfRevision, _ = f.GetString("if-revision")
		if q.IfRevision == "" {
			return &conn.InvalidArgumentError{Err: errors.New("--if-revision must be a positive decimal number")}
		}
	}
	numericCursor := q.Cursor
	if op == "directory" || op == "assignees" || op == "attention" || op == "calendar" {
		numericCursor = ""
	}
	group := q.GroupID
	if f.Changed("group-id") {
		q.GroupID, _ = f.GetString("group-id")
		if q.GroupID == "" {
			return &conn.InvalidArgumentError{Err: errors.New("--group-id requires a decimal ID or 0")}
		}
		if q.GroupID != "0" {
			group = q.GroupID
		}
	}
	for _, id := range []string{q.CompanyID, q.ProjectID, q.TaskID, q.AccountID, numericCursor, q.IfRevision, q.TargetID, group} {
		if id != "" {
			n, err := strconv.ParseUint(id, 10, 64)
			if err != nil || n == 0 || strconv.FormatUint(n, 10) != id {
				return &conn.InvalidArgumentError{Err: errors.New("IDs and revisions must be positive decimal numbers")}
			}
		}
	}
	statuses := []string{"open", "in-progress", "done"}
	newStatus := -1
	if f.Changed("status") {
		v, _ := f.GetString("status")
		for i, s := range statuses {
			if s == v {
				newStatus = i
			}
		}
		if newStatus < 0 {
			return &conn.InvalidArgumentError{Err: errors.New("unknown task status")}
		}
	}
	if op == "task_update" && !f.Changed("status") && !f.Changed("description") && !f.Changed("title") && !f.Changed("urgent") && !f.Changed("tags") && !f.Changed("assignee") && !f.Changed("due-date") && !f.Changed("group-id") {
		return &conn.InvalidArgumentError{Err: errors.New("specify a task field to update")}
	}
	s, err := conn.Dial("")
	if err != nil {
		return err
	}
	defer s.Close()
	if op == "attach" {
		f, err := upload.UploadFile(args[2], s.Config.GetProxyURL(), s.Config.WorkspaceID)
		if err != nil {
			return err
		}
		q.FileID, q.Filename, q.Size = f.FileId, f.Filename, int64(f.Size)
	}
	if op == "task_update" {
		r, err := exchangeCustomerProject(s, p.CustomerProjectRequest{Op: "task_get", ProjectID: q.ProjectID, TaskID: q.TaskID}, 1, false)
		if err != nil {
			return err
		}
		if len(r.Tasks) != 1 || r.Tasks[0].ID != q.TaskID {
			return errors.New("task response does not identify requested task")
		}
		t := r.Tasks[0]
		if q.IfRevision != "" && q.IfRevision != t.Revision {
			return &conn.ServerError{Message: "project task revision conflict"}
		}
		q.IfRevision, q.Title, q.Description, q.Urgent, q.Status = t.Revision, t.Title, t.Description, t.Urgent, t.Status
		q.Tags = t.Tags
		q.Assignee, q.DueDate = t.Assignee, t.DueDate
	}
	if f.Changed("assignee") {
		q.Assignee, _ = f.GetString("assignee")
	}
	if f.Changed("due-date") {
		q.DueDate, _ = f.GetString("due-date")
	}
	if f.Changed("tags") {
		q.Tags, _ = f.GetStringSlice("tags")
	}
	if f.Changed("urgent-only") {
		q.UrgentOnly, _ = f.GetBool("urgent-only")
	}
	if newStatus >= 0 {
		q.Status = newStatus
	}
	if f.Changed("title") {
		q.Title, _ = f.GetString("title")
	}
	if f.Changed("description") {
		q.Description, _ = f.GetString("description")
	}
	if f.Changed("urgent") {
		q.Urgent, _ = f.GetBool("urgent")
	}
	r, err := exchangeCustomerProject(s, q, 2, c.Annotations["mutation"] == "true")
	if err != nil {
		return err
	}
	if useJSONOutput(c) {
		output.OutputJSON(customerProjectDocument(op, r))
		return nil
	}
	for _, project := range r.Projects {
		fmt.Fprintf(c.OutOrStdout(), "%s\tcompany=%s\t%s\topen=%d\tactive=%d\tdone=%d\n", project.ID, project.CompanyID, project.Title, project.OpenCount, project.ActiveCount, project.DoneCount)
	}
	for _, g := range r.Groups {
		fmt.Fprintf(c.OutOrStdout(), "%s\t%s\topen=%d\tactive=%d\tdone=%d\n", g.ID, g.Title, g.OpenCount, g.ActiveCount, g.DoneCount)
	}
	for _, row := range r.Work {
		fmt.Fprintf(c.OutOrStdout(), "%s/%s\t%s\t%s\t%s\n", row.ProjectID, row.ID, row.DueDate, row.ProjectTitle, row.Title)
	}
	for _, t := range r.Tasks {
		fmt.Fprintf(c.OutOrStdout(), "%s\trevision=%s\t%s\turgent=%t\tgroup=%s\t%s\t%s\n", t.ID, t.Revision, statuses[t.Status], t.Urgent, t.GroupID, t.Title, strings.Join(t.Tags, ", "))
		if op == "task_get" {
			fmt.Fprintln(c.OutOrStdout(), t.Description)
		}
	}
	if r.Cursor != "" {
		fmt.Fprintln(c.OutOrStdout(), "Next cursor:", r.Cursor)
	}
	for _, comment := range r.Comments {
		fmt.Fprintf(c.OutOrStdout(), "%s\t%s\t%s\n", comment.ID, comment.Author, comment.Body)
	}
	for _, link := range r.Links {
		if op == "project_links" {
			fmt.Fprintf(c.OutOrStdout(), "%s\t%s\t%s\t%s\tdirect=%t\ttasks=%d\n", link.Kind, link.ID, link.Title, link.Status, link.Direct, link.TaskCount)
			continue
		}
		fmt.Fprintln(c.OutOrStdout(), link.Kind, link.ID)
	}
	for _, person := range r.People {
		fmt.Fprintln(c.OutOrStdout(), person.Key, person.Name)
	}
	for _, f := range r.Files {
		fmt.Fprintf(c.OutOrStdout(), "%s\t%s\t%d bytes\n", f.FileID, f.Filename, f.Size)
	}
	if c.Annotations["mutation"] == "true" {
		fmt.Fprintln(c.OutOrStdout(), "OK", r.ID)
	}
	return nil
}

// Each read returns one collection. Keep its item type even on an empty page,
// so --fields is validated against the same schema regardless of row count.
func customerProjectDocument(op string, r *p.CustomerProjectResponse) any {
	doc := map[string]any{"status": r.Status}
	if r.Cursor != "" {
		doc["cursor"] = r.Cursor
	}
	if r.ProjectTitle != "" {
		doc["project_title"] = r.ProjectTitle
	}
	switch op {
	case "calendar", "attention":
		doc["tasks"] = nonNilProjectRows(r.Work)
	case "directory", "assignees":
		doc["members"] = nonNilProjectRows(r.People)
	case "list":
		doc["projects"] = nonNilProjectRows(r.Projects)
	case "groups":
		doc["groups"] = nonNilProjectRows(r.Groups)
	case "tasks", "task_get":
		doc["tasks"] = nonNilProjectRows(r.Tasks)
	case "comments":
		doc["comments"] = nonNilProjectRows(r.Comments)
	case "links", "project_links":
		doc["links"] = nonNilProjectRows(r.Links)
	case "files":
		doc["files"] = nonNilProjectRows(r.Files)
	default:
		return r
	}
	return doc
}

func nonNilProjectRows[T any](rows []T) []T {
	if rows == nil {
		return []T{}
	}
	return rows
}

func exchangeCustomerProject(s *conn.Session, q p.CustomerProjectRequest, id uint32, mutation bool) (*p.CustomerProjectResponse, error) {
	wire, err := p.EncodeCustomerProjectRequest(q, id)
	if err != nil {
		return nil, &conn.InvalidArgumentError{Err: err}
	}
	m, err := s.SendAndRecv(&p.Message{Opcode: p.C_CustomerProject, Data: wire[2:]})
	if err != nil {
		if mutation {
			var server *conn.ServerError
			if errors.As(err, &server) && server.OriginOpcode == p.C_CustomerProject && server.CorrelationID == id {
				if _, refused := p.DatabaseRetryDelay(server.Message, 0); refused {
					return nil, err
				}
			}
			// Do not wrap a potentially retryable connection or overload error:
			// the server may have committed this write before the reply was lost.
			return nil, fmt.Errorf("customer project %s outcome unconfirmed; check current state before retrying: %v", q.Op, err)
		}
		return nil, err
	}
	if m.Opcode != p.S_CustomerProject {
		return nil, errors.New("unexpected customer project response; check current state before retrying")
	}
	r, err := p.DecodeCustomerProjectResponse(m.Data)
	if err != nil || r.CorrelationID != id {
		return nil, errors.New("invalid customer project response; check current state before retrying")
	}
	if r.Status != "ok" {
		return nil, &conn.ServerError{Message: "customer project: " + r.Status}
	}
	return r, nil
}
