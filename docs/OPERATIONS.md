# Operations

Use the [README quickstart](../README.md#quickstart) for a new installation.
Run these commands from the repository root. Keep `.env` private and back it up
securely. Do not use the standalone server's development secrets in production.

## Configuration

Compose loads `.env` for the proxy, server and sidecars. After you change the
file, recreate the affected containers. Editing `.env` does not change running
containers. Generate random JWT and bot secrets. Compose rejects empty values
but does not check their randomness.
Pass `--env-file .env` in Compose commands. A service's `env_file` sets container
variables but does not supply values for Compose's `${...}` substitutions.

| Variable | Meaning |
| --- | --- |
| `NRC_JWT_SECRET` | Shared HS256 secret for proxy-issued human identity tokens |
| `NRC_BOT_SECRET` | Separate credential for trusted service connections |
| `TS_AUTHKEY` | Tailscale node enrollment; node state persists in `tailscale-state` |
| `NRC_WORKSPACE_ACCESS` | Optional workspace membership policy (below) |
| `NRC_MESSAGE_RETENTION` | `0` by default; positive integer with `s`, `m`, `h` or `d` enables room history |
| `NRC_THREAD_COUNT` | Worker override (1–256); default derives from allowed physical cores |
| `NRC_SERVICE_CPU` | Optional allowed logical CPU for service/main-thread work |
| `NRC_LOG_LEVEL` | Server console logging: `debug`, `info`, `warn`, `error`, `fatal` |
| `NRC_JWT_ISSUER`, `NRC_JWT_AUDIENCE` | Optional token checks; configure matching values on proxy and server |
| `NRC_CUSTOMERS_USERS` | Customer UI allowlist of full Tailscale logins; not a data-access restriction |

The server defaults to port 8080 (`NRC_PORT`). Keep this port in the supplied
stack. Nginx and sidecars connect to it. See [`.env.example`](../.env.example)
for retained-message cache, quota, retry-window and batch settings.
Cache budgets count serialized bytes, not total process memory. The default retry
window is 2m. If you enable retention, set the retry window to no more than the
retention period. If you reuse a message ID after that window, the server may
append a second message.

## Workspace access

If `NRC_WORKSPACE_ACCESS` is unset or empty, every workspace is open to
authenticated tailnet identities. To restrict a workspace, add its policy to
`.env` before you store private data:

```dotenv
NRC_WORKSPACE_ACCESS='{"private":{"owner":"alice@example.com","members":["bob@example.com","tag:nrc-client"]}}'
```

To restrict the quickstart workspace, use `workspace1` as the key instead of
`private`. To open `private`, append `/#workspace=private` to the site URL.

Only named workspaces are restricted. Unlisted workspaces, including `workspace1`,
remain tailnet-open; **deleting an entry opens that workspace again**. Identities
are full verified Tailscale logins or node tags, not display nicknames. For tagged
nodes, the proxy uses the alphabetically first valid `tag:` value, with at most
32 characters including the prefix. List that tag in the policy.
All members have normal workspace capabilities. There are no per-project roles.

After you change membership, stop the old proxy to close existing connections.
Then recreate the proxy, server and AI containers. Recreating AI cancels its
pending work and clears its sessions. Editing the configuration alone does not
close existing connections. You cannot revoke data that a user has downloaded.

**Existing file stores need special care:** once restrictions are enabled, legacy
unscoped files are denied until assigned or reuploaded. Read the
[proxy's file-grant migration procedure](../services/auth/tailscale-proxy/README.md#existing-files-in-any-workspace)
before enabling this on an existing installation.

## Trust boundary

```text
Tailnet client → Tailscale proxy → Nginx → NRC / optional Search and AI
```

The proxy verifies identity with WhoIs, rejects foreign browser origins, checks
configured workspace membership, and issues workspace-bound JWTs. The server
validates the JWT during the WebSocket upgrade. Caller-supplied identity/service
headers are discarded at the proxy boundary. Browsers use the same origin for all APIs.

Keep Nginx, the Odin server and Search/AI HTTP APIs on the private Docker network.
Their internal bot credential permits privileged data access; direct sidecar
access bypasses the public membership boundary. A custom auth gateway must
implement equivalent identity, workspace, origin and file-access checks; simply
adding an OIDC login in front of Nginx is not equivalent. NRC validates HS256
tokens, not arbitrary OIDC provider tokens.

Search embeds data locally. AI sends supplied text and retrieved workspace context
to the configured LLM provider. Private workspace membership does not prevent
operator/bot access or external LLM processing. Use a suitably configured local
provider if data must stay local.

Search downloads attachments from the proxy's separate private listener on 8094,
using the bot credential and an explicit stored workspace grant for each blob.
Never publish this port. Old unscoped blobs require correct reupload/assignment
before Search can index them, even when public file access is tailnet-open.

Optional Publish has a separate public listener for approved articles and files.
Only that listener (port 8093) may be exposed through public HTTPS. Keep its review
interface and API (port 8094) private. The Tailscale proxy's agent gateway checks
membership in the publishing workspace and permits draft preparation, not approval.
See [Publish](../services/bots/nrc-publish/README.md#limits-and-access).

## Optional services

The default stack starts only `websocket-server`, `nginx` and `tailscale-proxy`.
If Search or AI is not running, requests to its API return HTTP 502.
Chat and durable data do not need these services.

Before you start AI, set `LLM_PROVIDER`, `LLM_MODEL` and the required credentials
in `.env`. OpenAI is the default provider and requires `LLM_API_KEY`.
Without that key, AI fails to start. For Ollama, start a model server that the
AI container can reach. Do not use the container's own `localhost` address.

```sh
# Local semantic + substring search; downloads the model during the image build.
docker compose --env-file .env -f docker/docker-compose.yml --profile search up -d --build

# Start AI and Search after you configure the LLM provider.
docker compose --env-file .env -f docker/docker-compose.yml --profile ai up -d --build

# Prometheus exporter. The example .env binds its host port to loopback.
docker compose --env-file .env -f docker/docker-compose.yml --profile metrics up -d --build
```

You can combine profiles. See [AI](../services/bots/nrc-ai/README.md),
[Search](../services/bots/nrc-search/README.md), [Metrics](../services/bots/nrc-metrics/README.md).
Search's image downloads roughly 4 GiB of model data and includes native libraries,
image/audio encoders, the previous 300M model, FFmpeg and Poppler. Model upgrades
eagerly rebuild known workspaces in a shadow index while the old model/index serve
requests, then switch together and delete only the retired derived index. Allow
disk space for both indexes and RAM for both models plus media inference;
see Search's migration, format and resource limits before enabling it on a small host.
The `registry` profile is only a local image registry; it is not needed to run NRC.

To stop AI, run `docker compose --env-file .env -f docker/docker-compose.yml stop ai`.
Replace `ai` with `search` or `metrics-bot` to stop those services.
Removing a profile from a later `up` command does not stop a running service.

Publish uses `docker/compose.publish.yml`, not a profile. It copies Markdown notes
and their attachments into a separate database for human review. Source changes
do not update public articles automatically. Follow the
[Publish quickstart](../services/bots/nrc-publish/README.md#start) for credentials,
the overlay commands and the two listener boundaries.

### Monitoring

Monitoring requires the `incidents` evaluator, not just Monitor assets or the CLI.
Use `docker/compose.monitoring.yml` after other overlays. Create a private
`monitoring.env` (mode 0600) at the repository root containing:

```dotenv
NRC_MONITOR_WORKSPACE=workspace1
NRC_HISTORY_SECRET=<independently-generated-random-secret-at-least-32-characters>
```

Generate the history secret independently from `NRC_BOT_SECRET`. Keep both secrets
out of Git and container build contexts. `.env` remains the source of the bot
credential. The overlay runs one `nrc-incidents` evaluator, discovers its assigned
monitors automatically and stores DuckDB history in `monitoring-history`.
Its port 8095 is private to the Compose network; browser reads use the authenticated
Tailscale proxy. No host port or Gatus webhook is required. Gatus can continue
independently while NRC builds its own history.

For the first installation, include `--env-file monitoring.env` and
`-f docker/compose.monitoring.yml` in the existing Compose command and build/start
`incidents` and recreate `tailscale-proxy`. Preserve all other active overlays.
On managed production, provision `monitoring.env` and the overlay on the host
before the first `docker/deploy.sh` invocation so its preflight can render them.
Later `docker/deploy.sh` runs detect `monitoring.env`, preserve the gateway and
evaluator, test/rebuild changed evaluator code and include it in protocol updates
and full deployments. Removing the file is not a supported disable operation;
stop the evaluator explicitly if required. The deployment script's `--dry-run`
reports the selected services without changing production.

After startup, check `nrc monitor instances <id>` for accepted observations and
the monitoring register for history. New history starts at the first observation;
there is no Gatus history import. See the
[sidecar contract](../services/bots/nrc-incidents/README.md) for retention and
the distinction between checks, incidents, uptime and coverage.

## Backups and upgrades

- Run `docker/backup.sh` with both services running. It records the physical
  volumes mounted at `websocket-server:/app/data` and `tailscale-proxy:/data/files`
  in `pair.json` with the timestamp and archive hashes. It targets the managed
  `docker` project and verifies the captured containers stopped before copying.
  If either mount is ambiguous or absent, it refuses the backup
  before downtime. For manual backups, stop both writers yourself and copy
  **both complete volumes**, including grants, hidden files and quarantine.
- Back up `tailscale-state` and configuration securely. You can rebuild Search's
  `search-data` index. AI sessions exist only in memory.
- If you run Publish, stop it and back up its `publish-data` volume separately.
  It contains approved copies, private drafts, withdrawn revisions and audit history;
  it cannot be rebuilt from the current NRC notes alone.
- If you run Monitoring, stop `incidents` and back up its complete
  `monitoring-history` volume, including DuckDB and WAL files. The managed
  `docker/backup.sh` includes this volume and preserves the monitoring overlay
  when restarting the captured service set. Protect `monitoring.env` with the
  other private deployment configuration.
- Keep services stopped during restore. For a trusted, completed backup run
  `python3 docker/restore.py BACKUP_DIRECTORY NEW_DIRECTORY --server /path/to/server`
  on Linux with Python 3.12+, GNU coreutils and the matching NRC binary. Use a
  private, empty staging location outside the backup. The command checks the
  pair, runs the server's offline attachment-GC dry run and verifies SQLite
  attachment references, bytes and workspace grants before publishing the
  directory. It does not replace volumes or start services. Ignore interrupted
  `.restore-*` staging directories and repeat from the original backup.
- Rehearse before relying on this procedure. The check covers task, asset
  and customer project attachment rows. Retained chat text can contain arbitrary
  pasted URLs: the offline scan validates the logs, not the availability of
  those links. Open and legacy installations may lack workspace grants even
  for valid files. The tool refuses those rows. Review the [grant migration
  procedure](../services/auth/tailscale-proxy/README.md#existing-files-in-any-workspace)
  before taking a new backup. Never infer ownership from file contents.
- Test on a separate installation. Copy the complete `data/` and `files/`
  contents into empty volumes, including `files/.nrc-restore-epoch`. Set
  ownership for the destination service accounts. Start the updated proxy
  and server only after both copies finish. The new epoch separates pre-restore
  browser and CLI journals on reconnect. The entries remain local. Reconcile
  them against restored records before submitting anything again. Never move
  old journal entries into the new scope or drop the marker on restart.
- Older backups without `pair.json` require manual recovery. Check both
  physical mount names from backup time and run `sha256sum -c SHA256SUMS` in
  the completed directory. Do not guess from the inventory of legacy volumes.
  Manual extraction bypasses validation and epoch rotation. A retry can
  create a record again if the restore lost its original receipt.
- Keep `.partial` directories from failed deployments for separate emergency
  recovery. Treat those copies as unverified until you validate them independently.
- Back up before you upgrade. Upgrade the server, web client, CLI and bots
  together. Older binaries may not read newer protocol or manifest formats.
  To return to an older version, you may need to restore the pre-upgrade backup.
- **Do not use `docker compose down -v` for routine shutdown.** It deletes named
  volumes. Use `down` without `-v` to keep stored data.

Detailed procedures: [sharded persistence](SHARDED_PERSISTENCE.md),
[offline attachment GC](ATTACHMENT_GC.md), and the
[pinned legacy migration runbook](SHARDED_PERSISTENCE_MIGRATION.md).
Current binaries do not contain the historical worker-WAL migration commands.

## Ticket full-text index maintenance

Use the existing Prometheus histogram to estimate how many SQLite commits took
over 100 ms per instance. This can reveal spikes even when there are too few
writes for a useful p99. `increase()` extrapolates from scraped samples, so the
result is not an exact count and can be fractional. Check
`nrc_db_metrics_available{thread_id}` for gaps; missing worker samples are not
zeros. Investigate recurring spikes rather than scheduling maintenance based on
one slow commit.

```promql
sum by (job, instance) (increase(nrc_db_commit_seconds_count[15m]))
- sum by (job, instance) (increase(nrc_db_commit_seconds_bucket{le="0.1"}[15m]))
```

Find `sqlite_slow_commit` warnings at the same time. Keep `NRC_LOG_LEVEL` at
`warn`, `info`, or `debug` to see them; `error` and `fatal` suppress the warnings
but not the histogram. Each warning identifies the
logical `shard`, number of `jobs` in the transaction, `duration_ns` of SQL
`COMMIT`, and SQLite `status` (`0` on success). The warning and histogram cover
executor job commits, not scheduled Chronicle cleanup. Compare the writer queue,
execution and projection-finalization histograms separately. A slow commit does
not by itself distinguish an FTS merge from a checkpoint or slow storage.

Only compact an existing index when repeated spikes point to FTS segment merges.
Do it offline. Stop NRC and any other processes using the database, take a
backup as above, and leave enough free disk space for temporary WAL growth.
If the backup procedure restarted the server, stop it again before proceeding.

For Compose, use the same project, `.env`, and overlays as the deployment; confirm
they mount the live `task-data` volume at `/app/data`. Run from the repository
root and replace `NNN` with the three-digit shard from the warning (for example,
`017` for shard 17). The one-off container uses the server image's SQLite CLI
and the service's normal user. It mounts the helper read-only and does not
start dependency services. The command reads the active generation from the
version-1 SQLite manifest, not from the directory listing. It checks the
manifest header, size and mode, but does not verify the checksum; use it only
on a layout that passed NRC startup validation.

```sh
docker compose --env-file .env -f docker/docker-compose.yml run --rm --no-deps -T \
  --entrypoint /bin/bash \
  -v "$PWD/docker/ticket-fts-optimize.sh:/tmp/ticket-fts-optimize.sh:ro" \
  websocket-server -se -- NNN <<'BASH'
shard=$1
manifest=/app/data/storage-layout.manifest
if [[ ! $shard =~ ^[0-9]{3}$ ]] || (( 10#$shard > 255 )); then
    echo 'Set NNN to the affected shard (000 through 255).' >&2
    exit 2
fi
if [[ $(stat -c %s "$manifest") != 40 ||
      $(od -An -tx1 -N6 "$manifest" | tr -d '[:space:]') != 4e52434c0001 ||
      $(od -An -tx1 -j16 -N1 "$manifest" | tr -d '[:space:]') != 03 ]]; then
    echo 'Expected a version-1 NRC SQLite storage manifest.' >&2
    exit 1
fi
# The manifest stores the generation as an unsigned big-endian u64 at byte 8.
read -r generation < <(od -An -tu8 --endian=big -j8 -N8 "$manifest")
[[ $generation =~ ^[1-9][0-9]*$ ]] || exit 1
printf -v db '/app/data/sharded-%020u/shard_%s/workspace.sqlite3' "$generation" "$shard"
echo "Optimizing $db"
SQLITE3=/opt/sqlite/bin/sqlite3 exec bash /tmp/ticket-fts-optimize.sh "$db"
BASH
```

The script holds NRC's existing `storage-layout.lock` and refuses to run if
another process holds it. It runs FTS5 `optimize` on `ticket_trigrams` with
`synchronous=FULL`.
This is not `PRAGMA optimize`. Save the `sqlite_ticket_fts_optimize` summary in
the maintenance log: it includes shard, elapsed milliseconds, result, exit
status and segment counts before and after. On failure, keep NRC stopped while
you investigate. On success, resume service, check ticket search and compare
slow-commit counts at similar write volumes.

The schema-41 migration optimizes `ticket_rank_trigrams` after backfill. To
compact it later, pass `ticket_rank_trigrams` as the second argument to the
helper. One compaction does not prevent later merges.

## Troubleshooting

Run `docker compose --env-file .env -f docker/docker-compose.yml ps` and check service logs.

- If access fails, check Tailscale enrollment and ACLs, HTTPS certificates,
  matching JWT secrets and workspace membership with full login names.
- If the server fails to start, check the host's io_uring support, memlock limits
  and container policy.
- If Search or AI is unavailable, check that its profile is running. Then check
  its model and provider settings.
