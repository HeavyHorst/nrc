# NRC CLI

Install Go 1.26 or newer. Build from the repository root:

```sh
go -C cli build -o ../nrc ./cmd/nrc
./nrc --help
```

Run the CLI from an authenticated device on the NRC tailnet. Replace the example
hostname below with your NRC node's actual MagicDNS name. Keep the trailing `/`
on the server URL. Set the server and workspace before you run data commands:

```sh
./nrc config set server 'wss://nrc.YOUR-TAILNET.ts.net/'
./nrc config set workspace workspace1
./nrc task list
```

The proxy uses your Tailscale identity, not a nickname flag. A standalone NRC
server also requires authentication for WebSocket connections.
Configuration is stored in `~/.config/nrc/config.yaml`. Run `nrc config show`
to display it. Commands return JSON by default. Use `--human` for readable
output. Run `nrc <command> --help` to see its flags.
Search and retrieve commands require their corresponding
[optional services](../docs/OPERATIONS.md#optional-services).

The examples below use `nrc`. If the binary is not on PATH, use `./nrc` from
the repository root instead. See [Concepts](../docs/CONCEPTS.md) for when to use
tasks, notes, slices, reminders and appointments.

## Data scope

Rooms and DMs are chat-only. All stored work belongs to the configured workspace.
Changing chat rooms does not change the tasks, notes or other records you see.
Use `--room` only for chat commands, not for data or graph commands.

## Retrying writes

The CLI generates a fresh operation ID for each task, asset (including comments),
edge or transaction write. It reuses the same bytes when the server explicitly
refuses a request due to database overload. It does not retry a lost connection.

To repeat a write after a lost response, supply `--operation-id` **on the first
attempt** and save it with the exact request. Use 32 hexadecimal digits, not all
zero. Generate a new ID for each distinct write. For example:

```sh
id=$(openssl rand -hex 16)
nrc asset create 'Reviewed' 'Looks good' --type comment --parent-type task --parent-id 42 --operation-id "$id"
# If the response is lost, repeat the command without regenerating id.
```

`task move 42 done` appends the task to the destination column. Like `task update`,
`task delete`, asset and edge writes, it accepts `--operation-id`. Check command
help for other supported commands. A replay receipt reports `operation: "committed"`,
the original `id` and `details.replayed: true`, without a record snapshot. Read
the record separately for current data. Task creation and atomic transactions
keep their usual response formats.

For `nrc batch apply --atomic`, pass one `--operation-id` or one top-level JSON
`operation_id`, never both. Do not put IDs on individual atomic operations.
For sequential `nrc batch apply`, put a separate `operation_id` on each operation
you may repeat. Keep their order unchanged. A `parent_ref`, `source_ref` or
`target_ref` can refer to an earlier successful create, including a replay:

```json
{"operations":[
  {"op":"task.create","title":"Review","ref":"work","operation_id":"3870994a222b4645b54e4bcb78e84fa1"},
  {"op":"asset.create","asset_type":1,"parent_type":"task","parent_ref":"work","content":"Reviewed","operation_id":"2cd4bdea8f0b41b39096b0948acbd013"}
]}
```

Sequential `asset.update` patches `preview`, `content` or both in a single-operation
transaction. It preserves omitted fields and attachments and accepts `if_updated_at`.
Without `--if-updated-at`, standalone `nrc asset update` replaces the full record
content, clears its attachments and writes an empty payload if you omit it.

To reject a stale write, pass the exact `updated_at` from `task get` or `asset get`.
Read it as an integer, not a floating-point number. The flag accepts decimal values
from 1 to 9223372036854775807. Each example below is a separate write; read the
record again before making another change.

```sh
nrc task get 42 --fields id,updated_at
nrc task update 42 --status done --if-updated-at "$task_stamp" --operation-id "$id"
nrc task move 42 done --if-updated-at "$task_stamp"
nrc task attach 42 a.pdf b.pdf --if-updated-at "$task_stamp"
nrc task update 42 --title 'Review' --attach a.pdf,b.pdf --if-updated-at "$task_stamp"
nrc task delete 42 --if-updated-at "$task_stamp"
nrc asset get 17 --fields id,updated_at
nrc asset update 17 'Reviewed' --if-updated-at "$asset_stamp"
nrc asset update 17 'Reviewed' 'New body' --replace --if-updated-at "$asset_stamp"
nrc asset delete 17 --if-updated-at "$asset_stamp"
```

By default, a guarded asset update keeps attachments and preserves an omitted
payload. Pass `''` to clear just the payload. Add `--replace` to clear attachments
and replace the entire content, including an empty payload if you omit it.
`--replace` requires `--if-updated-at`.

`task attach` and `task update --attach` read the task before uploading, check
any supplied revision, and append files to the existing list. Even without the
flag, the server checks the revision from that read at commit. Note edits and
attachment changes also use the revision read before the edit. If another write
wins during an upload, the files may have uploaded but the record won't change.

Guarded moves, attachment writes and full replacements report stale revisions
as `server_error` with `Version conflict`. Guarded patches and deletes use a
transaction and report `transaction_rejected`. The CLI never retries without
the guard. Read the record again before deciding whether to submit a new write.

Omit `operation_id` to generate a fresh ID; `null` is invalid at either level.
Sequential `task.move` takes `id` and
`status`. Successful replay results contain the original `id` but no `resource`.
Only repeat identical requests. Without `--recoverable`, commands that
rebuild a snapshot or upload files again cannot reliably replay the write on a
later CLI invocation, even with the same `--operation-id`. A fresh read may see
a different revision, and changed files have different IDs. Relative dates
can also change the request. Inspect the record and its attachments before
retrying. Never switch to a new ID just because a write's outcome is unknown.

### Resume after a CLI interruption

Use `--recoverable` on the **first attempt** to keep a local copy of the request
until the CLI receives a matching confirmation. Nothing resumes automatically.

```sh
id=$(openssl rand -hex 16)
nrc task attach 42 ./report.pdf --recoverable --operation-id "$id"
# After interruption, use the original ID, or find the generated ID in the list.
nrc recovery list
nrc recovery retry "$id"
```

This works for `task create`, `task attach`, `task update --attach`, `file upload`,
`note create`, `note update`, `note patch`, `note revert`, note attachment changes,
and `ticket create`, `ticket reply` and `ticket internal-note`. It requires an
updated Tailscale proxy that supplies the full-login recovery scope on WebSocket
upgrade. Use the same account, server, workspace and upload proxy. Direct server
connections and tagged nodes without a recovery scope cannot use this option.

`retry` sends the saved bytes and original revision. Keep files at their original
paths until the write succeeds. The CLI checks whether confirmed uploads still
exist. If a file is missing, it needs the unchanged source to restore it unless
the original revision is already obsolete. If the HTTP response was lost, it can send the
same file again under the same content ID. `details.replayed` identifies a replay
receipt except for task creation, whose response does not distinguish a replay.

A version conflict leaves the entry pending. Inspect the record before deciding
whether to start a new operation. `nrc recovery discard "$id"` removes only the
local entry. It cannot undo a commit or delete an upload. The journal under
`~/.config/nrc/recovery-v1/` contains the request text and pending file paths in
unencrypted form, not copies of file contents. Treat it as private data.
`recovery list` marks unreadable entries separately and still shows the others.

## Shared customer projects

`nrc project` operates on the same records as **Meine Projekte** in the customer portal. Projects are separate from internal slices, tasks and tickets. A staff user creates a project for a company, then grants access to individual portal accounts from that company. `project directory` lists colleagues who have opened the project's workspace project register. `staff-add` names a colleague for a project; `staff-remove` withdraws that nomination. Use a key from `project assignees` to assign a task to a named colleague or an active portal member. Assignment grants no access.

A company with projects cannot be deleted. Revoking an account removes its project access without deleting shared work. A link to a ticket or review does not grant access to that record; the portal lists only links the member can follow, including tickets shared through a current ticket group.

```sh
nrc project create 42 'Website launch'
nrc project grant 1 17
nrc project task create 1 'Review homepage' --tags web,review --urgent
nrc project directory 1
nrc project staff-add 1 nrc:3
nrc project assignees 1
nrc project attention
nrc project calendar 2026-12-01 2027-01-01
nrc project task update 1 1 --status in-progress --assignee nrc:3 --due-date 2026-12-18
nrc project task comment 1 1 'The new draft is ready.'
nrc project task attach 1 1 ./draft.pdf
nrc project task link 1 1 review 28
nrc project task list 1 --urgent-only
```

Replace example IDs with the IDs returned by your workspace. `project task update` reads the task, changes only the fields you supply, and submits the result against the revision it read. For automation, pass the revision from `task get` as `--if-revision` to reject changes since your own read. `comments`, `files` and `links` read the task's related records.

In the Go wire API, `CustomerProjectRequest{Op: "task_update"}` sends a replacement, not a patch. Copy the title, description, status, urgency, tags, assignee and due date from `task_get`, set `IfRevision` to that task's revision, then apply your edits. Use `EncodeCustomerProjectRequest` and `DecodeCustomerProjectResponse` in `protocol-go`; check the response correlation and status. If a write loses its reply, inspect the current state before submitting it again.

## Review forms and runs

`nrc review` manages [standalone reviews](../docs/REVIEWS.md) as authenticated
staff in the configured workspace. A draft is a complete JSON form, for example:

```json
{
  "version": 1,
  "title": "Release check",
  "build": "v2.4.0",
  "environment": "staging",
  "points": [
    {"id": "1", "section": "Access", "question": "Can users sign in?", "instruction": "Use a test account.", "expected": "The dashboard opens."}
  ]
}
```

Keep point IDs as positive decimal strings and preserve them when reordering
points. `update` replaces the entire draft; leave `released_at` empty and omit
`archived` or set it to `false`. Use `--file -` to read the same JSON from stdin.

```sh
nrc review create --file form.json
nrc review list --human
nrc review get "$form_id" --pretty
nrc review update "$form_id" --if-revision "$form_revision" --file form.json
nrc review release "$form_id" --if-revision "$form_revision"
```

Use the revision from the form you inspected, not a revision fetched after
editing. `withdraw-release`, `archive`, `restore` and `delete-draft` likewise
require `--if-revision`. Withdrawal is possible only before the first run.
`delete-draft` also requires `--yes` and removes the draft and its links.
`copy` creates an independent draft. The form list includes archived forms and
returns one page of `entries`; use `--cursor` with `next_cursor` if `has_more`.

```sh
nrc review run create "$form_id" --if-released-at "$released_at" --kind qa --label 'QA team'
nrc review run list --form "$form_id"
nrc review run get "$run_id"
nrc review run assign staff "$run_id" --name 'Ada' --can-close
nrc review run portal-accounts "$run_id"
nrc review run assign portal "$run_id" --name 'Customer reviewer' --requester "$requester"
nrc review run answer "$run_id" 1 --result yes --comment 'Checked on staging'
nrc review run close-preview "$run_id" --human
nrc review run close "$run_id" --if-revision "$run_revision" --decision completed
```

Pass the observed `form.released_at` verbatim to `--if-released-at`. Run and
account lists return one page; pass the returned `cursor` to `--cursor` when
`has_more` is true. Staff assignment defaults to the current authenticated
subject unless `--identity` is supplied. Portal assignment uses the canonical
`requester` from `portal-accounts`, not the login or name. Answer and close
act as the authenticated staff member only. A close preview is read-only;
inspect the counts and use its revision for close. QA uses `completed`;
customer runs use `accepted`, `conditional` or `rejected`.

To retest, copy the original form, set the new build and release the copy.
`nrc review run retest "$previous_run_id" "$new_form_id" --if-released-at "$new_released_at"`
inherits the closed predecessor's label and kind and starts with no participants
or answers. It does not copy or release a form for you.

Use `nrc review run invite "$run_id" --expires-at "$unix_nanoseconds"` to create
a guest invitation and `nrc review run revoke "$run_id" "$invite_id"` to revoke
it. The invite command prints a private token once. Keep it out of logs and use
it only as the fragment in the configured portal URL `/abnahmen/einladung#TOKEN`.
Guest invites are contribute-only unless you explicitly pass `--can-close`.

IDs, revisions, release timestamps and invitation expiry are decimal strings.
Review writes are not automatically retried. On `conflict` or
`review_outcome_unconfirmed`, inspect the current record rather than replaying
the command. An unconfirmed invite may have been created even if its token was
not received.

## Victoria monitors and sources

Use named flags instead of constructing asset preview and payload JSON. The same
create/update commands support HTTP, TCP, VictoriaMetrics and VictoriaLogs.
Victoria sources are shared workspace records. Authentication is optional:

```sh
nrc monitor source create metrics --kind victoriametrics --url http://metrics:8428
nrc monitor source create logs-short --kind victorialogs --url http://logs:9428 --retention 7d
nrc monitor source list --human
```

Use the IDs returned by those commands below; `123` and `456` are examples.
Put the complete query in `disk.metricsql`, including healthy rows. Alert
comparisons belong in `--trigger`, not in a query filter that hides healthy rows.

```sh
nrc monitor create 'Disk space' --source 123 --query-file disk.metricsql \
  --identity instance,mountpoint --trigger '<10' --recovery '>15' \
  --interval 1m --timeout 10s --failures 5 --recoveries 5
nrc monitor get 456 --pretty
nrc monitor update 456 --query-file disk.metricsql --dry-run
nrc monitor update 456 --interval 30s
nrc monitor list --human
```

`--source` reads the source's kind and pins its current revision automatically.
`--query` accepts inline text; `--query-file -` reads stdin. Queries are limited
to 32 KiB of UTF-8. VictoriaLogs queries must contain their own time window.
Defaults are one minute, ten-second timeout, 5/5 failure/recovery thresholds,
three missing results and evaluator `nrc-incidents`. The evaluator must match
the sidecar's authenticated nickname. Numeric comparisons preserve decimal
precision. `--webhooks 789` sets immutable webhook route asset IDs, not destination URLs.

Updates preserve omitted fields and reject concurrent edits using the record's
revision. Source edits invalidate pinned monitors; unrelated monitor edits never
silently adopt the changed source. Refresh each affected monitor explicitly:

```sh
nrc monitor source update 123 --url http://new-metrics:8428
nrc monitor update 456 --refresh-source --dry-run
nrc monitor update 456 --refresh-source
nrc monitor source update 123 --secret-ref METRICS_READ
nrc monitor source update 123 --secret-ref ''
```

Secret references resolve only in the sidecar's environment; no secret value is
stored in NRC. Empty `--secret-ref`, `--retention`, `--recovery` or `--webhooks`
clears that setting. `--identity` and `--webhooks` replace their entire lists.
`--dry-run` reads configuration and validates the proposed write, but neither
writes nor executes the query. It is not a Victoria query syntax or connectivity
test. Retention is descriptive, not a remote retention setting.

List commands return one page, newest edits first, with `has_more` and
`next_cursor`. Continue with `--cursor` and optionally `--limit` (1–250).
These are configuration lists, not the web client's problem-first status register.
Use `--fields` for JSON projection and `--human` for readable listings.

### Pause, resume and retire instances

Find stable instance IDs, including healthy instances without an incident:

```sh
nrc monitor instances 456 --human
nrc monitor instances 456 --include-retired
nrc monitor instances 456 --limit 8
nrc monitor instances 456 --cursor '<next_cursor>'
```

Each call returns one status page, with up to 16 instances, in the server's
problem-first order. JSON exposes `entries`, `monitor_id`, `at`, `has_more` and
`next_cursor`; IDs and timestamps remain strings. Human output shows instance
ID, state, identity labels, value and incident ID. Retired instances are excluded
unless requested. Continue with the same monitor and `--include-retired` setting.
Cursors preserve the page time and sort position, but concurrent updates can
move rows: this is a live view, not a frozen snapshot. Restart without a cursor
to refresh, or when the server rejects a cursor older than five minutes.

These commands target one stable instance ID within a monitor, not the whole rule:

```sh
nrc monitor pause 456 71
nrc monitor resume 456 71
nrc monitor retire 456 71 --confirm
```

Use the `id` from `monitor instances`, the Incident Inspector or an incident's
`instance_id` from `nrc incident get`; `456` and `71` are examples. Pause retains
the last sample and any open incident but clears qualification counters. Resume
allows new observations without declaring the instance healthy. Retirement closes
an open incident as `removed`, not `recovered`, retains history and frees active
capacity. It requires `--confirm`. A later present observation can reactivate the
same instance with new qualification counters; resume cannot reactivate it.

Each command reads the monitor's current revision and submits one fenced action.
Concurrent edits are rejected. A lost or invalid receipt reports an unconfirmed,
non-retryable outcome: inspect the instance before issuing another command. A new
invocation reads a fresh revision and is a new action, not an exact replay.
Use `monitor update <id> --enabled=false` to disable a whole rule instead.

### HTTP and TCP checks

```sh
nrc monitor create Health --kind http --url https://example.net/health \
  --status 200 --max-latency 2s --certificate-valid-for 72h
nrc monitor create Database --kind tcp --address db.internal:5432
nrc monitor update 456 --url https://example.net/ready --dry-run
nrc monitor update 456 --max-latency 0
nrc monitor update 456 --conditions-file conditions.json
```

HTTP defaults to status 200, verified TLS and no redirects. Use
`--follow-redirects` or `--insecure-tls` explicitly. Policy flags and 5/5 defaults
are shared with Victoria rules. Check kind cannot change on update.
`--status`, `--max-latency` and `--certificate-valid-for` replace conditions for
their own field and preserve other fields. Zero removes the duration condition.
`--conditions-file` replaces all conditions and cannot be combined with these
shortcuts; `-` reads stdin. It accepts up to 32 KiB and 1–32 conditions, for example:

```json
[{"field":"status","op":"==","value":200},
 {"field":"json","path":"/healthy","op":"==","value":true}]
```

Paths are JSON Pointers, not JSONPath. Conditions also support `latency_ns` and
`certificate_remaining_ns` with numeric nanoseconds. Dry runs do not contact targets.
Without `-monitors`, the sidecar discovers rules assigned to its evaluator every
30 seconds; existing deployments using a fixed list must remove that flag to opt in.

### Outgoing webhook routes

```sh
nrc monitor source create ops-v1 --kind webhook --url https://receiver.example.net/nrc
nrc monitor update 456 --webhooks 789
nrc monitor source get 789
```

Replace `789` with the created route's ID. Authentication is optional; add
`--secret-ref OPS` to resolve `NRC_MONITOR_SECRET_OPS` in the sidecar. A webhook
source is immutable and cannot be deleted, including through generic asset
commands. To change its URL, create a new route and update the monitor's list.
Queued events still go to the old destination. Source lists include both Victoria
sources and webhook routes. Webhook sources cannot be used by Victoria queries.

Receivers must support the [NRC webhook contract](../services/bots/nrc-incidents/README.md#outgoing-webhook-routes),
including idempotency and replacement-set resynchronization after outbox overflow.

Workspace members can inspect and unblock lanes without impersonating the evaluator:

```sh
nrc monitor webhook list 456
nrc monitor webhook get 456 789
nrc monitor webhook discard 456 789 --event 901 --generation 4 --confirm
```

Use the exact event ID and generation from `get`; the example numbers are not
defaults. Discard only accepts a dead head, preserves the incident and marks the
lane for state resynchronization. It does not resend the lost transition.
Concurrent changes are rejected. After a lost response, retry only the same
event/generation pair. `list` returns `next_route`; continue with `--cursor`.
Leasing and delivery acknowledgments remain evaluator-only.

## Incidents

Incidents are created automatically. Inspect them, acknowledge awareness, or
assign responsibility with dedicated commands:

```sh
nrc incident list --human
nrc incident get 789
nrc incident ack 789
nrc incident assign 789 alice
nrc incident assign 789 --clear
```

Acknowledgment and assignment do not resolve an incident or change its technical
status. NRC records the authenticated actor and acknowledgment time. Actions use
the current revision and reject concurrent changes rather than overwriting them.
There is no manual create or resolve command.

The list currently includes closed incidents and uses the asset API's newest-edit
order, not problem priority. It returns one page with `has_more`, `next_cursor`
and `total_count`; use `--limit` and `--cursor` to continue. `get` exposes monitor,
instance and episode IDs, lifecycle times, acknowledgment and assignment.

## Staff tickets

### Portal accounts

Use the authenticated workspace connection with an allowlisted administrator
identity. `create`, `reset-password` and `import` require `wss://` with verified
TLS. For local testing they also accept direct `ws://` to a literal loopback IP
such as `127.0.0.1` or `[::1]`, not `localhost`.

```sh
nrc ticket account list
nrc ticket account get 42
nrc ticket account create --login customer --name 'Customer' \
  --requester customer@example.com --confirm
nrc ticket account disable 42
nrc ticket account enable 42
nrc ticket account reset-password 42
nrc ticket account import --file /secure/ticket-accounts.json --dry-run
nrc ticket account import --file /secure/ticket-accounts.json --apply
```

Verify the exact requester before confirming creation: the new login can access
existing tickets filed under that requester. Create and reset prompt twice for
the password without echoing it; there is no password flag. Use the account ID
from `list` or `get`, and pass the returned `cursor` to `list --cursor` for the
next page when present. If a write is unconfirmed, check the current state
before retrying.

Import takes a private regular file (mode `0600` or `0400`) containing 1–64
legacy bcrypt account records, not the plaintext provisioning file. It does
not prompt: choose exactly one of `--dry-run` or `--apply`. Output does not
include password hashes.

### Tickets and sharing groups

Company ticket-sharing groups are managed separately from individual tickets:

```sh
nrc customer ticket-group list 41
nrc customer ticket-group create 41 --id support --name 'Support team' --contacts 42,43
nrc customer ticket-group create 41 --name 'Billing' # generates a stable random ID
nrc customer ticket-group update 41 support --name 'Customer support' --contacts 42,44
nrc customer ticket-group update 41 support --contacts '' # empty membership
nrc customer ticket-group delete 41 support
```

Groups share tickets only between direct fellow members within this company;
sharing is not transitive across overlapping groups. Names are trimmed, and
renaming never changes the group ID. Contact IDs must be unique canonical positive
decimal strings and must identify workspace contacts currently linked to the company
by `MemberOf` (either direction). Updates replace the entire supplied member list;
omitted flags preserve existing values. Removing stale/deleted members is allowed,
and deleting a group does not resolve its old contacts. These conditional preview-only
transactions preserve unknown company metadata, body and attachments. Ordinary
company updates also preserve groups. JSON list output has `company_id` and
`ticket_groups`; mutations report the company `id` and stable `group_id`.

Tickets use direct NRC workspace assets, entries and graph edges; except for
`ticket search`, no ticket portal or search service is required. All IDs below are stable positive numeric IDs,
never display names. Use the normal authenticated staff proxy configuration.

```sh
nrc ticket list --status open --assignee alice --company 41 --search invoice
nrc ticket search 'invoice conversation' --status open --assignee alice --company 41 --top 100
nrc ticket search 'invoice conversation' --payload --human
nrc ticket create --requester customer@example.com --title 'Invoice question' \
  --body 'Original customer request' --contact 42 --attach /tmp/invoice.pdf
nrc ticket get 100
nrc ticket update 100 --status in_progress --assignee alice --expect-updated-at 123456
nrc ticket reply 100 --body 'Staff-only investigation'  # internal by default
nrc ticket internal-note 100 --body-file /tmp/investigation.md --attach /tmp/log.txt
nrc ticket reply 100 --public --body 'Here is the answer'
nrc ticket attachments 100
nrc ticket attachments 100 --entry 101
nrc ticket download-attachment 100 0 /tmp/invoice.pdf
nrc ticket download-attachment 100 0 /tmp/log.txt --entry 101
nrc ticket links 100
nrc ticket link 100 --task 200
nrc ticket link 100 --slice 300
nrc ticket unlink 100 --task 200
nrc ticket create-task 100 --title 'Investigate billing' --description 'Follow up'
nrc ticket delete 100
```

`list` follows every live NRC page (not a snapshot). Exact filters are `--status`,
`--assignee`, `--company`, `--contact`, `--requester`, `--requester-name`, `--title`;
`--search` is a local case-insensitive substring search of title, requester and
original body. Status is `open`, `in_progress`, `waiting_customer`, `resolved` or
`closed`. Create requires explicit requester, title and nonempty body, with optional
company, contact, requester-name, assignee, status (default open), and attachments.
Use either `--body` or `--body-file`; bodies are limited to 32,000 bytes.

`ticket search <query>` instead calls the configured proxy's `POST /search`
(nrc-search required), without opening a WebSocket. It searches workspace scope 0
and returns ranked Ticket assets, not entry hits: the service aggregates the
original body and all replies/internal notes into one conversation before ranking
and limiting. `--status`, `--assignee` and `--company` are exact parent-ticket
filters. The trimmed query must be nonempty; `--top` defaults to 100 and accepts
1–100. `--payload` includes only the original ticket body, never concatenated
replies/internal notes. Normal JSON (default) and `--human` output are supported.
Unlike this indexed conversation search, `ticket list --search` remains a local
substring filter over title, requester and original body only.

Contact validation uses actual `MemberOf` edges in either direction, not legacy
metadata hints. Contact-only creation infers its company only when exactly one
company membership exists. Multiple memberships require `--company`; an explicitly
wrong company is rejected. Company/contact IDs must reference the correct asset type.

`get` includes the original read-only body, attachment metadata and all public and
internal entries ordered by creation time then ID. Entries retain their kind and
server owner identity; the CLI does not invent an author name. Staff entry writes
can only be internal notes or explicit public replies, never `customer_reply`.
Attachments can only be added while creating an original or entry (10 files maximum,
100 MB each). Downloads select a zero-based index or exact file ID and verify an
entry belongs to the ticket. Omitted output paths use the attachment basename.

`update` changes only supplied metadata flags, preserving unknown metadata fields,
original payload and attachments. Empty optional flags clear values. Every update
is a conditional server transaction against the version just read;
`--expect-updated-at` additionally rejects stale caller versions. Work links use
`RelatedTo` edges, read in either direction; duplicate links are refused.
`create-task` creates and links atomically. Delete follows the server asset lifecycle
(including server-owned child/edge cleanup); linked tasks and slices are not deleted.
All mutations report explicit results and are never automatically retried. If an
acknowledgement is lost, inspect records before manually retrying. Uploaded blobs
can remain unreferenced if a subsequent create fails.

JSON is default; `--human`, `--pretty`, `--fields` on reads, and `nrc capabilities`
follow the shared CLI contract. Ticket lists use the `entries` envelope. Generic
`nrc asset` also recognizes `ticket` and `ticket_entry` for raw administrative use.

## Public knowledge-base drafts

`nrc publish` uses `/publish/api/...` on the existing Tailscale proxy. It uses the
configured proxy URL, or `NRC_PUBLISH_URL` as an override of that proxy's base URL.
Run it on a Tailscale-connected machine or tagged runner: no additional agent token
is needed. WhoIs and the workspace policy authorize requests; the backend verifies
the proxy's signed assertion. Do not give agents reviewer credentials or the
infrastructure signing key. They cannot approve or withdraw articles.

```sh
nrc publish list
nrc publish draft --note 41 --slug api-schluessel --title "API-Schlüssel erstellen" \
  --category "API & Integrationen" --kind Anleitung
nrc publish inspect <draft-id> --json
nrc publish category-order "Marketplace" "Erste Schritte" "API & Integrationen"
nrc publish category-order # Reset main categories to alphabetical order
```

`category-order` takes exact published category names in the desired order.
Omitted and new categories follow alphabetically. Changes are immediately public,
persist across restarts and do not change article positions, contents or approvals.
Unknown or duplicate category names reject the entire change.

Output defaults to JSON. `draft` copies the current note and attachments into a
private snapshot, and returns the service-configured human `review_url` (a relative
path if no reviewer URL is configured). `inspect` compares stored draft
content with the published version and reports an advisory `stale` flag. Only a
reviewer using the browser can publish. Source workspace is fixed by the service
instance, not the CLI's default workspace. After an ambiguous create failure, list
drafts before retrying; creation is not idempotent and is never automatically retried.

## Newsletter and service information

`nrc newsletter` operates the same optional newsletter service as the browser,
through `/newsletter/api/...` on the configured Tailscale proxy. It uses the
configured workspace and Tailscale identity; workspace access and the explicit
`NRC_NEWSLETTER_USERS` sending permission are required. There are no additional
CLI credentials and no direct Zoho connection. `nrc capabilities` includes all
commands and flags. Responses default to JSON; `--human` prints indented JSON.

```sh
nrc newsletter state
nrc newsletter templates
nrc newsletter customers
nrc newsletter subscriber list
nrc newsletter subscriber search --query example.com --limit 25 --offset 0
nrc newsletter campaign list
nrc newsletter campaign list --include-archived --fields id,title,status,archived,revision

# Delete only drafts; archive/restore only completed campaigns. No mail is sent.
# Use the current revision from campaign list; stale revisions are rejected.
nrc newsletter campaign delete <id> --revision 1
nrc newsletter campaign archive <id> --revision 3
nrc newsletter campaign restore <id> --revision 4

# Preview first; only the second command imports existing consent. Neither sends mail.
nrc newsletter consent import --input consents.json
nrc newsletter consent import --input consents.json --confirm
```

Consent input is a JSON array or `{"records":[...]}`; stdin (also `--input -`)
is supported. Each row requires `email`, `source`, past RFC3339 `confirmed_at`,
`evidence`, and `scope`; `external_id` is optional. For example:

```json
[{"email":"anna@example.test","source":"Zoho export","confirmed_at":"2025-02-03T10:20:00Z","evidence":"DOI record 123","scope":"Product newsletter","external_id":"123"}]
```

Import customers/contacts first: consent matches existing live contact addresses.
Unknown addresses, duplicates, existing subscriptions, optouts and delivery blocks
are reported/skipped. Invalid records or conflicting duplicates reject the batch.
Import preserves the original proof and sends no invitation. Use at most 200 rows
per batch and keep the complete request within 64 KiB. A `confirm` property in the
file is rejected: only the explicit CLI flag authorizes writing.

Campaign create/update take a complete draft JSON object, not a partial patch:

```json
{"kind":"service","audience":"selected_customers","customer_ids":["7"],"service_reason":"Necessary API migration","title":"API migration","template_id":"12","subject":"API migration on December 1","variables":{"introduction":"Migration details"}}
```

Use an approved template ID from `templates` and its actual Mailjet variable
names. For all nonarchived customers set `audience:"all_customers"` and
`customer_ids:[]`. A newsletter draft uses `kind:"newsletter"` with no audience,
customer IDs or service reason. Service information must be necessary and
non-promotional; this is not an override for marketing consent.

```sh
nrc newsletter campaign create --input campaign.json
nrc newsletter campaign update <id> --revision 1 --input campaign.json
nrc newsletter campaign audience <id> --revision 2
nrc newsletter campaign preview <id> --revision 2

# These commands send real mail when the service is configured.
nrc newsletter campaign test <id> --revision 2 --email tester@example.test
nrc newsletter campaign send <id> --revision 2 \
  --confirm-subject 'API migration on December 1' --audience-token '<review token>'

# Only for an individual, documented signup request; never invite the whole CRM.
nrc newsletter subscriber invite 81 --source 'Signup request ticket #123'
nrc newsletter subscriber unsubscribe 81
```

Inspect `campaign list` for IDs, revisions, status and delivery outcomes. Updating
invalidates the test. `preview` returns raw template HTML/text as JSON, never
executes it, and is not a personalized Mailjet render. Sending requires a test of
the exact revision and its exact subject. Service campaigns additionally require
the token returned by `audience`; changed recipients reject sending. The CLI never
automatically reviews, tests, confirms or retries sending. After an ambiguous
failure inspect state before retrying; sending is queued, not completed by the
command returning successfully.

Service roles belong to contacts, separately for each linked company:

```sh
nrc contact create --company 7 --title 'Service mailbox' --email service@example.test --service-for 7
nrc contact update 81 --service-for 7,9
nrc contact update 81 --service-for '' # Clear all service roles
```

`--service-for` replaces the complete list. IDs must be unique, nonarchived
companies linked by `member-of` (either orientation); create can designate its
`--company`. Omit the flag to preserve existing roles. A role without a live
membership never authorizes service delivery. Newsletter optouts do not block
necessary service information, but hard-bounce/spam blocks always do.

## Workspace data commands

```sh
nrc task list
nrc note list
nrc slice list
nrc slice list --project NRC
nrc customer list
nrc contact list
nrc activity list
nrc file list
nrc appointment list --from 2026-09-01T00:00:00Z --to 2026-10-01T00:00:00Z
nrc search query "release checklist"
nrc chat send "Ready for review" --room engineering
```

To assign task 356, run `nrc task update 356 --assignee alice`.
Pass `--assignee ""` to clear the assignment. Omit the flag to keep the current
assignment. Run `nrc task get 356` to check the assignee.
A slice's owner does not automatically assign its member tasks.

`slice list --project NRC` selects slices with at least one directly assigned task
or note whose structured project is exactly `NRC`. A cross-project slice appears
under each member project. Its counts and members still describe the whole slice;
files do not supply a project through their category.

## Example: connect rollout work

Run this example in a test workspace: it creates records and links.
First create the work and its decision note. To upload the checklist, use a local
file that exists:

```sh
nrc task create "Prepare rollout API" --project Backend
nrc task create "Test rollout UI" --project Webclient
nrc note create "Rollout decision" --content "Release after API and UI checks pass."
nrc file upload ./checklist.pdf --title "Rollout checklist"
```

Use the IDs returned by these commands. The examples below assume task IDs `42`
and `43`, note ID `81` and File record ID `91`. Replace them with your actual IDs.
The File record ID is not the uploaded blob's `att_...` identifier.
Create a slice with a display name, then use its returned numeric asset ID.
Duplicate names are allowed. Replace `11` below with the created ID:

```sh
nrc slice create "Customer rollout" --outcome "Customer can use the new release"
nrc slice list --fields slice_id,name
nrc slice assign 11 --task 42,43 --note 81 --file 91
nrc slice members 11
nrc slice get 11
nrc slice update 11 --name "Customer rollout phase 2"
```

`get`, `members`, `assign`, `unassign`, `update`, `close`, `reopen` and `delete`
take a stable numeric slice ID, never a name. List name queries remain
case-insensitive substring searches; use the returned `slice_id` to address a
match. Renaming preserves memberships and links. Names must remain nonempty and
within the protocol's 128-byte limit; previews and versions must remain valid.

These commands add membership links, not copies. The tasks keep their project
labels and can belong to other slices. Use `slice unassign` to remove a member
without deleting it. Use `slice close` when the outcome is reached; task completion
does not close the slice automatically. Use `slice reopen` to reopen it.

To connect the work to a customer, first find the company ID with
`nrc customer list`. Replace `7` below with that ID:

For relevance-ranked discovery use `nrc customer search "Acme" --limit 20`
or `nrc customer list --search "Acme" --page-size 20`.
Both use nrc-search's hybrid text/vector company register: matching linked
contacts contribute to company matches, companies are deduplicated, and archived
companies are excluded unless `--archived` is set. Returned records are loaded
fresh from NRC. Search requires the typed search service; unavailable search
returns an error, not a silently different search.

Blank/whitespace `--search` still lists the complete NRC register with normal
cursor pagination. Nonblank `--search` cannot be combined with `--all` or
`--cursor`: ranked search returns `entries`, `query`, `limit`, `limit_reached`,
`complete:false`, and `stale`, not an inventory count or pagination cursor.
`limit_reached` signals possible additional matches, not an exact total.

Companies use `nrc customer`, contacts use `nrc contact`, and durable activities
use `nrc activity`, with `list`, `get`, `create`, `update`, and `delete` directly
under each. Only customers support `archive`, `restore`, and company-register
`search`. Contact/activity creation requires `--company <id>`; their lists are
workspace-wide. The previous nested command paths are removed without aliases.

```sh
nrc customer create --title "Example GmbH" --city "Berlin"
nrc contact create --company 7 --title "Anna Beispiel" --email "anna@example.test"
nrc contact update 81 --phone "+49 30 123456"
nrc activity create --company 7 --title "Angebot besprochen" --kind Call --body "Angebot bis Freitag senden."
```

```sh
nrc customer link 7 task 42
nrc customer link 7 asset 81
nrc customer link 7 asset 91
nrc customer links 7
```

Customer work links default to `related-to`. Contacts and activities default to
`member-of`. `customer links` lists edges; use `task get`, `note get`, `file get`
or `customer get` to read the records. To remove a company link, use
`customer unlink <company-id> <edge-id>`; both records remain.

## Edges and graph queries

Use `slice assign` and `customer link` for their membership rules. Use `edge`
when you need to set a relation directly. Notes, files, slices and customer
records all use endpoint type `asset`; tasks use `task`.

For example, link rollout task `42` to decision note `81`:

```sh
nrc edge create --source-type task --source-id 42 \
  --target-type asset --target-id 81 --relation references
nrc edge list --source-type task --source-id 42
```

Relations include `references`, `related-to`, `depends-on`, `blocks`,
`derived-from`, `supersedes` and `member-of`. A `blocks` or `depends-on` edge is
a graph relation, not the task's blocker field. Use `task update <id> --blk
<task-id>` to set a task blocker, or `--blk clear` to remove it.
**`edge delete <edge-id>` removes the relation, not its endpoint records.**

Use graph queries to inspect the connections:

```sh
# Follow links up to two hops from the rollout task.
nrc graph walk --start-type task --start-id 42 --depth 2

# Find a shortest path from the task to the checklist File.
nrc graph path --from-type task --from-id 42 --to-type asset --to-id 91

# Find records connected to both rollout tasks.
nrc graph common --a-type task --a-id 42 --b-type task --b-id 43

# List the ten most connected nodes by degree.
nrc graph degree --top 10
```

Walk, path and common queries default to both edge directions. Use `--direction
outgoing` or `--direction incoming` to follow one direction. Use `--relation`
to limit relation types, for example `--relation references,member-of`.
Walk and path searches are bounded to at most four hops. Check a walk's
`truncated` field before treating its result as complete.
These commands use the NRC server directly; they need no Search or AI service.

## Search and retrieval

Start the [Search profile](../docs/OPERATIONS.md#optional-services) before using
`search query`. Start the AI profile, which includes Search, before using
`retrieve`. Configure its LLM provider as described in Operations.

```sh
nrc search query "rollout checklist"
nrc retrieve "What is connected to the rollout?" --depth 2 --paths best
```

Search finds matching records. Retrieve combines search results with linked
records, content and graph paths. It returns evidence, not a generated answer.
Use `--payload none` to omit record content or `--no-graph` to omit graph expansion.

## Reminders and workspace memo

Use reminders for deadlines and optional work windows. Replace the dates and
note ID below with your own. Use an explicit time-zone offset to avoid ambiguity:

```sh
nrc reminder create "Update my Xcode" --deadline 2026-10-16T17:00:00+02:00
nrc reminder create "Submit rollout documents" --deadline 2026-10-09T17:00:00+02:00 \
  --window-start 2026-10-05T09:00:00+02:00 --urgency-days 2 --note-id 81 --visibility team
nrc reminder list
```

New reminders default to `--visibility personal`: only their creator can see,
edit or delete them. `--visibility team` shares a reminder with the workspace.
Older reminders remain Team. Visibility is fixed at creation and shown in list
and get output; updates preserve it. Personal reminders may reference a shared
note, but cannot have shared graph relations, parent/child records or attachments.

`nrc agenda show` and `nrc agenda set <content>` read and replace the shared
workspace memo. This is not the Calendar's Agenda view. Attention and Calendar
are browser views; the CLI reads their underlying tasks, reminders and appointments.

## Appointments

Use appointments for events with a start time and an optional end time.
Replace the example dates, assignee and IDs with your own. All appointment date
flags accept RFC3339 with `Z` or an explicit offset, or positive Unix nanoseconds.
For lists, `--from` is inclusive and `--to` is exclusive. The range must not
exceed 62 days:

```sh
nrc appointment create "Design review" --start 2026-09-27T10:00:00+02:00 --end 2026-09-27T11:00:00+02:00 --project NRC --assignee anke --description "API review" --url https://example.test/meet
nrc appointment list --from 2026-09-01T00:00:00Z --to 2026-11-01T00:00:00Z --project NRC --assignee anke
nrc appointment show 42
nrc appointment update 42 --start 2026-09-27T10:30:00+02:00 --description "Updated agenda"
nrc appointment update 42 --end "" # clear the end, making it a point appointment
nrc appointment delete 42
```

JSON timestamps are decimal nanosecond strings. Appointment lists follow all
pages automatically. The CLI does not schedule notifications.
See [Browser notifications](../docs/CONCEPTS.md#browser-notifications) for browser
alerts and their limits.

## Scripts and protocol scope

Commands return JSON by default. Use `--pretty` to indent it, or `--human` for
display. Run `nrc capabilities` for a machine-readable command and flag list.

Durable data uses protocol scope `0`. Remove `room` fields from batch documents
and individual batch operations. Explicit room selectors are rejected.
Existing local note backups retain their original scope; new backups use scope 0.
They are not interchangeable with legacy room/DM backups.

`nrc room list` reads RoomMapping assets from scope 0. Their stored IDs identify
chat rooms. Legacy graph JSON fields named `room_id` report `0`.
Go clients should use `protocol.WorkspaceDataConvID` for durable requests and
subscribe with `protocol.EncodeSubscribeConvs(protocol.WorkspaceDataConvID)`.
The server rejects nonzero durable scopes; it does not rewrite them.
Chat and DM requests retain their conversation IDs.

## Technical history and AI Chronicle

These are separate workspace records. Neither command accepts `--room`.

```sh
nrc history list --limit 50
nrc history list --kind asset --id 9007199254740993 --fields id,action,fields
nrc history list --before 9007199254740993 --limit 50

nrc chronicle history --note 9007199254740993 --limit 16
nrc chronicle history --before 9007199254740993 --limit 16
nrc chronicle history --cursor 0 --limit 16
nrc chronicle history --cursor 9007199254740993 --limit 16
nrc chronicle status --note 9007199254740993 --human
nrc chronicle gaps --note 9007199254740993 --limit 16 --fields first_source,last_source,reason
nrc chronicle gaps --before 9007199254740993 --limit 16
```

`history list` reads the existing technical change log, newest event first.
`--kind` is `all` (default), `task`, `asset` (including notes), or `edge`.
A non-`all` kind requires `--id`; related edge events are included. Each call
returns one page of 1..100 events (default 50), with the existing wire names
`{"events":[...],"nextBefore":"..."}`. Pass `nextBefore` as `--before` for the
next page; `"0"` means the end. Event fields retain the technical protocol's
camelCase names, such as `entityId` and `actorName`.

`chronicle history` reads AI results only, newest generation first. Acknowledged
inputs without a relevant change are not summary entries. `chronicle gaps`
reads ranges of inputs that could not produce results, newest `first_source`
first. These reads need the same permission as status, not service rights.
Both accept an optional `--note` and `--limit` 1..16 (default 16). Without a
paging flag, or with `--before 0`, they start at the newest IDs. `--before <id>`
reads IDs strictly below that ID in descending order. Explicit `--cursor <id>`
keeps the ascending behavior: `--cursor 0` starts at the oldest IDs, and later
pages contain IDs strictly above the cursor. The two flags cannot be combined.
Scripts that previously omitted `--cursor` must now pass `--cursor 0` to keep
ascending order. Ordering is by ID, not timestamp, and uses server-side index
seeks rather than collecting all pages.

Both return `entries` or `gaps`, plus `cursor` and `more`. While `more` is true,
pass the returned cursor as `--before` for descending reads or `--cursor` for
ascending reads, keeping the same command and filters. Empty terminal pages
retain the requested cursor if the server omits it. There is no unbounded
automatic page collection.

Gap fields are `first_source`, `last_source`, `note_id`, `first_at`, `last_at`,
`reason`, `input_count`, and `source_available`. IDs and timestamps remain
decimal strings, including values above 2^53. A missing source does not hide
its retained result or gap; inspect `source_available`.

`chronicle status` reports `enabled`, `can_delete`, `pending`, `processing`,
`failed`, `acknowledged`, `gap_count`, and `expired`. `pending` includes the
processing and failed subsets; do not add these counters together. Optional
`--note` scopes those counts. `raw_bytes` and the current day's `calls`,
`input_tokens`, and `output_tokens` always remain workspace totals.
`gap_count` counts affected inputs, not gap rows.

For humans with `can_delete`, `status.sources` lists the first 32 parked source
IDs in the selected scope. Use `nrc chronicle retry <source-id>` to release one
change for another provider call. Use the source ID, not the note ID. `requeued`
confirms admission. The original expiry, attempt count and token charges remain.
Temporary failures retry automatically and do not appear in `sources`.

All reads default to JSON and support `--fields` and `--human`. Collection
projection selects item fields and preserves paging metadata, including on
empty pages. Status projection selects response fields. Unknown fields fail;
`--fields` cannot be combined with `--human` or mutations.

### Deleting AI Chronicle data

```sh
nrc chronicle status --note 9007199254740993 --fields can_delete,pending
# Only after reviewing the scope:
nrc chronicle delete 9007199254740993 --yes
```

Deletion requires explicit `--yes` and a fresh server status response granting
`can_delete` to the authenticated human. The CLI never infers permission from
a nickname, username, or local flag. Missing permission fails closed, including
with older servers that omit `can_delete`. The server also authorizes the delete.

The command removes AI results and removes/suppresses pending inputs through
the returned `deleted_through` source watermark. It does not delete the canonical
note or technical history. Future note changes can generate new AI entries.
This is not a command for deleting NRC notes.

Reads use the shared bounded retry policy for explicit correlated database
overload refusals. They do not reconnect or replay after a timeout or lost
connection. Deletion is never retried automatically, even on overload. A failure
after sending it returns `delete_not_confirmed`, with `retryable:false`; inspect
status/history before deciding whether to issue another delete. Default errors
are JSON on stderr; offline reads return `connection_failed`.

Run the maintained disposable WebSocket contract test without a live server:

```sh
go -C cli test ./cmd/nrc -run 'TestHistoryChronicle' -v
go -C protocol-go test ./... -run Chronicle
```

The fixture builds and invokes the CLI against an in-process test server with
an isolated temporary configuration. It never sends deletion to an NRC instance.

## Release packaging

Use Python 3.9 or newer and Go 1.26 or newer. From the repository root:

```sh
python3 cli/release.py cli-v0.7.0
# Optional: build only selected targets.
python3 cli/release.py cli-v0.7.0 --target linux/amd64 --output /tmp/nrc-release
python3 -m unittest discover -s cli -p test_release.py
```

The default output is `cli/dist/`. Builds cover Linux, macOS and Windows on amd64
and arm64, with CGO disabled. Each archive includes the binary, NRC's `LICENSE`,
third-party notices and license files from the target's imported modules and Go
toolchain. The script also writes archive SHA256 checksums. It does not publish.
The notice collection includes whole-module notices, not just linked files.

To add licenses to an existing binary without rebuilding it:

```sh
python3 cli/release_licenses.py /path/to/nrc-linux-amd64 --output /tmp/nrc-licensed
```

This creates a licensed archive containing the unchanged binary, its build
metadata and checksums. It fetches the module and Go versions recorded in the
binary, verifies module checksums, and refuses unknown local replacements or
CGO builds that need a separate review. Keep the license files with redistributed
binaries. Neither script uploads assets or creates GitHub releases.
