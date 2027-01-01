defmodule ControlKeelWeb.Router do
  use ControlKeelWeb, :router

  pipeline :browser do
    plug ControlKeelWeb.Plugs.MarkdownNegotiation
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug ControlKeelWeb.Plugs.LoadCurrentUser
    plug ControlKeelWeb.Plugs.RequireCloudMode
    plug :put_root_layout, html: {ControlKeelWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :api do
    plug :accepts, ["json"]
    plug ControlKeelWeb.Plugs.ApiAuth
  end

  pipeline :protocol_api do
    plug :accepts, ["json"]
  end

  pipeline :hosted_mcp do
    plug :accepts, ["json"]
    plug ControlKeelWeb.Plugs.ProtocolAccessAuth, resource: "mcp"
  end

  pipeline :cloud_telemetry_ingest do
    plug :accepts, ["json"]
  end

  # Unauthenticated, token-consuming registration endpoint: JSON plus a per-IP
  # throttle so invitation-token enumeration cannot be driven at full rate.
  pipeline :cloud_register do
    plug :accepts, ["json"]
    plug ControlKeelWeb.Plugs.IpRateLimit, bucket: "cloud_register"
  end

  pipeline :cloud_api_auth do
    plug ControlKeelWeb.Plugs.CloudWorkspaceKeyAuth
    plug ControlKeelWeb.Plugs.CloudRateLimit
  end

  pipeline :hosted_a2a do
    plug :accepts, ["json"]

    plug ControlKeelWeb.Plugs.ProtocolAccessAuth,
      resource: "a2a",
      include_resource_metadata: false
  end

  pipeline :require_cloud_auth do
    plug ControlKeelWeb.Plugs.RequireCloudAuth
  end

  pipeline :require_session_auth do
    plug ControlKeelWeb.Plugs.RequireSessionAuth
  end

  pipeline :proxy_api do
  end

  # Protocol endpoints live above the browser scope on purpose: the
  # ":org_slug" live route below matches any single-segment GET, so scopes
  # defined after it (like this one) would lose "GET /mcp" to it. Keep
  # single-segment protocol GETs ahead of the browser scope.
  scope "/", ControlKeelWeb do
    pipe_through :protocol_api

    get "/.well-known/oauth-protected-resource/mcp", ProtocolController, :protected_resource_mcp
    get "/.well-known/oauth-protected-resource", ProtocolController, :protected_resource_alias
    get "/.well-known/oauth-authorization-server", ProtocolController, :authorization_server
    get "/.well-known/agent-card.json", ProtocolController, :a2a_card
    get "/.well-known/agent.json", ProtocolController, :a2a_card
    post "/oauth/token", OAuthController, :token
    # RFC 7009 token revocation.
    post "/oauth/revoke", OAuthController, :revoke
    # RFC 8628 device authorization grant (CLI sign-in).
    post "/device_authorization", DeviceAuthController, :authorize
    post "/oauth/device_token", DeviceAuthController, :token
    get "/mcp", ProtocolController, :mcp_get
    delete "/mcp", ProtocolController, :mcp_delete
  end

  scope "/", ControlKeelWeb do
    pipe_through :browser

    get "/", PageController, :home

    get "/docs", DocsController, :index
    get "/docs/getting-started", DocsController, :getting_started
    get "/docs/agents", DocsController, :agents
    get "/docs/governance", DocsController, :governance
    get "/docs/observability", DocsController, :observability
    get "/docs/skills", DocsController, :skills

    # Legacy guide URL (removed when the guide moved under /docs).
    get "/getting-started", DocsController, :legacy_redirect
    get "/about", PageController, :about
    get "/contact", PageController, :contact
    get "/privacy", PageController, :privacy
    get "/developers", PageController, :developers

    # Machine-readable resources
    get "/llms.txt", LlmsTxtController, :index
    get "/sitemap.xml", SitemapController, :index

    # Sunset the removed global indexes without letting /:org_slug capture them.
    get "/organizations", PageController, :legacy_global_index_redirect
    get "/sessions", PageController, :legacy_global_index_redirect

    # /policies (Policy Studio) removed when policy sets became org-owned:
    # redirects to the org settings "Policy sets" tab (single-segment, so it
    # must stay ahead of the ":org_slug" catch-all like the sunsets above).
    get "/policies", PageController, :policies_legacy_redirect

    # Public in all modes
    live "/auth/login", AuthLive, :index

    # Specific auth routes must precede parameterized OAuth routes
    # to avoid conflicts (e.g. /auth/logout matching /auth/:provider).
    get "/auth/logout", AuthController, :logout
    get "/auth/invitation/:token", AuthController, :start_invitation

    # OAuth provider sign-in (parameterized — catches /auth/google, /auth/github, etc.)
    get "/auth/:provider/request", OAuthLoginController, :request
    get "/auth/:provider/callback", OAuthLoginController, :callback
    # Tenant-owned OIDC identity providers (issue #267). Must precede the
    # parameterized `:provider` routes above only if slugs collide - "oidc" is
    # a reserved prefix here, so these are unambiguous.
    get "/auth/oidc/:org_slug/:provider_slug/request", OAuthLoginController, :oidc_request
    get "/auth/oidc/:org_slug/:provider_slug/callback", OAuthLoginController, :oidc_callback

    # Public invitation-acceptance page. NOT auth-gated (acceptance requires
    # OAuth but the page itself is viewable to preview the invite).
    live_session :invitations,
      layout: {ControlKeelWeb.Layouts, :invitation} do
      live "/invitations/:token", InvitationLive, :show
    end

    # RFC 8628 device approval page (auth-gated: only a signed-in user can
    # authorize a device against their own account). Standalone surface: no
    # app chrome (sidebar/breadcrumbs) — a centered card layout.
    live_session :device_auth,
      layout: {ControlKeelWeb.Layouts, :device},
      on_mount: [{ControlKeelWeb.LiveAuth, :require_cloud_auth}] do
      live "/device", DeviceAuthLive, :index
    end

    # History of removed global routes (kept here because their GET paths
    # survive as redirects or fall through to the ":org_slug" block):
    # /cloud/projects and /cloud/telemetry removed (owner directive, 10/22:
    # "no cloud routes" — the cloud-project concept is stale; the org is the
    # grouping surface and the org overview is the dashboard). The modules
    # were deleted with the routes; the /cloud/v1/* machine APIs are
    # unaffected — they are the self-host sync/telemetry data plane, not
    # browser surfaces.
    # /policies removed from the router: PolicyStudioLive was org-unowned.
    # Policy set management now lives under org settings
    # (/:org_slug/settings?tab=policy_sets). PolicyStudioLive and its test
    # were deleted together with this route (approved review #1).
    # GET /policies survives as a redirect (declared in the sunset group
    # above) landing on that tab — default org in local mode, the
    # signed-in cloud user's newest org otherwise.
    # /skills removed from the router; GET /skills falls through to the
    # ":org_slug" live block and the invalid-org handler.
    # /dashboard removed from the router: DashboardLive was the last global
    # operator page and its stats were computed across every org. The org
    # overview (/:org_slug) is the dashboard now. GET /dashboard falls
    # through to the ":org_slug" live block and the invalid-org handler —
    # "dashboard" is reserved in Accounts.Org.@reserved_slugs, so no org
    # can ever claim the URL. Regression-tested in router_test.exs.

    # /new/* pages use a standalone headless layout (own
    # NewPagesLayouts module — no sidebar/breadcrumb):
    # top bar + centered wizard column.
    live_session :new_pages,
      layout: {ControlKeelWeb.NewPagesLayouts, :new_pages},
      on_mount: [
        {ControlKeelWeb.LiveAuth, :require_cloud_auth},
        ControlKeelWeb.LayoutDefaults
      ] do
      live "/new/session", NewSessionLive, :new
      live "/new/org", NewOrgLive, :new
    end

    # Legacy org URLs (pre-/:org_slug simplification): the /organizations/:slug
    # shape is the most-shared URL in docs/Slack/CI, so keep it as a redirect
    # rather than a 404. Two-segment, so the single-segment ":org_slug" live
    # route below does not swallow it — kept above that block for readability.
    get "/organizations/:slug", PageController, :org_legacy_redirect
    get "/organizations/:slug/settings", PageController, :org_legacy_redirect

    # Legacy workspace URLs (pre-/:org_slug/workspaces/:ws_slug consolidation):
    # detail/settings lived under /organizations/:slug/workspaces/:id* and the
    # tab pages under /workspaces/:id/*. Numeric ids resolve via
    # LegacyController to the slug-based URL. Multi-segment, so the
    # single-segment ":org_slug" live route below does not swallow them.
    get "/organizations/:slug/workspaces/:id", LegacyController, :workspace
    get "/organizations/:slug/workspaces/:id/settings", LegacyController, :workspace
    get "/workspaces/:id/*rest", LegacyController, :workspace

    # Legacy launcher URL (pre-/new/* rename): the session wizard moved from
    # /sessions/start to /new/session, which accepts the same org_slug/ws_slug
    # scoping params, so the query string is preserved verbatim. Static path,
    # so it must stay ahead of the "/sessions/:id" numeric resolvers below,
    # which would otherwise match "start" as an id.
    get "/sessions/start", PageController, :session_start_legacy_redirect

    # Legacy session URLs (pre-org-scope consolidation): `/sessions/:id` and
    # its `/reviews` and `/deploy-review` subpages now live at
    # `/:org_slug/workspaces/:ws_slug/sessions/:id/*`, so resolve the numeric
    # id (preloading workspace + org) and redirect, preserving the query
    # string. Unknown ids or subpaths 404, mirroring the old routes which had
    # no match for them.
    get "/sessions/:id", LegacyController, :session
    get "/sessions/:id/reviews", LegacyController, :session
    get "/sessions/:id/deploy-review", LegacyController, :session
    get "/sessions/:id/reviews/:rid", LegacyController, :session

    # Global observability page URLs (pre-workspace-scope nesting): kept as
    # auth-aware resolvers that 302 to the visitor's workspace URL, preserving
    # the query string. Defined before the ":org_slug" live block below so the
    # single-segment match does not swallow them.
    get "/observability", PageController, :observability_workspace_redirect
    get "/observability/loop", PageController, :observability_workspace_redirect
    get "/observability/benchmark", PageController, :observability_workspace_redirect
    get "/observability/compare", PageController, :observability_workspace_redirect
    get "/observability/costs", PageController, :observability_workspace_redirect
    get "/observability/evals", PageController, :observability_workspace_redirect
    get "/observability/imports", PageController, :observability_workspace_redirect
    get "/observability/memory-quality", PageController, :observability_workspace_redirect
    get "/observability/recommendations", PageController, :observability_workspace_redirect
    get "/observability/trends", PageController, :observability_workspace_redirect
    get "/observability/problems", PageController, :observability_problems_redirect
    get "/observability/promotions", PageController, :observability_workspace_redirect
    # Pre-consolidation benchmark aliases (never real pages): same resolver,
    # landing on the workspace benchmark page.
    get "/observability/benchmarks/drafts", PageController, :observability_workspace_redirect
    get "/observability/benchmarks/scenarios", PageController, :observability_workspace_redirect
    get "/observability/benchmarks/history", PageController, :observability_workspace_redirect
    get "/observability/regressions", PageController, :observability_workspace_redirect

    # Legacy global proof browser URLs (pre-session-scope nesting): the index
    # and detail now live under the session
    # (`.../sessions/:id/proofs[/:proof_id]`). Kept as auth-aware resolvers
    # that 302 to the session-scoped URL so old bookmarks keep working.
    # Defined before the ":org_slug" live block below so the single-segment
    # match does not swallow "/proofs".
    get "/proofs", PageController, :proofs_redirect
    get "/proofs/:id", PageController, :proofs_redirect

    # Legacy global findings browser URL (pre-session-scope nesting): the
    # index now lives under the session
    # (`.../sessions/:id/findings`). Same auth-aware resolver shape as the
    # proof browser above — old bookmarks 302 to the session-scoped URL.
    # Single-segment, so it must also stay ahead of the ":org_slug" block.
    get "/findings", PageController, :findings_redirect
  end

  # Session export is authenticated in cloud/self_hosted (passthrough in local mode).
  scope "/", ControlKeelWeb do
    pipe_through [:browser, :require_session_auth]

    # Legacy session observability page URLs (pre-org-scope nesting):
    # same gate as the exports so anonymous callers cannot probe
    # session-id validity (302 vs 404) in cloud mode. Local mode passes
    # through, preserving old bookmarks and `controlkeel obs` flows.
    get "/observability/sessions/:id", PageController, :observability_session_redirect
    get "/observability/sessions/:id/timeline", PageController, :observability_session_redirect
    get "/observability/sessions/:id/memory", PageController, :observability_session_redirect

    # Legacy export paths (dual-route for backwards compat): keep functional
    # so existing `controlkeel obs export` downloads and old bookmarks still
    # work, alongside the new org-scoped paths below.
    get "/observability/sessions/:id/export.json", ObservabilityController, :export_session

    get "/observability/sessions/:id/audit-log/:format",
        ObservabilityController,
        :export_audit_log

    # Account settings endpoints (docs/dsar-erasure-plan.md, Slice 3): the
    # user-menu dialog posts erasure and links export here. Backing endpoints
    # only — there is no /account page. Gated by RequireSessionAuth plus the
    # user check inside the controller (the data is inherently per-user);
    # local mode never has a signed-in user, so the feature is cloud-only by
    # construction (RequireCloudMode also blocks /me/* there).
    get "/me/export.json", AccountController, :export_data
    post "/me/erase", AccountController, :erase

    # New org-scoped export paths for the stacked observability page.
    get "/:org_slug/workspaces/:ws_slug/sessions/:id/observability/export.json",
        ObservabilityController,
        :export_session

    get "/:org_slug/workspaces/:ws_slug/sessions/:id/observability/audit-log/:format",
        ObservabilityController,
        :export_audit_log
  end

  scope "/api/v1", ControlKeelWeb do
    pipe_through :api

    get "/sessions", ApiController, :list_sessions
    post "/sessions", ApiController, :create_session
    get "/sessions/:id", ApiController, :get_session
    post "/reviews", ApiController, :create_review
    get "/reviews/:id", ApiController, :get_review
    post "/reviews/:id/respond", ApiController, :respond_review
    get "/domains", ApiController, :list_domains
    get "/context", ApiController, :context
    post "/context", ApiController, :context
    get "/improvement", ApiController, :improvement_summary
    get "/sessions/:id/audit-log", ApiController, :audit_log
    get "/sessions/:id/graph", ApiController, :session_graph
    post "/sessions/:id/execute", ApiController, :execute_session
    get "/workspaces/:id/service-accounts", ApiController, :list_service_accounts
    post "/workspaces/:id/service-accounts", ApiController, :create_service_account
    get "/workspaces/:id/policy-sets", ApiController, :list_workspace_policy_sets
    post "/workspaces/:id/policy-sets", ApiController, :create_policy_set
    post "/workspaces/:id/policy-sets/:policy_set_id/apply", ApiController, :apply_policy_set
    get "/workspaces/:id/webhooks", ApiController, :list_webhooks
    post "/workspaces/:id/webhooks", ApiController, :create_webhook
    get "/workspaces/:id/tool-policy", ApiController, :get_workspace_tool_policy
    put "/workspaces/:id/tool-policy", ApiController, :set_workspace_tool_policy
    post "/service-accounts/:id/rotate", ApiController, :rotate_service_account
    delete "/service-accounts/:id", ApiController, :revoke_service_account
    get "/service-accounts/:id/events", ApiController, :list_nhi_audit_events
    post "/webhooks/:id/replay", ApiController, :replay_webhook
    get "/providers", ApiController, :list_providers
    get "/providers/status", ApiController, :provider_status
    post "/providers/default", ApiController, :set_default_provider
    post "/bootstrap", ApiController, :bootstrap_project
    post "/review/diff", ApiController, :review_diff
    post "/review/pr", ApiController, :review_pr
    post "/release/readiness", ApiController, :release_readiness
    post "/governance/install/github", ApiController, :install_github_governance
    get "/agents", ApiController, :list_agents
    post "/tasks/:id/run", ApiController, :run_task
    post "/sessions/:id/run", ApiController, :run_session
    post "/sessions/:session_id/tasks", ApiController, :create_task
    patch "/tasks/:id", ApiController, :update_task
    post "/tasks/:id/complete", ApiController, :complete_task
    post "/tasks/:id/pause", ApiController, :pause_task
    post "/tasks/:id/resume", ApiController, :resume_task
    post "/tasks/:id/claim", ApiController, :claim_task
    post "/tasks/:id/heartbeat", ApiController, :heartbeat_task
    post "/tasks/:id/checks", ApiController, :task_checks
    post "/tasks/:id/report", ApiController, :report_task
    post "/validate", ApiController, :validate
    get "/findings", API.FindingController, :list_findings
    post "/findings", API.FindingController, :create_finding
    post "/findings/:id/action", API.FindingController, :finding_action
    get "/proofs", ApiController, :list_proofs
    get "/proofs/:id", ApiController, :get_proof
    get "/benchmarks", ApiController, :list_benchmarks
    post "/benchmarks/runs", ApiController, :create_benchmark_run
    get "/benchmarks/runs/:id", ApiController, :get_benchmark_run
    get "/benchmarks/runs/:id/compare", ApiController, :compare_benchmark_run
    post "/benchmarks/runs/:id/import", ApiController, :import_benchmark_result
    get "/benchmarks/runs/:id/export", ApiController, :export_benchmark_run
    get "/observability/status", API.ObservabilityController, :status
    get "/observability/loop", API.ObservabilityController, :loop
    get "/observability/problems", API.ObservabilityController, :problems
    get "/observability/costs", API.ObservabilityController, :costs
    get "/observability/compare", API.ObservabilityController, :compare
    get "/observability/imports", API.ObservabilityController, :imports
    get "/observability/trends", API.ObservabilityController, :trends
    get "/observability/regressions", API.ObservabilityController, :regressions
    get "/observability/recommendations", API.ObservabilityController, :recommendations
    get "/observability/evals", API.ObservabilityController, :evals
    get "/observability/evals/saved", API.ObservabilityController, :saved_evals
    get "/observability/benchmarks/drafts", API.ObservabilityController, :benchmark_drafts
    get "/observability/benchmarks/scenarios", API.ObservabilityController, :benchmark_scenarios
    get "/observability/benchmarks/history", API.ObservabilityController, :benchmark_history
    get "/observability/promotions", API.ObservabilityController, :promotions
    get "/observability/memory-quality", API.ObservabilityController, :memory_quality
    get "/observability/sessions/:id", API.ObservabilityController, :session
    get "/observability/sessions/:id/timeline", API.ObservabilityController, :timeline
    get "/observability/sessions/:id/memory", API.ObservabilityController, :memory
    get "/observability/sessions/:id/export", API.ObservabilityController, :export
    get "/budget", ApiController, :get_budget
    get "/proof/:task_id", ApiController, :proof_bundle
    get "/memory/search", ApiController, :search_memory
    post "/memory", ApiController, :create_memory
    delete "/memory/:id", ApiController, :archive_memory
    post "/route-agent", ApiController, :route_agent
    get "/skills", ApiController, :list_skills
    get "/skills/targets", ApiController, :list_skill_targets
    get "/skills/token-audit", ApiController, :token_audit
    post "/skills/token-audit", ApiController, :token_audit
    get "/skills/download-bundle", ApiController, :download_skill_bundle
    post "/skills/export", ApiController, :export_skills
    post "/skills/install", ApiController, :install_skills
    post "/skills/prune-duplicates", ApiController, :prune_skill_duplicates
    get "/skills/:name", ApiController, :get_skill
  end

  scope "/proxy", ControlKeelWeb do
    pipe_through :proxy_api

    post "/openai/:proxy_token/v1/responses", ProxyController, :openai_responses
    post "/openai/:proxy_token/v1/chat/completions", ProxyController, :openai_chat_completions
    post "/openai/:proxy_token/v1/completions", ProxyController, :openai_completions
    post "/openai/:proxy_token/v1/embeddings", ProxyController, :openai_embeddings
    get "/openai/:proxy_token/v1/models", ProxyController, :openai_models
    post "/anthropic/:proxy_token/v1/messages", ProxyController, :anthropic_messages
    post "/gemini/:proxy_token/v1beta/chat/completions", ProxyController, :gemini_chat_completions
    get "/gemini/:proxy_token/v1beta/openai/models", ProxyController, :gemini_models
    get "/openai/:proxy_token/v1/realtime", ProxySocketController, :openai_realtime
  end

  scope "/", ControlKeelWeb do
    pipe_through :hosted_mcp

    post "/mcp", ProtocolController, :mcp
  end

  scope "/", ControlKeelWeb do
    pipe_through :hosted_a2a

    post "/a2a", ProtocolController, :a2a
  end

  scope "/cloud/v1", ControlKeelWeb do
    pipe_through :cloud_telemetry_ingest

    post "/telemetry", CloudTelemetryController, :ingest
    post "/runtime/callbacks", CloudRuntimeCallbackController, :update
  end

  # Workspace registration is unauthenticated and token-consuming: it
  # distinguishes a valid invite from an invalid one, so it is throttled per IP.
  # Kept out of :cloud_telemetry_ingest's scope because the ingest routes carry
  # legitimate high-volume traffic and must not share this budget.
  scope "/cloud/v1", ControlKeelWeb do
    pipe_through :cloud_register

    post "/workspaces/register", CloudWorkspaceController, :register
  end

  scope "/cloud/v1", ControlKeelWeb do
    pipe_through [:cloud_telemetry_ingest, :cloud_api_auth]

    post "/sync/push", CloudSyncController, :push
    post "/sync/pull", CloudSyncController, :pull

    get "/orgs/:slug/usage", CloudUsageApiController, :show
  end

  if Application.compile_env(:controlkeel, :dev_routes) do
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: ControlKeelWeb.Telemetry
    end
  end

  # Keep org routes after global routes so their catch-all cannot shadow them.
  # The catch-all remains last in the organization live session.
  scope "/", ControlKeelWeb do
    pipe_through :browser

    live_session :organization,
      layout: {ControlKeelWeb.OrganizationLayouts, :organization},
      on_mount: [
        {ControlKeelWeb.LiveAuth, :require_cloud_auth},
        ControlKeelWeb.OrganizationLayoutDefaults
      ] do
      live "/:org_slug", OrganizationDetailLive, :index
      live "/:org_slug/settings", OrganizationSettingsLive, :edit

      # Org-level Workspaces index and Sessions index: the org page keeps the
      # dashboard, while the workspace grid (creation + cards) and the org's
      # cross-workspace session list live on their own routes. Both slugs are
      # in Accounts.Org.@reserved_slugs, so no org can claim these paths.
      live "/:org_slug/workspaces", WorkspaceIndexLive, :index
      live "/:org_slug/sessions", OrgSessionsLive, :index

      live "/:org_slug/workspaces/:ws_slug", WorkspaceDetailLive, :index
      live "/:org_slug/workspaces/:ws_slug/settings", WorkspaceSettingsLive, :show
      live "/:org_slug/workspaces/:ws_slug/repos", WorkspaceReposLive, :index
      live "/:org_slug/workspaces/:ws_slug/service-accounts", WorkspaceServiceAccountsLive, :index
      live "/:org_slug/workspaces/:ws_slug/webhooks", WorkspaceWebhooksLive, :index
      live "/:org_slug/workspaces/:ws_slug/tool-policy", WorkspaceToolPolicyLive, :edit

      # Workspace-scoped benchmark engine (issue: benchmarks-workspace-scope):
      # the former global /benchmarks page, mounted from the URL workspace
      # with the standard WorkspaceScope access checks like the other
      # workspace pages.
      live "/:org_slug/workspaces/:ws_slug/benchmarks", BenchmarksLive, :index

      # Workspace-scoped benchmark run detail (issue: benchmarks-run-scope):
      # the former global /benchmarks/runs/:id page, scoped to the URL
      # workspace like the index. Runs are workspace-bound tenant data
      # (benchmark tenancy), so the page enforces run.workspace_id against
      # the URL workspace. The retired global run URL — like the retired
      # global index — falls through to the ":org_slug" live block and the
      # invalid-org handler ("benchmarks" is reserved, so no org can claim
      # the path).
      live "/:org_slug/workspaces/:ws_slug/benchmarks/runs/:id", BenchmarksLive, :show

      # Workspace-scoped observability (issue: observability-workspace-scope):
      # same LiveViews as the former global `/observability/*` pages, mounted
      # from the URL workspace (`ws_slug` + `org_slug`) instead of the
      # most-recent-session heuristic.
      live "/:org_slug/workspaces/:ws_slug/observability", ObservabilityOverviewLive, :index
      live "/:org_slug/workspaces/:ws_slug/observability/loop", ObservabilityLoopLive, :index

      live "/:org_slug/workspaces/:ws_slug/observability/compare",
           ObservabilityCompareLive,
           :index

      live "/:org_slug/workspaces/:ws_slug/observability/costs", ObservabilityCostsLive, :index
      live "/:org_slug/workspaces/:ws_slug/observability/evals", ObservabilityEvalsLive, :index

      live "/:org_slug/workspaces/:ws_slug/observability/imports",
           ObservabilityImportsLive,
           :index

      live "/:org_slug/workspaces/:ws_slug/observability/memory-quality",
           ObservabilityMemoryQualityLive,
           :index

      live "/:org_slug/workspaces/:ws_slug/observability/recommendations",
           ObservabilityRecommendationsLive,
           :index

      live "/:org_slug/workspaces/:ws_slug/observability/trends", ObservabilityTrendsLive, :index

      live "/:org_slug/workspaces/:ws_slug/observability/promotions",
           ObservabilityPromotionsLive,
           :index

      live "/:org_slug/workspaces/:ws_slug/observability/benchmark",
           ObservabilityBenchmarkLive,
           :index

      live "/:org_slug/workspaces/:ws_slug/sessions/:id", MissionControlLive, :show
      live "/:org_slug/workspaces/:ws_slug/sessions/:id/tasks", SessionTasksLive, :index
      live "/:org_slug/workspaces/:ws_slug/sessions/:id/findings", SessionFindingsLive, :index
      live "/:org_slug/workspaces/:ws_slug/sessions/:id/reviews", SessionReviewsLive, :index
      live "/:org_slug/workspaces/:ws_slug/sessions/:id/deploy-review", DeployReviewLive, :show
      live "/:org_slug/workspaces/:ws_slug/sessions/:id/activity", SessionActivityLive, :show

      live "/:org_slug/workspaces/:ws_slug/sessions/:id/resume-packet",
           SessionResumePacketLive,
           :show

      live "/:org_slug/workspaces/:ws_slug/sessions/:id/connect", SessionConnectLive, :show
      live "/:org_slug/workspaces/:ws_slug/sessions/:id/release", SessionReleaseLive, :show
      live "/:org_slug/workspaces/:ws_slug/sessions/:id/ship", SessionShipLive, :show
      live "/:org_slug/workspaces/:ws_slug/sessions/:id/reviews/:rid", ReviewLive, :show

      live "/:org_slug/workspaces/:ws_slug/sessions/:id/observability",
           SessionObservabilityLive,
           :show

      live "/:org_slug/workspaces/:ws_slug/sessions/:id/proofs",
           SessionProofsLive,
           :index

      live "/:org_slug/workspaces/:ws_slug/sessions/:id/proofs/:proof_id",
           ProofLive,
           :show

      live "/:org_slug/*rest", OrgCatchAllLive, :not_found
    end
  end

  # Catch-all route: returns a real 404 for any unmatched path.
  # This fixes the soft-404 issue where unknown paths returned HTTP 200
  # with the app shell, confusing AI agents into thinking every path exists.
  match :*, "/*path", ControlKeelWeb.FallbackController, :not_found
end
