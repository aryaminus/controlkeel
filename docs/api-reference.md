# API Reference

This is a code-aligned map of the stable HTTP surfaces in `ControlKeelWeb.Router`.
Every documented path below is checked against `ControlKeelWeb.Router.__routes__/0`
in `test/controlkeel_web/api_reference_drift_test.exs`. Use `mix phx.routes` when you
need the full development-only route list.

## Human UI

Public entry points:

- `GET /` — home
- `GET /docs`, `GET /docs/getting-started`, `GET /docs/agents`, `GET /docs/governance`, `GET /docs/observability`, `GET /docs/skills` — documentation
- `GET /getting-started` — legacy redirect to `/docs/getting-started`
- `GET /auth/login` — sign-in via configured OAuth/OIDC providers
- `GET /auth/logout` — logout
- `GET /auth/:provider/request`, `GET /auth/:provider/callback` — OAuth login flow
- `GET /auth/oidc/:org_slug/:provider_slug/request`, `GET /auth/oidc/:org_slug/:provider_slug/callback` — tenant OIDC login flow
- `GET /invitations/:token`, `GET /auth/invitation/:token` — invitation acceptance
- `GET /device` — CLI OAuth device authorization (RFC 8628)

Authenticated pages:

- `GET /new/org`, `GET /new/session`
- `GET /:org_slug`, `GET /:org_slug/settings`, `GET /:org_slug/workspaces`, `GET /:org_slug/sessions`
- `GET /:org_slug/workspaces/:ws_slug`, and below it: `GET /:org_slug/workspaces/:ws_slug/settings`, `GET /:org_slug/workspaces/:ws_slug/repos`, `GET /:org_slug/workspaces/:ws_slug/service-accounts`, `GET /:org_slug/workspaces/:ws_slug/webhooks`, `GET /:org_slug/workspaces/:ws_slug/tool-policy`, `GET /:org_slug/workspaces/:ws_slug/benchmarks`, `GET /:org_slug/workspaces/:ws_slug/observability`
- `GET /:org_slug/workspaces/:ws_slug/sessions/:id`, and below it: `GET /:org_slug/workspaces/:ws_slug/sessions/:id/tasks`, `GET /:org_slug/workspaces/:ws_slug/sessions/:id/findings`, `GET /:org_slug/workspaces/:ws_slug/sessions/:id/reviews`, `GET /:org_slug/workspaces/:ws_slug/sessions/:id/proofs`, `GET /:org_slug/workspaces/:ws_slug/sessions/:id/ship`, `GET /:org_slug/workspaces/:ws_slug/sessions/:id/release`, `GET /:org_slug/workspaces/:ws_slug/sessions/:id/observability`
- `GET /me/export.json`, `POST /me/erase` — DSAR self-service export and erasure

Legacy redirects to the pages above:

- `GET /organizations`, `GET /organizations/:slug`, `GET /organizations/:slug/settings`, `GET /organizations/:slug/workspaces/:id`, `GET /organizations/:slug/workspaces/:id/settings`
- `GET /sessions`, `GET /sessions/start`, `GET /sessions/:id`, `GET /sessions/:id/reviews`, `GET /sessions/:id/reviews/:rid`, `GET /sessions/:id/deploy-review`
- `GET /findings`, `GET /proofs`, `GET /proofs/:id`
- `GET /observability` and the pages under it, such as `GET /observability/costs` and `GET /observability/sessions/:id`

## JSON API (`/api/v1`)

Cloud and self-hosted requests require a workspace-bound service-account token.
The bootstrap API token and unauthenticated loopback access are local-only.
Provider and skill management, repository reviews, project bootstrap, and
task/session runner endpoints operate on server files and are available only in
local mode.

Service-account scopes:

- `sessions:read`, `sessions:write`
- `tasks:read`, `tasks:claim`, `tasks:execute`, `tasks:report`
- `findings:read`, `findings:write`
- `reviews:read`, `reviews:write`
- `proofs:read`
- `validate:run`
- `memory:read`, `memory:write`
- `budget:read`
- `cost:read`
- `audit:read`; `audit:export` for the HTML audit log
- `service_accounts:read`, `service_accounts:write`
- `policy_sets:read`, `policy_sets:write`
- `webhooks:read`, `webhooks:write`
- `workspace:read`, `workspace:write`

