/**
 * TypeScript type definitions for the ControlKeel /cloud/v1 API.
 *
 * These types mirror the JSON shapes accepted and returned by the
 * ControlKeel cloud API endpoints. They are versioned alongside the
 * SDK package version.
 */

// ── Sync ──────────────────────────────────────────────────────────

/** A single sync record (finding, proof, memory, etc.) pushed to cloud. */
export interface SyncRecord {
  [key: string]: unknown;
  /** Unique id for deduplication. */
  external_id: string;
  /** The kind of record (e.g. "finding", "proof_bundle"). */
  kind: string;
  /** The record's fields, including `external_id`. */
  payload: Record<string, unknown>;
}

export interface SyncPushRequest {
  workspace_id: string;
  records: SyncRecord[];
}

export interface SyncPushResponse {
  /** Records received, including any that were skipped. */
  accepted: number;
  inserted: number;
  updated: number;
  /** Records that were not stored. */
  skipped: number;
  no_change: number;
  conflicts: number;
}

export interface SyncPullRequest {
  workspace_id: string;
  since: string;
}

export interface SyncPullResponse {
  records: SyncRecord[];
  total: number;
}

// ── Workspace registration ─────────────────────────────────────────

export interface RegisterEnvelope {
  /** Ed25519 public key (base64). */
  public_key: string;
  /** Signed challenge (base64). */
  signature: string;
  /** Workspace name hint. */
  name?: string;
  /** Slug hint. */
  slug?: string;
}

export interface RegisterResponse {
  workspace_id: string;
  workspace_key: string;
  slug: string;
}

// ── Service accounts ───────────────────────────────────────────────

export interface ServiceAccount {
  id: number;
  workspace_id: number;
  name: string;
  scopes: string[];
  status: string;
  last_used_at: string | null;
  inserted_at: string;
}

export interface CreateServiceAccountParams {
  name: string;
  scopes?: string[] | Record<string, string[]>;
}

export interface CreateServiceAccountResponse {
  service_account: ServiceAccount;
  token: string;
}

// ── Webhooks ───────────────────────────────────────────────────────

export interface Webhook {
  id: number;
  workspace_id: number;
  name: string;
  url: string;
  subscribed_events: string[];
  status: string;
  inserted_at: string;
}

export interface CreateWebhookParams {
  name: string;
  url: string;
  subscribed_events?: string[];
}

// ── Tool policy ────────────────────────────────────────────────────

export interface ToolPolicy {
  workspace_id: number;
  mode: "inherit" | "allowlist" | "denylist";
  tools: string[];
}

export interface SetToolPolicyParams {
  mode: string;
  tools: string[];
}

// ── Policy sets ────────────────────────────────────────────────────

export interface PolicySet {
  id: number;
  name: string;
  org_id: number | null;
  description: string | null;
  status: string;
  rules_count: number;
  metadata: Record<string, unknown>;
}

export interface PolicySetAssignment {
  id: number;
  workspace_id: number;
  policy_set_id: number;
  precedence: number;
  enabled: boolean;
  policy_set: PolicySet | null;
}

export interface PolicySetList {
  /** Policy sets applied to the workspace. */
  assignments: PolicySetAssignment[];
  /** Policy sets the organization owns. */
  available_policy_sets: PolicySet[];
}

export interface CreatePolicySetParams {
  name: string;
  description?: string;
  rules?: unknown[];
}

// ── Telemetry ──────────────────────────────────────────────────────

export interface TelemetryPayload {
  workspace_id: string;
  events: Array<{
    event_type: string;
    timestamp: string;
    payload: Record<string, unknown>;
  }>;
}

// ── Runtime callbacks ──────────────────────────────────────────────

export interface RuntimeCallbackPayload {
  workspace_id: string;
  session_id?: string;
  task_id?: string;
  event_type: string;
  data: Record<string, unknown>;
}

// ── Generic error response ─────────────────────────────────────────

export interface ErrorResponse {
  error: string;
  message?: string;
  retry_after?: number;
}

// ── Client options ─────────────────────────────────────────────────

export interface ControlKeelClientOptions {
  /** Base URL of the ControlKeel instance (e.g. "https://controlkeel.com"). */
  baseUrl: string;
  /** Bearer token: a signed sync token for `/cloud/v1`, or a service account token for `/api/v1`. */
  token: string;
  /** Max number of automatic retries on 429 / 5xx. Default: 2. */
  maxRetries?: number;
  /** Request timeout in milliseconds. Default: 30000. */
  timeoutMs?: number;
}
