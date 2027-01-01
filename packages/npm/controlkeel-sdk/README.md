# @aryaminus/controlkeel-sdk

TypeScript SDK for the [ControlKeel](https://github.com/aryaminus/controlkeel) cloud governance API.

This package is a hosted API client, not the local CLI or local stdio MCP server. Hosted MCP uses service-account OAuth and exposes a narrower scope-authorized tool set than local stdio MCP.

## Install

```bash
npm install @aryaminus/controlkeel-sdk
```

## Quick start

```ts
import { ControlKeelClient } from "@aryaminus/controlkeel-sdk";

const ck = new ControlKeelClient({
  baseUrl: "https://controlkeel.com",
  token: process.env.CK_SERVICE_ACCOUNT_TOKEN!,
});

const accounts = await ck.listServiceAccounts("42");
const { assignments } = await ck.listPolicySets("42");
```

## Tokens

The two parts of the API take different tokens, so use a separate client for each.

- `/api/v1/*` takes a service account token. Create one in your workspace's service account settings.
- `/cloud/v1/*` takes a token signed with an enrolled workspace's Ed25519 key. It is valid for 5 minutes. The SDK doesn't create it. `registerWorkspace` needs no token.

## Pushing records

Each record needs `external_id`, `kind` and `payload`. Here `sync` is a client with a signed token:

```ts
const result = await sync.syncPush("ws_...", [
  {
    external_id: "f-001",
    kind: "finding",
    payload: {
      external_id: "f-001",
      session_id: 12, // a session in this workspace, on the server
      title: "Missing auth check",
      severity: "high",
      category: "security",
      rule_id: "custom.missing_auth",
      plain_message: "The endpoint does not check who is calling.",
      status: "open",
      auto_resolved: false,
      metadata: {},
    },
  },
]);
console.log(result.inserted, result.updated, result.skipped);

const { records } = await sync.syncPull("ws_...", "2026-05-29T00:00:00Z");
```

`accepted` counts every record received. Check `skipped` too: records with missing fields, or from another workspace, are skipped without an error.

## API

### Sync

| Method | Endpoint | Description |
|---|---|---|
| `syncPush(workspaceId, records)` | POST `/cloud/v1/sync/push` | Push records to cloud |
| `syncPull(workspaceId, since)` | POST `/cloud/v1/sync/pull` | Pull records since ISO timestamp |

### Workspace

| Method | Endpoint | Description |
|---|---|---|
| `registerWorkspace(envelope)` | POST `/cloud/v1/workspaces/register` | Register a new workspace |

### Service accounts

| Method | Endpoint | Description |
|---|---|---|
| `listServiceAccounts(workspaceId)` | GET `/api/v1/workspaces/:id/service-accounts` | List service accounts |
| `createServiceAccount(workspaceId, params)` | POST `/api/v1/workspaces/:id/service-accounts` | Create (token shown once) |

### Webhooks

| Method | Endpoint | Description |
|---|---|---|
| `listWebhooks(workspaceId)` | GET `/api/v1/workspaces/:id/webhooks` | List webhooks |
| `createWebhook(workspaceId, params)` | POST `/api/v1/workspaces/:id/webhooks` | Create a webhook |

### Tool policy

| Method | Endpoint | Description |
|---|---|---|
| `getToolPolicy(workspaceId)` | GET `/api/v1/workspaces/:id/tool-policy` | Get current policy |
| `setToolPolicy(workspaceId, params)` | PUT `/api/v1/workspaces/:id/tool-policy` | Set policy mode + tools |

### Policy sets

| Method | Endpoint | Description |
|---|---|---|
| `listPolicySets(workspaceId)` | GET `/api/v1/workspaces/:id/policy-sets` | List applied and available policy sets |
| `createPolicySet(workspaceId, params)` | POST `/api/v1/workspaces/:id/policy-sets` | Create a policy set |
| `applyPolicySet(workspaceId, policySetId)` | POST `/api/v1/workspaces/:id/policy-sets/:psId/apply` | Apply to workspace |

### Telemetry

| Method | Endpoint | Description |
|---|---|---|
| `ingestTelemetry(payload)` | POST `/cloud/v1/telemetry` | Ingest telemetry events |
| `postRuntimeCallback(payload)` | POST `/cloud/v1/runtime/callbacks` | Post runtime callback |

## Error handling

```ts
import { ControlKeelError } from "@aryaminus/controlkeel-sdk";

try {
  await ck.syncPush("ws-123", records);
} catch (err) {
  if (err instanceof ControlKeelError) {
    console.error(`API error ${err.status}: ${err.body}`);
    if (err.retryAfter) {
      console.log(`Rate limited. Retry after ${err.retryAfter}s.`);
    }
  }
}
```

The SDK automatically retries on 429 and 5xx responses (up to `maxRetries`, default 2). It respects the `Retry-After` header from the ControlKeel rate limiter.

## Options

```ts
const ck = new ControlKeelClient({
  baseUrl: "https://controlkeel.com",  // Required
  token: serviceAccountToken,          // Required (see Tokens)
  maxRetries: 3,                       // Default: 2
  timeoutMs: 60_000,                   // Default: 30000
});
```

## Requirements

- Node.js 18+ (uses native `fetch`)
- Zero runtime dependencies

## License

Apache-2.0