Most of these names are plural. Hosted MCP uses its own, such as `finding:write`; see [support-matrix.md](support-matrix.md#hosted-mcp).

A service account needs the matching scope for every read, including lists:
`sessions:read` (sessions, context, improvement), `findings:read`, `proofs:read`
(proofs and benchmark results), `budget:read`, `cost:read`, and `memory:read`. Starting or
importing a benchmark run needs `tasks:execute`, and validating against a session
needs `validate:run`. A service account can only create or rotate accounts whose
scopes it holds itself, and cannot skip the budget check when claiming a task.

`POST /api/v1/workspaces/:id/service-accounts` takes an optional `expires_in_days`
(1 to 36500) or `expires_at` (ISO 8601). Without one, the server's default lifetime
applies; an expiry past the server's maximum gets `422`. Rotating keeps the expiry, or
shortens it to those limits. If the server allows a rotation overlap, the response's
`previous_token_expires_at` says how long the old token still works; that token can't
create or rotate accounts. `dormant` marks accounts that have not been used for a long
time. See [self-hosting.md](self-hosting.md#service-account-lifetimes) for the settings.

Endpoints:

- Sessions and tasks: `GET /api/v1/sessions`, `POST /api/v1/sessions`, `GET /api/v1/sessions/:id`, `POST /api/v1/sessions/:id/run`, `POST /api/v1/sessions/:session_id/tasks`, `PATCH /api/v1/tasks/:id`, `POST /api/v1/tasks/:id/run`, `POST /api/v1/tasks/:id/complete`, `POST /api/v1/tasks/:id/pause`, `POST /api/v1/tasks/:id/resume`, `POST /api/v1/tasks/:id/claim`, `POST /api/v1/tasks/:id/heartbeat`, `POST /api/v1/tasks/:id/checks`, `POST /api/v1/tasks/:id/report`
- Reviews: `POST /api/v1/reviews`, `GET /api/v1/reviews/:id`, `POST /api/v1/reviews/:id/respond`, `POST /api/v1/review/diff`, `POST /api/v1/review/pr`
- Governance: `POST /api/v1/validate`, `GET /api/v1/findings`, `POST /api/v1/findings`, `POST /api/v1/findings/:id/action`, `POST /api/v1/release/readiness`, `POST /api/v1/governance/install/github`
- Proof and memory: `GET /api/v1/proofs`, `GET /api/v1/proofs/:id`, `GET /api/v1/proof/:task_id`, `GET /api/v1/memory/search`, `POST /api/v1/memory`, `DELETE /api/v1/memory/:id`
- Benchmarks: `GET /api/v1/benchmarks`, `POST /api/v1/benchmarks/runs`, `GET /api/v1/benchmarks/runs/:id`, `POST /api/v1/benchmarks/runs/:id/import`, `GET /api/v1/benchmarks/runs/:id/export`, `GET /api/v1/benchmarks/runs/:id/compare`
- Observability (read-only): `GET /api/v1/observability/status`, `GET /api/v1/observability/loop`, `GET /api/v1/observability/problems`, `GET /api/v1/observability/costs`, `GET /api/v1/observability/compare`, `GET /api/v1/observability/imports`, `GET /api/v1/observability/trends`, `GET /api/v1/observability/regressions`, `GET /api/v1/observability/recommendations`, `GET /api/v1/observability/evals`, `GET /api/v1/observability/evals/saved`, `GET /api/v1/observability/benchmarks/drafts`, `GET /api/v1/observability/benchmarks/scenarios`, `GET /api/v1/observability/benchmarks/history`, `GET /api/v1/observability/promotions`, `GET /api/v1/observability/memory-quality`, `GET /api/v1/observability/sessions/:id`, `GET /api/v1/observability/sessions/:id/timeline`, `GET /api/v1/observability/sessions/:id/memory`, `GET /api/v1/observability/sessions/:id/export`
- Budget and routing: `GET /api/v1/budget`, `POST /api/v1/route-agent`, `GET /api/v1/agents`
- Context and improvement: `GET /api/v1/domains`, `POST /api/v1/bootstrap`, `GET /api/v1/context`, `POST /api/v1/context`, `GET /api/v1/improvement`, `GET /api/v1/sessions/:id/audit-log`, `GET /api/v1/sessions/:id/graph`, `POST /api/v1/sessions/:id/execute`
- Workspace operations: `GET /api/v1/workspaces/:id/service-accounts`, `POST /api/v1/workspaces/:id/service-accounts`, `GET /api/v1/workspaces/:id/policy-sets`, `POST /api/v1/workspaces/:id/policy-sets`, `POST /api/v1/workspaces/:id/policy-sets/:policy_set_id/apply`, `GET /api/v1/workspaces/:id/webhooks`, `POST /api/v1/workspaces/:id/webhooks`, `GET /api/v1/workspaces/:id/tool-policy`, `PUT /api/v1/workspaces/:id/tool-policy`
- NHI lifecycle: `POST /api/v1/service-accounts/:id/rotate`, `DELETE /api/v1/service-accounts/:id`, `GET /api/v1/service-accounts/:id/events`, `POST /api/v1/webhooks/:id/replay`
- Providers: `GET /api/v1/providers`, `GET /api/v1/providers/status`, `POST /api/v1/providers/default`
- Skills: `GET /api/v1/skills`, `GET /api/v1/skills/targets`, `POST /api/v1/skills/export`, `POST /api/v1/skills/install`, `GET /api/v1/skills/token-audit`, `POST /api/v1/skills/token-audit`, `POST /api/v1/skills/prune-duplicates`, `GET /api/v1/skills/download-bundle`, `GET /api/v1/skills/:name`

A record in another workspace returns 404, like one that does not exist. Proof and benchmark content has secrets redacted. `GET /api/v1/proof/:task_id` returns the latest proof of a task, or 404 if it has none yet.

The observability endpoints return the same JSON as the matching `controlkeel obs` command. They cover the caller's own workspace, and secrets are redacted. `status` is the workspace overview. `recommendations` and `loop` leave out the audit of local rule and skill files. A session in another workspace returns 404, like one that does not exist.

| Endpoints under `/api/v1/observability` | Scope |
| --- | --- |
| `status`, `loop`, `trends`, `recommendations`, `sessions/:id`, `sessions/:id/export` | all five scopes below |
| `imports`, `sessions/:id/timeline` | `sessions:read` |
| `problems`, `evals`, `evals/saved` | `findings:read` |
| `costs`, `compare` | `cost:read` |
| `regressions`, `promotions`, `benchmarks/*` | `proofs:read` |
| `memory-quality`, `sessions/:id/memory` | `memory:read` |

Lists take `limit`, up to 100 (20 for `status`, `loop` and `recommendations`). `trends` takes `days` up to 90 and `regressions` up to 365. `costs` and `compare` take `by`: `model`, `tool`, `source` or `provider`. `memory-quality` takes `stale_days`.

The audit log takes `format=json`, `csv` or `html`. If you need a PDF, print the HTML from a browser.

## Protocol surfaces

Hosted protocol endpoints:

- `GET /.well-known/oauth-protected-resource/mcp`
- `GET /.well-known/oauth-protected-resource`
- `GET /.well-known/oauth-authorization-server`
- `GET /.well-known/agent-card.json`
- `GET /.well-known/agent.json`
- `POST /oauth/token`
- `POST /oauth/revoke`
- `POST /device_authorization`
- `POST /oauth/device_token`
- `GET /mcp`, `POST /mcp`, `DELETE /mcp`
- `POST /a2a`

`POST /oauth/revoke` ends one access token before it expires. Send the account's
`client_id` and `client_secret` as for `/oauth/token`, and the access token as `token`.
It answers `200` for any token, but only revokes one that belongs to that account.

Provider proxy endpoints:

- `POST /proxy/openai/:proxy_token/v1/responses`
- `POST /proxy/openai/:proxy_token/v1/chat/completions`
- `POST /proxy/openai/:proxy_token/v1/completions`
- `POST /proxy/openai/:proxy_token/v1/embeddings`
- `GET /proxy/openai/:proxy_token/v1/models`
- `GET /proxy/openai/:proxy_token/v1/realtime`
- `POST /proxy/anthropic/:proxy_token/v1/messages`
- `POST /proxy/gemini/:proxy_token/v1beta/chat/completions`
- `GET /proxy/gemini/:proxy_token/v1beta/openai/models`

## Cloud sync and runtime callbacks

Cloud/self-host sync endpoints:

- `POST /cloud/v1/telemetry`
- `POST /cloud/v1/runtime/callbacks`
- `POST /cloud/v1/workspaces/register`
- `POST /cloud/v1/sync/push`
- `POST /cloud/v1/sync/pull`
- `GET /cloud/v1/orgs/:slug/usage`

## Drift rule

`test/controlkeel_web/api_reference_drift_test.exs` fails CI if any documented
`METHOD /path` entry in this file no longer matches `ControlKeelWeb.Router`.
