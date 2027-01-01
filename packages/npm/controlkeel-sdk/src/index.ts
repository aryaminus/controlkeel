/**
 * ControlKeel Cloud SDK
 *
 * Typed access to the ControlKeel /cloud/v1 governance API.
 *
 * @example
 * ```ts
 * import { ControlKeelClient } from "@aryaminus/controlkeel-sdk";
 *
 * const ck = new ControlKeelClient({
 *   baseUrl: "https://controlkeel.com",
 *   token: process.env.CK_SERVICE_ACCOUNT_TOKEN!,
 * });
 *
 * const accounts = await ck.listServiceAccounts("42");
 * ```
 */

export { ControlKeelClient } from "./client.js";
export { ControlKeelError } from "./error.js";
export type {
  ControlKeelClientOptions,
  SyncRecord,
  SyncPushRequest,
  SyncPushResponse,
  SyncPullRequest,
  SyncPullResponse,
  RegisterEnvelope,
  RegisterResponse,
  ServiceAccount,
  CreateServiceAccountParams,
  CreateServiceAccountResponse,
  Webhook,
  CreateWebhookParams,
  ToolPolicy,
  SetToolPolicyParams,
  PolicySet,
  PolicySetAssignment,
  PolicySetList,
  CreatePolicySetParams,
  TelemetryPayload,
  RuntimeCallbackPayload,
  ErrorResponse,
} from "./types.js";
