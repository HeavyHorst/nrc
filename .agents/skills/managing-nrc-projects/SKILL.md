---
name: managing-nrc-projects
description: Manages shared customer projects and portal tasks through the NRC CLI. Use for Meine Projekte, customer-visible tasks, project access, comments, attachments, and links to tickets or acceptance runs.
---

# Shared customer projects

Use `nrc project` when customers and staff work on the same task. `nrc task --project` filters internal tasks by label; a slice groups internal records. Neither makes a task visible in the customer portal. Keep support requests in tickets and sign-offs in review runs.

Start with `nrc project list`. Match the project title **and company ID**; task IDs are local to their project. Follow a nonempty `cursor` with `--cursor`. Read one task with `nrc project task get <project-id> <task-id>` and use its revision for `update --if-revision`. On conflict, reread before applying the intended fields. If a write loses its acknowledgement, inspect the task, comments, files or links before retrying.

- Create a project with `nrc project create <company-id> <title>`. Grant or revoke only the requested portal **account ID**, not a CRM contact ID. An account needs a matching company and an explicit grant. Setting an assignee does not grant access.
- Create a task with `nrc project task create <project-id> <title>`. For `--assignee`, use the person's key from `nrc project assignees <project-id>`. If the person is missing, do not grant access or nominate staff implicitly. To name a colleague when requested, select their key from `project directory` and use `project staff-add <project-id> <key>`. `--tags`, `--urgent` and `--due-date YYYY-MM-DD` are independent of the fixed statuses `open|in-progress|done`.
- Read or post shared comments with `task comments` or `task comment <project-id> <task-id> <text>`. `task files` lists attachments; `task attach <project-id> <task-id> <path>` uploads a file. Every project member can see comments and attachments. Keep internal notes and files outside the project.
- Organize tasks within one project using its shared task groups. Match the group ID inside that project. Dissolving a group keeps its tasks and clears their group; it does not close them or remove their links.
- For a ticket or acceptance run that concerns the whole project, use `nrc project link <project-id> ticket|review <target-id>`. For one task, use `nrc project task link <project-id> <task-id> ticket|review <target-id>`. Use the run ID, not its form ID. Neither link grants access. `nrc project links <project-id> ticket|review` returns each target once, with `direct` and `task_count`. Removing a direct link keeps references from tasks.

Read `nrc project task --help` for the installed command set. If it lacks `project`, use the CLI built from this checkout; do not substitute an internal task for a customer-facing one.
