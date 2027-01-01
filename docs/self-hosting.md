# Self-hosting ControlKeel

ControlKeel ships as one Phoenix release. Local mode uses SQLite on a developer
machine; cloud/self-host mode uses Postgres and hosted HTTP endpoints for teams.

Self-host when proof, finding, memory, telemetry, or audit data must stay
inside your own infrastructure. For local-only setup, use
[`docs/getting-started.md`](getting-started.md) instead.

## What self-hosting provides

- Hosted dashboard for missions, findings, reviews, proofs, benchmarks, cloud projects, and observability.
- `/cloud/v1/*` endpoints for workspace registration, telemetry ingest, runtime callbacks, and sync.
- Hosted MCP/A2A protocol surfaces.
- Org membership, service accounts, webhooks, and workspace tool policy.
- The same local governance loop on laptops, which can send telemetry to your own host.

## Fly.io quickstart

ControlKeel ships [`deploy/fly.self-host.toml`](../deploy/fly.self-host.toml) as a starting template.

### Trusted ingress for IP throttling

Requests use the TCP peer address as the IP rate-limit key by default. If the
app sits behind a reverse proxy and needs per-client throttling, set
`CONTROLKEEL_TRUSTED_INGRESS_IPS` to a comma-separated list of that proxy's
exact IPv4 or IPv6 addresses, or CIDRs. Forwarded `x-forwarded-for` values are
honored only when the connecting peer matches this list, and the selected value
must be a valid IP address. Private or loopback addresses are not trusted by
virtue of their range. Keep the proxy addresses stable and configure the
ingress to append the client address to `x-forwarded-for`; otherwise
throttling falls back to the peer address.

The canonical Fly deployment uses Fly Proxy's `Fly-Client-IP` header and binds
the app listener to IPv4 so private IPv6 connections cannot bypass Fly Proxy
and inject that header. Do not configure a broad private network CIDR as a
trusted ingress range.

```bash
# 1. Copy and edit the template
cp deploy/fly.self-host.toml fly.toml
$EDITOR fly.toml  # set app, primary_region, and PHX_HOST

# 2. Create app and Postgres
fly launch --no-deploy --copy-config --name controlkeel-acme
fly postgres create --name controlkeel-acme-db
fly postgres attach controlkeel-acme-db

# 3. Secrets
fly secrets set \
  SECRET_KEY_BASE="$(mix phx.gen.secret)" \
  CK_AUDIT_SIGNING_KEY="$(openssl rand -hex 32)"

# 4. TLS
fly certs create govern.acme.com

# 5. Pre-flight smoke against local release defaults
PHX_HOST=govern.acme.com bash scripts/self_host_smoke.sh

# 6. Deploy
fly deploy

# 7. Post-deploy checks
curl -sS https://govern.acme.com/
fly ssh console -C "/app/bin/controlkeel rpc 'Enum.each(ControlKeel.Cloud.Doctor.format(ControlKeel.Cloud.Doctor.report()), &IO.puts/1)'"
```

Browser sign-in also needs a Google or GitHub OAuth app. Before you deploy, add its client id and
secret with `fly secrets set`; the names are in the table below. The callback URL is
`https://<PHX_HOST>/auth/google/callback` or `https://<PHX_HOST>/auth/github/callback`.

## Enroll developer laptops

```bash
controlkeel cloud connect --enroll https://govern.acme.com --name "alice-mbp"
```

This creates or reuses a local Ed25519 keypair, builds a proof-of-possession
envelope signed with the private key, and registers the workspace with the
self-host endpoint.

With an org invite:

```bash
controlkeel cloud connect --enroll https://govern.acme.com --invite <token>
```

Telemetry is opt-in. Nothing is sent until you set the endpoint and turn it on. The variable must be
set wherever ControlKeel runs:

```bash
export CONTROLKEEL_CLOUD_TELEMETRY_ENDPOINT=https://govern.acme.com/cloud/v1/telemetry
controlkeel telemetry enable --level governance
```

`controlkeel cloud push` and `controlkeel cloud pull` don't work from an enrolled laptop yet.
Enrollment registers the laptop on the server, but doesn't save the local link that sync needs, so
both commands stop with an error. Findings, reviews and memory stay on the laptop.

Disable telemetry locally when needed:

```bash
controlkeel telemetry disable
```

## Offline and air-gapped installs

For networks without outbound internet, build a self-host bundle on a connected
machine and transfer it across the boundary:

```bash
# From a source checkout
MIX_ENV=prod mix release
controlkeel selfhost install-guide > INSTALL.md
controlkeel selfhost pack --output /tmp/ck-bundle.tar.gz
controlkeel selfhost manifest   # lists what the bundle includes
```

On the deploy host, follow `INSTALL.md` from the bundle, then run `controlkeel selfhost verify`.

## Configuration reference

Required in cloud/self-host mode:

