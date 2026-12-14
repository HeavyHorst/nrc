# nrc-ai

AI turns pasted text into task or note previews and answers questions about
workspace data. The web client calls the assistant Sullivan. It can search records,
follow graph links and propose task, note and edge changes for approval.

## Start

First set up the [core deployment](../../../README.md#quickstart).
Use the same `NRC_BOT_SECRET` for the server and AI. AI, proxy and server also share `NRC_JWT_SECRET` (at least 32 bytes). Match `NRC_JWT_ISSUER` across those services (default `nrc-tailscale-proxy`) and `NRC_JWT_AUDIENCE` for server connections (default `nrc`). AI authenticates each server connection with a fresh, five-minute, workspace-bound bot JWT whose subject is `service:nrc-ai`. This gives Chronicle read access without worker capability or human deletion authority. Incoming proxy assertions still use audience `nrc-ai`.

In `.env`, set:

- `LLM_PROVIDER`: the provider to use; the default is `openai`.
- `LLM_MODEL`: a model supported by that provider; the default is `gpt-4o-mini`.
- `LLM_API_KEY`: the provider key. Hosted providers require it.
- `LLM_BASE_URL`: required for `openai-compat`; optional for other providers,
  with the limitations below.

**AI sends supplied text and retrieved workspace content to the LLM provider.**
Choose a provider that is suitable for your data. Search computes embeddings
locally, but that does not make AI processing local.

Run from the repository root. The AI profile also starts Search and downloads
its embedding model during the first build:

```sh
docker compose --env-file .env -f docker/docker-compose.yml --profile ai up -d --build
docker compose --env-file .env -f docker/docker-compose.yml logs ai search
docker compose --env-file .env -f docker/docker-compose.yml exec ai curl -fsS http://localhost:8091/health
```

Missing required provider credentials prevent startup. If the paste LLM initializes
but the Ask engine fails, paste remains available and Ask returns HTTP 503.
Health alone does not prove that your provider can complete requests.

## Chronicle worker

The same `nrc-ai` binary has a separate, default-off Chronicle mode. Run it as
a separate process with `NRC_CHRONICLE_MODE=fake`, `NRC_SERVER=ws://server:8080`
and `NRC_CHRONICLE_TOKEN_FILE=/private/chronicle-tokens.json`. Do not set this
mode on the ordinary Sullivan process: it replaces its HTTP/chat runtime.
The worker does not initialize Sullivan's LLM, use `LLM_API_KEY`, sign JWTs,
subscribe to chat, download attachments or change canonical records. The only
accepted modes are `fake` and `terra`; leaving the variable empty keeps Chronicle
off. No deployment or production activation is implied by this implementation.

For an explicitly approved real-provider run, set `NRC_CHRONICLE_MODE=terra` and
`NRC_CHRONICLE_API_KEY_FILE=/private/chronicle-api-key` in that separate process.
The API key file must be regular, private (0600), at most 8192 bytes and contain
one nonempty ASCII key; a trailing newline is allowed. The worker loads it once
at startup. There is no fallback to Sullivan's key, model or base URL. The legacy
mode name `terra` stays unchanged; it now uses only `gpt-6-luna` at
`https://api.openai.com/v1/responses`, with the versioned
`chronicle-p11` prompt, `chronicle-s1` output, reasoning `none`, strict JSON schema,
`store=false`, truncation disabled and no tools. HTTP redirects are refused.
`store=false` is an API setting, not a zero-retention or regional-processing
guarantee. The existing OpenAI approval covers automatic note-change processing;
workspace selection and operational activation remain separate approvals. See the
[Chronicle operations runbook](../../../docs/CHRONICLE_OPERATIONS.md) for the
default-off Compose overlay, schema upgrade, rotation and read-only checks.

The German summary uses controlled technical language inspired by ASD-STE100,
without claiming compliance with that English-language standard: short main
clauses, one change topic per sentence, consistent terminology, and active voice
when the source names the actor. Necessary technical terms and exact names stay.
Related details are grouped by their substantive change; refinements are explained
by their effect instead of listing each edited passage. Statements and restrictions
are not repeated just because several source passages mention them. One or two
sentences normally suffice; more are allowed when needed to explain relevant changes.
Independent changes get separate sentences instead of semicolon chains or long
subordinate clauses. It starts with the change and mentions unchanged content
only when needed to avoid a misleading explanation. Relevant numbers, negations,
conditions and intermediate changes/reversals take priority over terseness.
This is a prompt requirement, not a sentence-count validator or automatic
truncation; the existing byte/token limits and empty no-change acknowledgements
remain unchanged.

The UTF-8 token file is a JSON object mapping exact workspace IDs to dedicated
Chronicle service JWT strings, for example `{"synthetic-workspace":"<service-jwt>"}`.
Keep it private (0600), outside Git; at most 16 workspaces, 8192 bytes per token,
256 KiB per file. Empty/duplicate/invalid workspace credentials are rejected.
Provision and rotate these short-lived tokens outside the worker; restart it
after replacing the file. A rejected/expired token cannot fall back to the broad
bot secret. The server must separately opt the workspace into capture with
`NRC_CHRONICLE_WORKSPACES` and allow the JWT subject in
`NRC_CHRONICLE_SERVICE_SUBJECTS`; see the [server boundary](../../../docs/DEVELOPMENT.md#chronicle-service-boundary).
Use synthetic, disposable workspaces for this phase: fake results and token-limit
gaps are real terminal records, not a dry run and not useful AI history.

Ten worker lanes admit work round-robin across configured workspaces. One
workspace can use all ten lanes; counting and inference together have a
process-wide ten-step limit. Pending work stays in server SQLite, not an
unbounded sidecar queue. Each step pages at most 4096 descriptors, retains at
most 32 head inputs and reads raw fields in chunks of at most 16 KiB, checking
length, UTF-8 and the server's length-framed SHA-256 before use. Each step reads
at most one bounded input ahead of its model-sized prefix. No raw texts or
prompts are persisted locally or logged. Successful progress immediately admits
more work; idle, full-window, budget and failure outcomes wait five seconds.

Schema 10 bounds running jobs plus completed, unpublished results to ten per
workspace, including across worker processes. A completed result is stored and
its budget settled atomically before `staged` is returned. Its inputs become
terminal and release raw storage immediately. Publication waits until all earlier
sources are terminal or parked. Completed results survive lease expiry, raw TTL and server
restarts without another inference; explicit Chronicle deletion also removes
staged prose. History IDs are allocated at publication, independently of immutable
claim IDs, so retried heads cannot reorder history or pagination. Deploying this
worker requires the matching server and explicit schema-9-to-10 migration.

The head note becomes eligible after 30 seconds without another captured change
or five minutes since its oldest pending change. The check includes later pages
and interleaved notes. Claims take the earliest unassigned prefix and never cross
another job's source range. A stale claim cursor returns `changed` without
reserving budget. Publication preserves source order among unparked changes. All
intermediate images, including deletion, recreation and reversals, stay in source
order; they are not reduced to first/last images. Provider timeout is at most 60
seconds and never exceeds the claim lease; a whole workspace step is bounded to
four minutes. Cancellation closes the socket and cancels provider work.

Both profiles first budget one token per serialized UTF-8 request byte plus 256
framing tokens, with 128000 input and 1000 reserved output tokens per call. If this
estimate exceeds 128000, Terra uses OpenAI's free `POST /v1/responses/input_tokens`
endpoint to count the complete input, including instructions, metadata and output
schema. Short requests need no counting call; fake mode remains byte-based and
offline. Before/after text stays complete; JSON escaping alone must not cause a
gap when the counted input fits. A counting failure leaves the input and claim
intact for retry after lease expiry, without spending an inference attempt or
creating a gap. Counting has the same 60-second/lease deadline as inference.
The admitted count is used in the durable daily reservation;
a completed response whose reported usage exceeds it is not published and parks
the input. Confirmed provider usage replaces the reservation atomically with
Result/Ack or a retry release, even when a confirmed response is unusable or
refused. Usage includes the full request and output, not just summary text.
Missing or invalid usage, ambiguous calls and timeouts retain the full reservation.
The fake profile has no provider usage and retains its reservation. Budget credits
apply only to the original UTC day, never twice on replay or to a newer day.
Oversized batches are released without a provider attempt and reclaimed as a
complete-input prefix; a singleton that still exceeds the input-token limit becomes
a `token_limit` gap without reservation or inference. Counting can still contact
OpenAI for such inputs. Nothing is silently truncated. Server budgets, attempts, backoff,
epochs, TTL and deletion fences remain authoritative across restart.

Fake results say **Fake-Prüflauf** and contain no semantic claims about the note.
An unchanged input can Ack without an empty entry. Output validation rejects
truncation, malformed/duplicate/unknown fields, wrong/reordered source IDs and
invalid result/Ack shapes. Only exact Result/Ack/Gap and reservation requests may
be replayed once after a lost transport response; claims are never blindly retried.
Temporary provider failures use server backoff; deterministic failures use
`retry/permanent`, which parks the input without blocking later work. An
authorized human can run `nrc chronicle retry <source-id>` before expiry.
The server preserves attempts and budget charges. A successful retry appears
at a new history cursor.
The Terra adapter never retries HTTP calls itself. Transport errors, HTTP 408,
429 rate limits and 5xx responses use server-paced retries within the input's
72-hour TTL and daily token budgets. After five reservations, the attempt counter
saturates and each further retry waits 15 minutes plus jitter instead of stopping
permanently. The pause is stored before the provider call, so it also applies to
abandoned calls after restart. No raw input is discarded for retry exhaustion.
Quota/billing 429 responses, other rejected statuses, refusals and usage
contradictions park the input. Invalid/incomplete/oversized output uses the same
paced invalid-output retry path; response bodies and transport error details are
never logged. Sanitized `chronicle provider failure` diagnostics distinguish HTTP
rejections, refusals, usage mismatches, invalid response shapes and answer validation
failures using fixed categories and numeric counts, never source or response text.

Responses may include assistant messages marked `phase: commentary` alongside
the answer. The decoder requires exactly one non-commentary answer, either
`final_answer` or a legacy message without a phase. It ignores explicit commentary,
not arbitrary extra messages. Multiple answers, unknown phases, tool output and
refusals remain rejected; the selected answer still needs exact source IDs and
valid result/Ack JSON. Messages are never concatenated.

Run `go test -race ./...` in this directory. The root server E2E
`TestChronicleFakeWorkerProcess` builds this binary and runs it against disposable
SQLite state, without any LLM credentials. `TestChronicleOpenAIHTTPWorker` checks
the actual adapter/worker path with a simulated HTTP transport, including budget
admission, Result/Ack, provider failures and secret isolation. Neither suite is a
joint real-provider/SQLite end-to-end test.

`TestHistoryToolsRealServer` exercises Sullivan's normal connection, both history tools, record filters, pagination, reconnects and server authorization against a disposable local server. Set `NRC_RECEIPT_E2E_BIN` to an absolute path to an `odin build .` server binary, then run `go test . -run '^TestHistoryToolsRealServer$' -count=1 -v` here. The test writes deterministic Chronicle fixtures through a separate worker identity; it never calls an LLM or uses shared storage.

`TestChronicleTerraWorkerProcess` in `test/e2e` is a separate, paid, synthetic
end-to-end test. It skips unless `NRC_CHRONICLE_LIVE_TEST_KEY_FILE` names a private
Terra credential file. It uses disposable local SQLite state and service JWTs,
checks persisted results, reservations, raw-text removal and restart safety, and
never uses production notes. Set `NRC_CHRONICLE_CLIENT_ACCEPTANCE=1` to include the
real CLI and Playwright browser readback. Normal test runs never call a provider.
Synthetic tests are not reliability or privacy acceptance for real data.

## Automatic ticket categories

Set `NRC_TICKET_CLASSIFICATION_WORKSPACES` to a comma-separated list of workspace names to classify newly created tickets with OpenAI Decisions (`gpt-6-luna`). Sullivan keeps those workspace connections open even without an active chat. Portal, email, CLI and staff-created tickets use the same creation events. Run one AI instance with classification enabled per workspace to avoid duplicate API requests.

Use `NRC_TICKET_OPENAI_API_KEY`, or reuse `LLM_API_KEY` when `LLM_PROVIDER=openai` and `LLM_BASE_URL` is empty. Other provider credentials are never forwarded to OpenAI. The chat model remains unchanged. Both settings are read from the AI service's environment; the Compose service already loads `.env`.

Only the title and original body go to OpenAI, without attachments, follow-up replies or internal notes. Categories are `bug`, `support`, `feature` and `unclear`. Missing or empty `category` means unclassified; an explicit `unclear` is a manual selection and is not replaced. Customers can choose a category when creating a ticket, and staff can change it in the ticket inspector.

The worker reads the ticket again before classification and writes only its preview with an atomic version check. Any edit during classification discards the result, preserving manual choices, content and attachments. API failures, refusals and conflicts leave the ticket unchanged and never block creation.

This is best-effort live classification, not a durable job queue: each workspace has one worker and a 128-ID queue, a 15-second HTTP timeout and no automatic retries. Events missed while Sullivan is disconnected, queue overflow and failed requests remain unclassified. Enabling or restarting Sullivan does not classify historical tickets. Logs identify unsuccessful tickets without including their contents or provider response bodies. An empty workspace list disables classification.

## Voice prototype

Set `NRC_VOICE_OPENAI_API_KEY` on the AI service to enable GPT-Live. The OpenAI
project must have access to `gpt-live-1`; the ordinary Sullivan backend still uses
`LLM_PROVIDER` and `LLM_MODEL`. Empty means disabled. Use the authenticated HTTPS
client through the Tailscale proxy, open Sullivan, then **VOICE** to start the
microphone and session.

`NRC_VOICE_OPENAI_VOICE_ID` optionally selects a saved custom voice. Unset or empty
omits the audio voice override and leaves the provider default. To opt into this
installation's saved voice, set
`NRC_VOICE_OPENAI_VOICE_ID=voice_6aec886c508081918e0df89198e00d76` on the AI service;
the OpenAI project must have access to that voice.

The browser sends audio directly to OpenAI over WebRTC. The AI service creates
the session and attaches a server-side WebSocket for client delegation. The
private service must not be exposed directly. Chat and voice verify the proxy's
signed `X-NRC-AI-Auth` assertion, scoped to a human user and workspace; raw
`X-Tailscale-User` headers are not credentials. All `/ai/voice/{create,status,apply,close}`
requests are POST JSON with `workspace`; session operations also require `id`.
Sessions belong to one authenticated user and workspace. The API key never goes
to the browser.

Voice proposals use a separate Ask plan store, inaccessible through `/ask/apply`.
The client displays all action fields and starts with an empty selection. Only
the confirmation button submits `plan_id`, `revision`, and nonempty `action_ids`.
New speech invalidates the proposal on the server. Each approval is consumed
before execution; repeated clicks do not retry it. The remaining unselected
actions require a new proposal. Read the per-action results: Apply is not atomic.
Any per-action failure, including an HTTP-200 response with an unknown write
outcome, stops further voice planning and closes audio. Inspect records before
continuing; a failed acknowledgment does not prove the write failed. After a lost
HTTP reply, the client polls for the matching approval result for up to a minute,
even after audio ends. A service restart or page reload loses this recovery state;
inspect NRC records before asking for the same write again.

Each delegation uses a fresh plan with the accumulated transcript and the exact
previous answer/proposal (up to 64,000 bytes), so references such as "the second
one" retain their meaning without changing a reviewed plan. Only one backend
request runs at a time. Corrections invalidate its result. A delayed fragment
whose `start_ms` precedes or equals the retained delegation's `offset_ms` reruns
that task, even after publication. Later speech or missing timestamps requires
a new delegation before a replacement answer is published.
This can delay a correction until the old lookup finishes. Interrupted playback
does not cancel an already confirmed write. Clicking VOICE starts the microphone
and opens compact controls at the bottom of the sidebar, or in the footer on
narrow screens and focused share views. Ordinary answers keep this view; proposals
and new errors open a temporary Inspector entry. Automatic opening defers while
an Inspector editor is visible; a deliberate click uses the normal discard guard.
Back and successful execution restore the preceding record. If the user has
already navigated elsewhere, completion removes only the stale history entry.
Minimizing never confirms actions.
Sources open the existing inspector without ending audio. The row shows Sullivan,
duration, microphone state and end; click Sullivan to restore details. Narrow
screens retain 44px controls. Changing workspace ends the conversation. Closing the panel
ends audio and is blocked while an approval outcome is unresolved; minimizing
remains available.

Sessions stop after ten minutes, 64 delegations, or 24,000 transcript bytes. The
server closes abandoned sessions after 20 seconds without client polling. Muting
does not end billing. The UI shows elapsed time and final provider duration when
available, without a price estimate. An interrupted close can leave final usage
unconfirmed. Neither audio
nor transcripts are written to NRC records or added to server logs by the voice
bridge; provider processing and existing Ask/tool logging policies still apply.

Local checks without a provider key:

```sh
go -C services/bots/nrc-ai test -race -run TestVoice ./...
node client/voice.e2e.mjs
```

The Go test uses an HTTP/WebSocket provider fixture. The browser test uses the
production panel with simulated media and API responses; `--serve` runs that
fixture for visual review. These tests do not establish real audio quality,
provider access, latency, or successful end-to-end NRC mutations. Before enabling
for users, test German speech, delayed transcript/delegation delivery, interruptions,
network loss and actual confirmed writes against a disposable NRC workspace.

## Use

Ask defaults to `execution_policy: "temporary"`. This suppresses server room
progress and automatic searches using the question or prior conversation. GPT
Live delegates with the same policy and explicitly sets `store: false` on the
provider session. The model can still request workspace evidence through focused
tools. Lookup queries are limited to one line and 160 bytes; this limits transcript
forwarding but is not a semantic guarantee that every query is non-sensitive.

`execution_policy: "private"` uses personal memory when configured and enabled.
`require_memory:true` rejects requests without that access; it never silently
falls back to temporary mode. Changing policy requires a new session. Temporary
mode does not read or write personal memory. Shared changes require explicit approval;
"remember this" is not an instruction to publish a note.

With explicit `execution_policy: "workspace"`, Sullivan retrieves bounded workspace evidence using
the same retrieval core as `nrc retrieve`: ten ranked results, graph depth one,
payloads for the top three results, and at most 30,000 payload bytes (less when
the configured context budget is smaller). Existing sessions include a bounded
excerpt of the latest question and answer in the retrieval query to resolve
follow-up references. That excerpt is context, not authoritative workspace data.

Ask does not load or wait for a complete task snapshot. The model can answer
directly from the initial evidence, refine retrieval with `room_context`, or load
individual records and filtered pages as needed. Retrieval is not an inventory.
Search failure is explicitly marked as partial/unavailable and never triggers a
full task load; the shared retrieve fallback uses only bounded asset search.

`search_tickets(query, limit, status, assignee, company_id)` provides internal
staff-only conversation search through Search. Query is required; limit defaults
to 6 and caps at 12. Exact parent filters apply before ranking; original requests,
customer/public replies and internal notes contribute to one Ticket result.
Results include structured `ticket` metadata and stale/limit warnings. Use
`read_tickets` for the authoritative conversation before proposing changes.
Never expose this internal evidence to portal customers.

Ask exposes read-only `search_customers(query, limit, include_archived)` for the
company register. Query must be nonblank; limit defaults to 6 and caps at 12.
It sends typed-v1 asset filters `[8,9]` plus `customer.include_archived` (false
by default). Search folds matching contacts into companies before top-N and
returns companies only. Results contain decimal-string `asset_id` and complete
structured `customer` metadata, not clipped preview JSON.

`search_assets` remains raw semantic asset search: company/contact/activity,
their plurals and CustomerCompany/CustomerContact/CustomerActivity aliases are
supported; selecting `[8,9,10]` does not enable company-register semantics.
Both tools preserve `stale` and an explicit warning on reconciliation failure.
`complete=false` means ranked evidence is not an inventory; `limit_reached`
indicates possible additional matches, not a known total. Use exact listing tools
for inventory. Legacy Search/Similar consumers remain unchanged. These Ask tools
require the Search server's typed-v1 response header.

Customer results in `list_assets` and `get_asset` also expose complete structured
metadata without losing fields to the clipped display preview. In the new
`customer` object, numeric metadata values (including nested arrays/objects) are
exact decimal strings to avoid ADK's float64 rounding; only the fixed `version:1`
remains numeric. Booleans, nulls and strings retain their types. Stored NRC
metadata and CLI JSON are unchanged. Malformed raw
customer records remain available with `metadata_warning`; only the company
register requires valid metadata. Search traces/progress and citation titles use
the same integration as the existing tools. Customer mutation tools are not added.

### Exact reads, domain pages and attachments

`get_task` reads directly from NRC, including completed or uncached tasks. It
never substitutes a cache snapshot for the exact record or stale-write timestamp.
`search_tasks`, like asset/customer search, returns ranked top-N evidence with
`complete:false`, `stale`, `limit`, `limit_reached` and a ranking hint. Use paginated
`list_tasks`/`list_assets` for inventory, not relevance search.

Additional bounded, read-only tools use the existing server APIs:

- `query_calendar`: explicit RFC3339 range (max 62 days), assignee/project filters,
  limit 1–100 and server cursor. Includes overlapping appointments and task/reminder dates.
- `list_task_slices`: slice register with server membership counters, optional
  owner/name/include_closed filters, limit 1–100 and server cursor.
- `list_entity_links`: incident edges of a task/asset, including company and slice
  membership; limit 1–100, `has_more` and `next_edge_id` continuation.
- `read_history`: canonical change events for the workspace or one task, asset or edge. Returns actors, timestamps and changed field names, not previous document bodies. Newest first; limit 1–100 (default 20). Continue with `nextBefore` as `before` until `nextBefore` is `"0"`.
- `read_chronicle`: AI summaries of note changes (`operation: "history"`, the default), processing `status`, or coverage `gaps`. Optional `note_id` selects one note. History and gaps are oldest first; limit 1–16 (default 16), with `cursor` continuation while `more` is true. Entries retain source event IDs, model and source availability. No summaries does not mean no changes: inspect status/gaps or canonical history. The tool uses the normal workspace connection and cannot delete results or invoke worker operations; no Chronicle service credential is needed.
- `list_attachments`: fresh owner metadata; no file download.
- `read_attachment`: default text mode reads PDF/DOCX/XLSX/UTF-8 text via Search's
  private `/attachment/text` endpoint. Default 16 KiB, max 32 KiB per page; follow
  `next_offset` while `has_more`. `complete` describes extraction coverage, not
  page coverage. PDF uses its text layer, at most 20 pages, without OCR; Office
  covers body/cell values only and explicitly reports partial coverage.

`get_asset` accepts optional byte `offset`/`limit` and returns `next_offset`,
`has_more`, `total_bytes` and `payload_truncated`; offsets preserve original
UTF-8 text, including whitespace. Search/list payloads explicitly distinguish
omitted from clipped content. `graph_walk` marks its bounded traversal as
non-exhaustive and reports clipping; use paginated links for exact incident edges.
New domain/attachment IDs and timestamps are decimal strings. All reads remain
in workspace data scope (`conv_id=0`), not private chat/DM history.

Attachment text requires the updated Search service and its configured `FILES_URL`
and `NRC_BOT_SECRET`. Native `mode:"media"` additionally requires AI's private
`FILES_URL` (wired in Docker Compose) and the shared bot secret. It sends at most
4 MiB of PNG/JPEG/GIF (max 16 megapixels) or WAV/MP3, after a fresh ownership read;
no arbitrary URLs, redirects or silent byte truncation are permitted.
The pinned provider adapter supports images on OpenAI/Anthropic and images/audio
on OpenAI Chat-compatible adapters; OpenAI Responses (gpt-5.6/gpt-6) is image-only.
OpenRouter/DeepSeek are explicitly unsupported for media tool results. Adapter
support is not a guarantee that the selected model accepts media. There is no
automatic image OCR or audio transcription fallback. Retrieved files may be
sent to the external LLM; the existing data-processing warning applies to them too.

- **Paste-to-Task:** paste unstructured text, edit the extracted task and confirm.
  The browser creates the task through its own WebSocket connection.
- **Paste-to-Note:** preview a cleaned-up note and optional extracted tasks.
  The browser creates the records after confirmation.
- **Sullivan:** ask a question about workspace work. It reads records and graph
  context and returns an answer with sources. In Plan mode, it can stage changes.
  Review the proposed actions before you approve them.

For example, ask what blocks the rollout. Then request a note that records the
decision and links to the relevant tasks. Review the note and links before applying.
An answer is not proof that work has been saved; check the apply result.

The configured CLI can retrieve the same kind of search and graph evidence:

```sh
nrc retrieve "What is connected to the rollout?" --depth 2 --paths best
```

Retrieve returns evidence, not an LLM-generated answer, and does not apply changes.
See the [CLI guide](../../../cli/README.md#search-and-retrieval).

## Limits and access

All live durable context is workspace-wide. In workspace execution, selecting a
room or DM changes where progress is displayed, not which records AI can read.
Private/temporary execution never broadcasts progress to that room or DM.
Sessions and pending plans exist in memory and expire; a restart removes them.
Keep durable decisions in notes and work in tasks, not only in an AI session.

Ask and voice sessions belong to the verified Tailscale user ID within the
workspace, not to a login name or device. Tagged machines cannot use these
endpoints. Reading, resuming, resetting or applying another user's session
returns 404, as does an expired session. Start a new chat after expiry.
Voice status requests renew its short-lived authorization; background work is
bounded by the assertion expiry. Revocation is not instantaneous: a previously
issued assertion remains valid for up to five minutes, and the voice watchdog
checks expiry once per second. The existing no-poll timeout is 20 seconds.

Personal durable memory is disabled unless `NRC_PERSONAL_MEMORY_PATH` is configured.
For Compose, use `/data/personal/memory.db`; the named volume is owned by the
non-root service user. The directory must be 0700 and the database 0600. Invalid
permissions or an already-owned store fail startup. Enabling the store makes the
memory controls available. First inspection initializes enabled retention without
a consent dialog. Existing enablement or disablement survives restart; a saved
disablement is never overwritten by the default.

Ask and GPT Live share the SQLite tree: startup history, tree expansion,
original reads and chat/voice capture use an owner/workspace capability selected
by verified human identity. Request/model identity fields cannot select it.
Temporary sessions cannot use it. Retained Ask requires a stable `run_id`; retries
return saved evidence without another model invocation. GPT Live backend runs use
the voice session ID and revision. On restart, unfinished captures become
incomplete rather than restarting generation or billed audio.

Retained Ask and Live's delegated reasoning use a persisted, revision-bound tree
partition as primary history, replacing the rolling session window. Ready nodes
append until the byte budget requires batch merging. Recent/pending evidence stays
in a separate bounded suffix; exact originals remain accessible through tools.
The history budget comes from the complete model call, including normalized tool
schemas and output reserve. Full history blocks have stable message boundaries;
OpenAI Responses gets an explicit cache breakpoint on the last complete block.
This improves prefix reuse opportunities, not guaranteed cache hits or recall.
Live's small startup preview does not resize the persisted partition.

Memory-enabled Apply durably consumes approval before dispatch. Receipts retain
minimal result IDs/status; ambiguous writes remain `outcome_unknown` and cannot
replay. `POST /ask/run/status` and `POST /ask/receipt/status` recover records without
restoring executable plans. Both require current identity and memory access.

The gated `POST /ask/memory` API supports inspect, paginated export, policy changes,
single-segment forgetting and forgetting all history. Changes require explicit
confirmation and a current epoch or segment revision. Forgetting and policy
changes cancel that user's active Ask/Live work in the workspace and invalidate
old plans and late writes. Already-dispatched mutation receipts may still finish.
Retention is keep-until-deleted with persisted enable/disable controls and no
total byte or segment quota. Disabling does not delete existing history.
There is no timed expiry. Per-original validation still caps a segment at 64 KiB.
The web settings dialog provides retention switching, export and confirmed deletion.
Personal history is the web default, without a consent prompt. A saved opt-out
starts temporary conversations after reload. `require_memory:true` refuses
to run without memory access instead of silently losing history. The web client
polls owner/workspace revisions every five seconds for changed history and receipts;
an epoch change removes local transcripts and cancels old conversations. Native
voice has the same saved-policy default and explicit privacy controls.
GPT Live context appends expose pending, acknowledged, rejected or unconfirmed
delivery; acknowledgment confirms timeline delivery, not speech playback.

Every Fantasy call checks the complete input, including tool schemas and results,
and reserves the configured output allowance. OpenAI `gpt-6.1-sol` defaults to a
240,000-token working budget. Its model ceilings are 1,050,000 total tokens,
922,000 input tokens and 128,000 output tokens. The local input estimate uses
o200k tokenization of the complete Fantasy JSON with 25% headroom and framing
overhead; it is not an exact count of the provider's normalized request. Other
models retain conservative serialized-byte accounting and the 128,000 default.
`MAX_CONTEXT_TOKENS` overrides the working budget, not the model ceilings.

Above 90% of the available input budget, Ask pages large textual tool results
and replaces older history or complete tool rounds with bounded research summaries
until the input fits. The system instructions, scope and current request remain
unchanged. Summaries are untrusted, lossy evidence, not new instructions or action
approval. If summarization fails or cannot fit, a reference remains available
instead. `read_research_context` reads exact original bytes with continuation
cursors, including content outside the initial page. Originals and summaries live
only in this request's memory; they are not written to disk or workspace records
and cannot be read from another request. Personal durable memory is unchanged.
This bounds submitted model context, not request memory: Fantasy retains the
original transcript, and the request retains evidence references and summaries
until it ends.

When the provider still rejects the context, Ask halves the remaining working
limit and retries only that model step once. It does not replay executed tools;
the lower limit applies to subsequent steps in that run. Irreducible inputs
(for example, mandatory instructions and the current request alone exceeding the
limit), unsupported media accounting, or a second context rejection can still
return HTTP 413. Compaction logs contain before/after sizes and limits, not content.

Memory maintenance checkpoints each minute, reports disk pressure and considers
daily compaction. Consumed approvals and run identities remain permanently
non-replayable. See [storage operations](personal_memory/STORAGE_OPERATIONS.md)
for consistent backups and deletion-aware restore. Safe restore requires the latest
authoritative safety source; old backups alone cannot recover forgotten content
and consumed approvals safely. Production activation still needs volume checks,
encrypted backup policy and alert routing; see the
[memory design](../../../docs/SULLIVAN_MEMORY_DESIGN.md).

The store starts one background tree worker. It discovers persisted pending nodes
after restart and builds in up to eight enabled owner/workspace scopes concurrently,
with one job per scope and a 45-second job deadline. Free slots refill independently;
idle sweeps and failed scopes back off one second.
Eligible parents precede newer leaf backlogs. Root references remain navigable
even without summaries, and forget-all marks empty trees ready without model calls.
Adjacent voice deltas share bounded segments while each event commits separately.
Active captures and disabled scopes are skipped. Forgetting cancels an in-flight
call and rejects late output.
`NRC_MEMORY_SUMMARY_MODEL` selects a model on the existing LLM provider; unset uses
`gpt-6.1-sol` for OpenAI and `LLM_MODEL` for other providers. The foreground model
is unchanged. Summaries share `LLM_MAX_OUTPUT_TOKENS` with chat, including reasoning;
there is no summary-specific token budget. The shared OpenAI default is 8192.
The separate stored-summary limit remains 512 UTF-8 bytes.
Only normally completed model output is accepted; truncated, filtered or unknown
finishes cannot become ready summaries.

Each node revision has three durable build attempts, reserved before generation.
Restarts and queue rebuilds do not replenish them. Each build allows five generations
per fragment (initial plus four length corrections), with at most 16 attempts shared across
all fragments and recompression. Provider-error retries belong to the worker;
the agent does not add another retry loop. Exhausted nodes stay pending, without
further automatic calls until their source revision changes. Their originals remain
readable, and unrelated eligible nodes continue. An empty work queue therefore does
not imply a fully summarized tree. Background summarization can incur charges while
users are offline. No provider credentials or deployment settings change automatically.

Keep the HTTP API on the private Docker network. Public calls must pass through
the Tailscale proxy's identity, origin and workspace checks. The bot connection
can read and write workspace data. A restricted workspace does not prevent
operator access or LLM processing. See [Operations](../../../docs/OPERATIONS.md#trust-boundary).

Search-backed task queries include unloaded and Done tasks. If Search is
unavailable, the task-search tool can fall back to loaded records and reports
`complete: false`. Do not treat that fallback as a complete task inventory.

## API reference

The paths below are public paths through the Tailscale site. The internal AI
service uses the same paths without `/ai`, for example `/ask` and `/retrieve`.
Use `conv_id: 0`, or `context_conv_id: 0` for Ask. Nonzero durable scopes are rejected.
Ask's optional `display_conv_id` selects a progress destination only in workspace
execution; private/temporary execution ignores it. It never filters data access.

| Method and public path | Purpose |
| --- | --- |
| `POST /ai/paste-to-task` | Return a task preview from `raw_text` |
| `POST /ai/paste-to-note` | Return a note preview; `extract_tasks` enables task extraction |
| `POST /ai/retrieve` | Return search and graph evidence without an LLM answer |
| `POST /ai/ask/ready` | Check workspace readiness for Ask |
| `POST /ai/ask` | Answer or stage a plan |
| `POST /ai/ask/apply` | Execute selected actions from a pending plan |
| `GET /ai/ask/session/{id}?workspace={workspace}` | Read owned session state and pending plans |
| `POST /ai/ask/session/reset` | Clear a session |
| `GET /ai/health` | Report process status and provider settings; blocked with HTTP 403 when workspace restrictions are configured |

A paste request needs `workspace`, `conv_id` and `raw_text`:

```json
{
  "workspace": "workspace1",
  "conv_id": 0,
  "raw_text": "Test the rollout UI before Friday."
}
```

Paste-to-task returns `task`. Paste-to-note returns `note` and optional
`extracted_tasks`. These responses do not create records.

An Ask request:

```json
{
  "workspace": "workspace1",
  "context_conv_id": 0,
  "question": "What blocks the rollout?",
  "mode": "ask"
}
```

The response includes `answer`, `sources` and session identifiers. Reuse the
returned `agent_session_id` for follow-up requests. Use `mode: "plan"` and an
explicit change request to stage actions. The response then includes any
`proposed_actions` and `plan_id`.

**Apply writes to NRC.** Missing, null or empty `action_ids` selects every action.
Omitting `plan_id` selects the latest pending plan. Review the plan and send its
explicit ID with a nonempty list of approved action IDs. If you approve no actions,
do not call Apply.

```json
{
  "workspace": "workspace1",
  "agent_session_id": "RETURNED_SESSION_ID",
  "plan_id": "RETURNED_PLAN_ID",
  "action_ids": ["RETURNED_ACTION_ID"]
}
```

Supported actions create/update tasks, create/update/delete notes and create/delete
edges. Task deletion is not supported by this flow.
Actions can succeed or fail separately; a plan is not one atomic transaction.
Check `ok`, `applied` and `failed`, even with HTTP 200. If a request loses its
response, inspect the session and affected records before sending new mutations.

Retrieval accepts a query and bounded graph/content options:

```json
{
  "workspace": "workspace1",
  "conv_id": "0",
  "query": "rollout decision",
  "top_n": 10,
  "depth": 1,
  "direction": "both",
  "payload": "top",
  "payload_top": 3,
  "max_payload_bytes": 30000,
  "paths": "best"
}
```

Set `no_graph: true` for search only. `relations` filters graph relation types.
Each result reports `payload_state`: `complete`, `omitted` or `truncated`.
Load the record directly if the returned content is insufficient for your decision.

## Providers and configuration

| Provider | `LLM_PROVIDER` | API key | Base URL |
| --- | --- | --- | --- |
| OpenAI | `openai` | Required | Optional |
| OpenAI-compatible | `openai-compat` | Required | Required |
| OpenRouter | `openrouter` | Required | Override affects paste, not Ask |
| DeepSeek | `deepseek` | Required | Optional |
| Mistral | `mistral` | Required | Optional |
| Anthropic | `anthropic` | Required | Optional |
| Ollama | `ollama` | Not required | See below |

For Ollama, the model server must be reachable from the AI container. Its own
`localhost` address cannot reach a model server on the host.
Paste appends `/api/chat` to `LLM_BASE_URL`. Ask uses an OpenAI-compatible API
and defaults to `http://localhost:11434/v1` when the variable is unset.
Both use the same override when it is set. Check both API layouts on your endpoint;
one URL that works for paste is not necessarily suitable for Ask.

These are standalone defaults. Compose overrides service addresses and the nickname.

| Variable | Default | Meaning |
| --- | --- | --- |
| `NRC_SERVER` | `ws://localhost:8080` | NRC WebSocket endpoint |
| `NRC_BOT_SECRET` | None | Must match the server's bot secret |
| `NRC_NICKNAME` | `Sullivan-{hostname}` | Bot nickname |
| `NRC_KNOWLEDGE_GAP_SLICES` | Disabled | JSON object mapping exact workspace names to decimal slice ID strings, e.g. `{"team":"51","support":"82"}` |
| `AI_PORT` | `8091` | Internal HTTP port |
| `SEARCH_URL` | `http://localhost:8090` | Search endpoint |
| `FILES_URL` | None | Private files endpoint for native attachment media reads |
| `LLM_PROVIDER` | `openai` | Provider from the table above |
| `LLM_MODEL` | `gpt-4o-mini` | Provider model name |
| `LLM_API_KEY` | None | Provider credential |
| `LLM_BASE_URL` | Provider default | Endpoint override |
| `MAX_CONTEXT_TOKENS` | `240000` for OpenAI `gpt-6.1-sol`, otherwise `128000` | Whole-call working budget including output reserve; capped by known model ceilings |
| `LLM_MAX_OUTPUT_TOKENS` | Model-dependent | Output token budget |
| `SOURCEBOT_URL` | None | Enables optional code-search tools |
| `SOURCEBOT_ALLOWED_REPOS` | None | Required with Sourcebot: exact repository names or explicit `*` |
| `SOURCEBOT_API_KEY` | None | Optional `X-Sourcebot-Api-Key` credential |
| `SOURCEBOT_BEARER_TOKEN` | None | Optional bearer credential |

### Knowledge-gap tasks

Create a slice in each workspace that needs this feature, then set
`NRC_KNOWLEDGE_GAP_SLICES` on the AI service (Compose reads it from `.env`).
Use stable IDs, not slice names. Unlisted workspaces have no gap-task button;
invalid configuration stops startup. Restart the AI service after changing it.

When Sullivan reports missing knowledge, the response can offer **Wissenslücke
erfassen**. This is a model judgment, not proof that no answer exists. Tool errors
suppress the offer; the model is also instructed not to classify incomplete
searches, access failures or ambiguous questions as knowledge gaps.

The button opens an editable title/description with the original question and a
request to document the answer as a linked note. It does not copy the conversation
or Sullivan's answer. The dialog warns that tasks are workspace-visible and checks
that the configured slice still exists and is open. Confirmation creates the task
and its `MemberOf` edge in one transaction through the user's connection. A failed
membership write therefore cannot leave an orphan task. After an unknown outcome,
check the task register before retrying; there is no automatic resubmission.

## Ask latency diagnostics

Ask emits INFO timing logs correlated by `request_id` (also returned in the
`X-NRC-Request-ID` response header), provider and model. New timing records do not
include prompts, answers or tool arguments. The process log sink allowlists
metadata, drops unreviewed fields, and records error types instead of error text
because upstream errors can echo private input. This also applies to background
I/O logging. Detailed tool traces remain in owner-scoped ephemeral sessions.

- `ask request timing`: total handler time and success/error status, including early failures.
- `ask phase timing`: `prepare` (connection/session setup), `retrieve` (initial evidence), `agent`
  (all model/tool rounds and retry waits), and `response` (sources, session update and response write).
- `ask attempt timing`: each complete agent attempt, with its `attempt` number.
- `ask model timing`: each provider Generate call, including failed calls and
  provider retries; token counts include input, output, reasoning and cache reads.
- `ask tool timing`: individual tool execution times with the same request and
  attempt identifiers.

Model time includes network and provider processing; it is not pure reasoning
time. Zero reasoning tokens can mean the provider did not report them. Phase,
attempt, model and tool times are nested, not additive. Parallel tool durations
must not be summed as wall time. Agent time also includes retry backoff and
orchestration. These measurements stop at the server response write, not browser
rendering. Streaming is unchanged.

## Development

Requires Go 1.27.0 or newer (Fantasy v0.45.2). No native libraries are required.
Run from this directory:

```sh
CGO_ENABLED=0 go build -o nrc-ai .
go test ./...
```

Unit tests use local fixtures and fake providers. They do not prove that a hosted
provider or a local model can answer your production requests.
