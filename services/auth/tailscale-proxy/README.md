# Tailscale proxy

NRC's public gateway: a Go `tsnet` node that verifies Tailscale identity with
WhoIs, issues HS256 JWTs for WebSocket connections, forwards requests to Nginx,
and handles file uploads/downloads and document exports. It serves HTTPS on
port 443 in the tailnet and redirects HTTP on port 80 to HTTPS.

Use the [root quickstart](../../../README.md#quickstart) and
[operations guide](../../../docs/OPERATIONS.md) for deployment, secrets,
workspace membership and trust boundaries. Compose supplies `TS_AUTHKEY` and
persists node state in `/var/lib/tailscale`; enable tailnet MagicDNS and HTTPS.
Incoming identity/service headers are removed before verified identity is injected.
Browser requests must be same-origin; native clients without Origin are supported.

## Optional maintenance gate

Set `NRC_MAINTENANCE_FILE` to enable a gate outside all public HTTP handlers
and the private bot file listener. Without it, behavior is unchanged. The file
contains exactly one of these modes (surrounding whitespace is ignored):

| Mode | Access |
|---|---|
| `closed` | All new requests receive 503 |
| `operator` | Public requests from exact full logins in comma-separated `NRC_MAINTENANCE_OPERATORS`, verified by Tailscale WhoIs on an untagged node; private bot listener remains closed |
| `open` | Normal authentication and workspace authorization apply |

A missing, unreadable or invalid file returns 503 with `Cache-Control: no-store`
and `Retry-After: 60`. The gate never grants workspace access or trusts forwarded
identity headers. Mount the containing directory read-only, and replace the
state file atomically from the host. Do not bind-mount only the state file: an
atomic rename would leave that mount pointing at its old inode. Restrict writes
to the directory and ensure the proxy's runtime UID can read the state.

Changing the file blocks **new requests only**. It does not terminate upgraded
WebSockets or an upload already in progress. Stop the proxy and all other ingress
and writers before taking a consistent snapshot; restarting/recreating the proxy
also ends its existing upgraded connections. Independent ticket/Chronicle ingress
and internal sidecars do not pass this public gate and must remain stopped during
the protected cutover. Nginx restarts do not remove the gate.

`docker/docker-compose.cutover.yml` is an optional final overlay. It requires
explicit server, client and maintenance-capable proxy images, existing data and
attachment volumes, and a pre-existing absolute maintenance directory. Use
immutable image references. It applies the paired volumes to every normal
consumer, including attachment GC, and refuses missing volumes rather than
creating an empty replacement. Resolve Compose configuration before starting
anything; retain the original project, working directory, env files and ordered
overlays. The overlay does not stop services, acquire locks, take snapshots or
decide whether migration or rollback is safe.

For rollback select the old server/client images and fresh paired schema-15
restore volumes. Keep the maintenance-capable proxy while validating the old
stack. Do not remove the gate overlay or open access as a failure trap. Opening
access and restoring automation require a separate acceptance decision.

## Files and directory API

- `POST /upload?workspace=NAME`: multipart `file`, maximum 100 MiB. Returns file
  ID, URL and metadata. Specify workspace on all new uploads; it is mandatory
  with membership restrictions enabled.
- `GET /files/ID`: authenticated download; `?inline=true` requests inline
  disposition. HEAD and byte ranges are supported. Downloads check stored grants,
  not a caller's claim that a file belongs to a workspace.
- `GET /api/users`: sorted, deduplicated nickname directory from Tailscale status
  and observed visitors. This is neither a membership grant nor online presence.

Blobs are content-addressed under `/data/files/att_<32 lowercase hex>`: the first
16 bytes of SHA256 identify the content. Multiple references or uploads can
share one blob. Task/asset metadata lives in NRC's database, not this directory.
Workspace grants live alongside blobs under `.workspace-access/`; back them up
together. Without workspace restrictions, authenticated users share file access.
With restrictions, a file is readable through any one of its authorized workspaces.
Unreferenced blobs are handled by [offline attachment GC](../../../docs/ATTACHMENT_GC.md).

Provision the storage volume before starting the proxy. It must support file and
directory `fsync` and atomic rename. Uploads sync both file contents and the
directories that publish the blob and workspace grant before returning success.
A sync error can leave a complete file visible even though the request failed.
Retrying the same upload checks the bytes and repeats the syncs. Upload success
alone does not create a database reference that protects a blob from offline GC.
Update the proxy and CLI together. Recovery HEAD requests with
`X-NRC-Confirm-Upload: 1` sync the visible blob and storage root before success.
An older proxy ignores this header. Investigate underlying storage errors before
retrying: another successful sync cannot rule out earlier writeback damage.

### Private bot uploads and downloads

`NRC_SEARCH_FILES_ADDR` enables a separate HTTP listener (Compose uses `:8094`).
Search uses its private origin as `FILES_URL` and authenticates
`GET /files/ID?workspace=NAME` with `Authorization: Bearer NRC_BOT_SECRET`.
The secret must be configured; every download also requires an explicit stored
grant for exactly that workspace. Unscoped legacy blobs are denied even in open
mode. This endpoint is never mounted on the public Tailscale mux and must not be
published on the host or routed through Nginx. Leave the address unset to disable
it in standalone deployments. The ticket portal also uses this listener for
`POST /upload?workspace=NAME` (multipart field `file`, same bearer authentication).
Uploads require an explicit valid workspace before reading the body and use the
same blob storage/grants as staff uploads. Requests are capped at 100 MiB + 64 KiB;
multipart staging files are removed. `HEAD /files/ID` is supported too. The
ticket portal applies additional requester/ticket/public-entry authorization
before exposing any download; do not route this private listener to customers.
Search indexes file contents locally; its API
continues to enforce access through the public gateway.

## Existing files in any workspace

Old blobs have no trustworthy workspace information. With any restricted
workspace configured, unscoped files are denied until explicitly assigned or
reuploaded, even if they originally belonged to `workspace1`. Without restrictions
their existing behavior is unchanged. A download query cannot create a grant.

**Do not use the bulk command if old files belong to different workspaces.**
Reupload those files into their correct workspaces instead.

If all unscoped files belong to one known workspace:

1. Stop the proxy and attachment GC.
2. Back up the attachments volume.
3. Use the updated proxy image. From the repository root, run the command below.
   Replace `YOUR_WORKSPACE` with the workspace that owns the files.

```sh
docker compose --env-file .env -f docker/docker-compose.yml run --rm --no-deps tailscale-proxy \
  --assign-legacy-files YOUR_WORKSPACE
```

The command takes an exclusive storage lock. It assigns only active blobs that
have no workspace grant. You can run it again; it does not change existing grants.
It repeats the syncs for an existing matching grant. If a grant directory exists
but has no valid marker, inspect it against the backup before retrying. The
command stops rather than guessing who owns the blob.

After the command succeeds, restart services with the required membership policy.
If the target workspace is not listed in the policy, it remains tailnet-open.
Upgrade old upload clients before you enable restrictions.
There is no automatic file migration.

## Public knowledge-base preparation

The optional publishing sidecar is reached through `/publish/api/...`. Configure
`NRC_PUBLISH_BACKEND` to its trusted private origin (e.g. `http://publish:8094`) and
`NRC_PUBLISH_WORKSPACE` to the sidecar's fixed workspace; the publishing Compose
overlay supplies these values. Unconfigured gateways return 503. A private,
non-default `NRC_JWT_SECRET` shared with the sidecar is required, as is a matching
`NRC_JWT_ISSUER` (default `nrc-tailscale-proxy`). No CLI bearer token is used.

Only listing publications, preparing drafts and inspecting drafts are forwarded.
Every request requires successful WhoIs and membership in the configured workspace
under `NRC_WORKSPACE_ACCESS`; an unlisted workspace remains open to authenticated
tailnet identities. Foreign browser origins, path aliases and caller-supplied
identity/signing headers are refused or stripped. The gateway signs a five-minute
workspace-bound assertion with audience `nrc-publish-agent`; the backend validates
it, so direct identity-header spoofing and normal NRC JWTs cannot bypass the proxy.
The signing key stays infrastructure-only. Reviewer HTML, approval and withdrawal
are not exposed by this route; they retain their separate reviewer credentials.
No publishing route is added to nginx. See `services/bots/nrc-publish/README.md`.

## Subsystem status

The authenticated, same-origin `GET /api/subsystems/{search|ai|publish|metrics}`
routes expose only a sanitized `status`: `ok`, `degraded`, `unavailable`,
`unknown`, or `not_configured`. The footer requests these when opened or refreshed,
not continuously. They are process-health snapshots, not workspace readiness checks.
Metrics' detailed health payload and workspace names never reach the browser.
Only fixed service targets are probed; caller credentials, redirects and arbitrary
target URLs are not forwarded. Probes time out after three seconds.

Enable probes only for deployed services using `NRC_SEARCH_HEALTH_URL`,
`NRC_AI_HEALTH_URL`, `NRC_METRICS_HEALTH_URL` and `NRC_PUBLISH_HEALTH_URL` in the
proxy's environment. Example Compose addresses are `http://search:8090/health`,
`http://ai:8091/health` and `http://metrics-bot:8092/health` (see `.env.example`).
The publishing overlay supplies `http://publish:8093/health` automatically.
Empty values report `not_configured`, not an outage; configured but unreachable
services report `unavailable`. Upstream 401/403/404 responses remain `unknown`,
because health cannot be verified. No publishing admin, mutation or Prometheus
endpoint is exposed by the status routes.

## Newsletter administration

The optional newsletter gateway is `/newsletter/api/...`, configured with
`NRC_NEWSLETTER_BACKEND` (private origin), `NRC_NEWSLETTER_WORKSPACE` and
`NRC_NEWSLETTER_USERS` (full Tailscale login allowlist). Unlike the customer UI
visibility flag, this allowlist **enforces sending/admin permission**. Requests
also require membership under `NRC_WORKSPACE_ACCESS` and an `X-NRC-Workspace`
header matching the configured workspace. Foreign browser origins are denied.
The proxy strips caller assertions and signs a short-lived workspace-bound
`nrc-newsletter` audience assertion; no provider keys reach the browser.

`/api/features` advertises `newsletter:true` and `newsletter_workspace` only
to authorized users of a configured gateway. Only private API routes are
forwarded, never public token pages or provider webhooks. Those use a separate
public listener described in `services/bots/nrc-newsletter/README.md`.

## Monitoring history

`GET /monitoring/history/<monitor-id>/samples`, `/runs` and `/uptime` forward
read-only history queries to the private incident sidecar. Configure
`NRC_MONITOR_HISTORY_BACKEND` as its HTTP(S) origin without a path,
`NRC_MONITOR_HISTORY_WORKSPACE` as its workspace, and `NRC_HISTORY_SECRET` with
the same service token used by that sidecar. One gateway currently serves one
sidecar workspace; it does not route between multiple evaluators.

Requests require authenticated Tailscale identity and `X-NRC-Workspace` matching
the configured workspace. Access follows `NRC_WORKSPACE_ACCESS`: explicitly
restricted workspaces require membership; other workspaces remain tailnet-open.
The existing origin check rejects foreign browser origins. The proxy sends only
its service token upstream, never browser credentials or cookies. Keep the
sidecar listener private; do not expose its service token to browser code.

Query parameters and response data follow the sidecar's History read API.
`/monitoring/history/batch/uptime?ids=12,34&from=...&to=...&resolution=1h`
accepts up to 16 distinct monitor IDs. The gateway validates every requested and
returned ID and keeps the same workspace authorization and reader limits as a
single-monitor request. Batch results distinguish empty history from unavailable
monitors; an envelope-level 422 requires splitting the batch.
`/monitoring/history/<id>/inspector` bundles runs, samples and uptime for one
identity in a single read. It follows the sidecar's Inspector query contract;
the gateway also checks the returned kind and identity. It uses one of the same
two reader slots, not three parallel requests. Deploy endpoint support in both
sidecar and gateway before the client that calls it.
The gateway checks the returned workspace and monitor ID before publishing data,
refuses redirects, allows two concurrent reads, and limits each read to five
seconds and 4 MiB. Invalid or mismatched responses return 502. Backend 400, 404,
422 and 503 statuses are preserved with generic messages; backend bodies and
headers are not forwarded on errors. Responses use `no-store`.

## Development

Requires Go 1.27.4 or newer and a writable attachment/state directory for running
the gateway. A standalone launch also needs its expected `http://nginx:80` backend.
For a complete deployment use Compose, not a bare `go run`.

```sh
# From this directory.
go build .
go test ./...
```