| Variable | Purpose | Default |
| --- | --- | --- |
| `CONTROLKEEL_RUNTIME_MODE` | Set to `self_hosted` on your own instance. `cloud` is for controlkeel.com. | `local` |
| `DATABASE_URL` | Postgres connection string. | — |
| `SECRET_KEY_BASE` | Phoenix session signing key. | — |
| `PHX_HOST` | Public hostname developers enroll against. | `localhost` |
| `PHX_SERVER` | Starts the web endpoint in releases. | unset |
| `GOOGLE_OAUTH_CLIENT_ID`, `GOOGLE_OAUTH_CLIENT_SECRET` | Google sign-in. Set this pair or the GitHub pair. | unset |
| `GITHUB_OAUTH_CLIENT_ID`, `GITHUB_OAUTH_CLIENT_SECRET` | GitHub sign-in. Set this pair or the Google pair. | unset |

Optional:

| Variable | Purpose | Default |
| --- | --- | --- |
| `CK_AUDIT_SIGNING_KEY` | HMAC key for signed audit exports. Pass its name when exporting: `--sign --signing-key-env CK_AUDIT_SIGNING_KEY`. | unset |
| `ECTO_USE_SSL` | Enforce TLS for Postgres. | `false` |
| `POOL_SIZE` | DB connection pool size. | `10` |
| `PORT` | Port the web server listens on. | `4000` |
| `PHX_URL_SCHEME`, `PHX_URL_PORT` | Scheme and port used in links. | `https`, `443` |
| `GOOGLE_OAUTH_REDIRECT_URI`, `GITHUB_OAUTH_REDIRECT_URI` | Replace the default callback URL. | from `PHX_HOST` |
| `SESSION_IDLE_TIMEOUT_SECONDS` | Sign people out after this long without activity. | `0` (off) |
| `SESSION_MAX_AGE_SECONDS` | Lifetime of the session cookie. Read when the release is built. | `0` (browser session) |
| `CONTROLKEEL_TRUSTED_INGRESS_IPS` | Proxies whose `x-forwarded-for` is trusted. See above. | unset |
| `CONTROLKEEL_FLY_PROXY_CLIENT_IP` | Use Fly Proxy's `Fly-Client-IP` header. Only behind Fly Proxy. | `false` |
| `CONTROLKEEL_WEBHOOK_ALLOW_PRIVATE` | Let webhooks reach private addresses, such as a service on your own network. | `false` |
| `DNS_CLUSTER_QUERY` | DNS name used to find other nodes. | unset |
| `CONTROLKEEL_HOME` | Where ControlKeel keeps its own files. | home directory |
| `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `OPENROUTER_API_KEY` | Provider keys for model-backed features. | unset |
| `CONTROLKEEL_CLOUD_TELEMETRY_ENDPOINT` | Set on laptops: full URL that telemetry is sent to. | unset |
| `LOGGER_LEVEL` | Logger level. | `info` |

`CONTROLKEEL_LISTEN_ALL` and `CONTROLKEEL_ALLOWED_HOSTS` apply to local mode only
(see [getting started](getting-started.md#1-start-controlkeel)). Hosted modes always
listen on every interface.

`CONTROLKEEL_API_TOKEN` works in local mode only. Hosted API requests use service accounts.

### Service account lifetimes

| Variable | Purpose | Default |
| --- | --- | --- |
| `CONTROLKEEL_SERVICE_ACCOUNT_DEFAULT_DAYS` | Lifetime of a new account that asks for no expiry. | the maximum, or no expiry |
| `CONTROLKEEL_SERVICE_ACCOUNT_MAX_DAYS` | Longest lifetime an account can be given. | no limit |
| `CONTROLKEEL_SERVICE_ACCOUNT_ROTATION_OVERLAP_MINUTES` | How long the old token keeps working after a rotation, up to `1440`. | `0` (stops at once) |
| `CONTROLKEEL_SERVICE_ACCOUNT_DORMANT_DAYS` | Days without use after which an account is shown as unused. Using it again records a `dormant_used` audit event. | `90` |
| `CONTROLKEEL_SERVICE_ACCOUNT_REVOKE_DORMANT` | Set to `true` to refuse and revoke an unused account when somebody tries to use it. | `false` |

An invalid value stops ControlKeel from starting. Existing accounts keep their expiry
until you rotate them; the limits apply then.

If a token leaked and you use an overlap, revoke the account, which ends both tokens at
once. To keep the account, rotate it twice: only the last replaced token gets the overlap.

## Backups and cutover

- Back up Postgres; it owns cloud-side findings, reviews, memory, org data, workspace keys, and telemetry metadata.
- Local SQLite databases remain on developer laptops and are not migrated by a cloud cutover.
- To move from one host to another, enroll each laptop against the new host and update its telemetry endpoint.

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| `cloud doctor` reports the wrong public host | Set `PHX_HOST` and redeploy. |
| Enrollment returns `proof_payload_mismatch` | Sync the laptop clock; proof envelopes are time-bound. |
| Enrollment returns `invalid_invite_token` | Ask an org admin for a fresh invite. |
| Cloud projects show no membership | Accept an invite or have an admin bind the user to the org. |
| `cloud push` or `cloud pull` stops with an error | Expected for now. See [Enroll developer laptops](#enroll-developer-laptops). |
| `cloud doctor` says `DATABASE_URL is not set` | Reattach or reset the Postgres secret. |
