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

Authenticated web routes:

- `GET /organizations`, `GET /organizations/:slug`, `GET /organizations/:slug/settings`
- `GET /organizations/:slug/workspaces/:id`, `GET /organizations/:slug/workspaces/:id/settings`
- `GET /new/org`, `GET /new/session`
- `GET /sessions`, `GET /sessions/start`, `GET /sessions/:id`, `GET /sessions/:id/reviews`, `GET /sessions/:id/reviews/:rid`, `GET /sessions/:id/deploy-review`
- `GET /findings`, `GET /proofs`, `GET /proofs/:id`
- `GET /observability`, `GET /observability/loop`, `GET /observability/benchmark`, `GET /observability/compare`, `GET /observability/costs`, `GET /observability/evals`, `GET /observability/imports`, `GET /observability/memory-quality`, `GET /observability/recommendations`, `GET /observability/trends`, `GET /observability/problems`, `GET /observability/promotions`, `GET /observability/benchmarks/drafts`, `GET /observability/benchmarks/scenarios`, `GET /observability/benchmarks/history`, `GET /observability/regressions`
- `GET /observability/sessions/:id`, `GET /observability/sessions/:id/timeline`, `GET /observability/sessions/:id/memory`, `GET /observability/sessions/:id/export.json`, `GET /observability/sessions/:id/audit-log/:format`
- `GET /me/export.json`, `POST /me/erase` — DSAR self-service export and erasure

## JSON API (`/api/v1`)

Cloud and self-hosted requests require a workspace-bound service-account token.
The bootstrap API token and unauthenticated loopback access are local-only.
Provider and skill management, repository reviews, project bootstrap, and
task/session runner endpoints operate on server files and are available only in
local mode.

A service account needs the matching scope for every read, including lists:
`sessions:read` (sessions, context, improvement), `findings:read`, `proofs:read`
(proofs and benchmark results), `budget:read`, and `memory:read`. Starting or
importing a benchmark run needs `tasks:execute`, and validating against a session
needs `validate:run`. A service account can only create or rotate accounts whose
scopes it holds itself, and cannot skip the budget check when claiming a task.

- Sessions and tasks: `GET /api/v1/sessions`, `POST /api/v1/sessions`, `GET /api/v1/sessions/:id`, `POST /api/v1/sessions/:id/run`, `POST /api/v1/sessions/:session_id/tasks`
- Reviews: `POST /api/v1/reviews`, `GET /api/v1/reviews/:id`, `POST /api/v1/reviews/:id/respond`, `POST /api/v1/review/diff`, `POST /api/v1/review/pr`
- Governance: `POST /api/v1/validate`, `GET /api/v1/findings`, `POST /api/v1/findings`, `POST /api/v1/findings/:id/action`, `POST /api/v1/release/readiness`, `POST /api/v1/governance/install/github`
- Proof and memory: `GET /api/v1/proofs`, `GET /api/v1/proofs/:id`, `GET /api/v1/proof/:task_id`, `GET /api/v1/memory/search`, `POST /api/v1/memory`, `DELETE /api/v1/memory/:id`
- Benchmarks: `GET /api/v1/benchmarks`, `POST /api/v1/benchmarks/runs`, `GET /api/v1/benchmarks/runs/:id`, `POST /api/v1/benchmarks/runs/:id/import`, `GET /api/v1/benchmarks/runs/:id/export`
- Budget and routing: `GET /api/v1/budget`, `POST /api/v1/route-agent`, `GET /api/v1/agents`
- Context and improvement: `GET /api/v1/context`, `POST /api/v1/context`, `GET /api/v1/improvement`, `GET /api/v1/sessions/:id/audit-log`, `GET /api/v1/sessions/:id/graph`, `POST /api/v1/sessions/:id/execute`
- Workspace operations: `GET /api/v1/workspaces/:id/service-accounts`, `POST /api/v1/workspaces/:id/service-accounts`, `GET /api/v1/workspaces/:id/policy-sets`, `POST /api/v1/workspaces/:id/policy-sets`, `GET /api/v1/workspaces/:id/webhooks`, `POST /api/v1/workspaces/:id/webhooks`, `GET /api/v1/workspaces/:id/tool-policy`
- NHI lifecycle: `POST /api/v1/service-accounts/:id/rotate`, `DELETE /api/v1/service-accounts/:id`, `GET /api/v1/service-accounts/:id/events`, `POST /api/v1/webhooks/:id/replay`
- Providers: `GET /api/v1/providers`, `GET /api/v1/providers/status`, `POST /api/v1/providers/default`
- Skills: `GET /api/v1/skills`, `GET /api/v1/skills/targets`, `POST /api/v1/skills/export`, `POST /api/v1/skills/install`, `GET /api/v1/skills/:name`

## Protocol surfaces

Hosted protocol endpoints:

- `GET /.well-known/oauth-protected-resource/mcp`
- `GET /.well-known/oauth-protected-resource`
- `GET /.well-known/oauth-authorization-server`
- `GET /.well-known/agent-card.json`
- `GET /.well-known/agent.json`
- `POST /oauth/token`
- `POST /device_authorization`
- `POST /oauth/device_token`
- `GET /mcp`, `POST /mcp`, `DELETE /mcp`
- `POST /a2a`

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
