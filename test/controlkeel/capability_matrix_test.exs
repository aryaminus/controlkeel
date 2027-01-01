defmodule ControlKeel.CapabilityMatrixTest do
  @moduledoc """
  Compares docs/capability-matrix.md with the real CLI commands, MCP tools and
  routes. Something new must be listed in `@inventory` under its capability.
  """

  use ControlKeelWeb.ConnCase, async: true

  import ControlKeel.MissionFixtures
  import ControlKeel.PlatformFixtures

  alias ControlKeel.Authz.Scopes
  alias ControlKeel.CLI.Catalog
  alias ControlKeel.MCP.{AskPerson, Protocol}
  alias ControlKeel.Mcp.{ProtocolAccess, ProtocolInterop}

  @doc_path Path.expand("../../docs/capability-matrix.md", __DIR__)
  @surfaces [:cli, :local_mcp, :hosted_mcp, :api, :web]

  # Paths are shortened: `/api/v1` is left out, WS is
  # `/:org_slug/workspaces/:ws_slug` and S is `WS/sessions/:id`.
  @api_prefixes ~w(/api/ /proxy/ /cloud/ /mcp /a2a /.well-known/ /oauth/ /device_authorization)

  @inventory %{
    "Setup and attach" => %{
      cli: ~w(init setup bootstrap attach attach_doctor detach agents_discover agents_doctor
              agents_list),
      mcp: ~w(ck_attach ck_mcp_discover),
      api: ["POST /bootstrap", "GET /agents"],
      web: ["GET S/connect"]
    },
    "Program and server" => %{
      cli: ~w(serve help version doctor capabilities agent_commands update status watch mcp
              mcp_guardrails_list
              mcp_registry_check mcp_registry_list registry_status_acp registry_sync_acp
              tool_groups_suggest),
      mcp: ~w(ck_load_resources)
    },
    "Sign-in" => %{
      cli: ~w(login logout whoami),
      api: [
        "POST /oauth/token",
        "POST /oauth/revoke",
        "POST /oauth/device_token",
        "POST /device_authorization"
      ],
      web: [
        "GET /auth/login",
        "GET /auth/logout",
        "GET /auth/:provider/request",
        "GET /auth/:provider/callback",
        "GET /auth/oidc/:org_slug/:provider_slug/request",
        "GET /auth/oidc/:org_slug/:provider_slug/callback",
        "GET /device"
      ]
    },
    "Context" => %{
      cli: ~w(context),
      mcp: ~w(ck_context ck_context_pack ck_result_peek),
      api: ["GET /context", "POST /context", "GET /domains"],
      web: ["GET S/resume-packet"]
    },
    "Validation" => %{
      cli: ~w(validate precommit_check precommit_install precommit_uninstall),
      mcp: ~w(ck_validate),
      api: ["POST /validate"]
    },
    "Findings" => %{
      cli: ~w(findings findings_translate),
      mcp: ~w(ck_finding),
      api: ["GET /findings", "POST /findings"],
      web: ["GET S/findings"]
    },
    "Clearing findings" => %{
      cli: ~w(approve allow),
      mcp: ~w(ck_allow_command),
      api: ["POST /findings/:id/action"],
      web: ["GET S/findings"]
    },
    "Review requests" => %{
      cli: ~w(review_plan_submit review_plan_open review_plan_wait review_diff review_pr
              review_socket),
      mcp: ~w(ck_review_submit ck_review_status),
      api: ["POST /reviews", "GET /reviews/:id", "POST /review/diff", "POST /review/pr"],
      web: ["GET S/reviews"]
    },
    "Review approval" => %{
      cli: ~w(review_plan_respond),
      mcp: ~w(ck_review_feedback),
      api: ["POST /reviews/:id/respond"],
      web: ["GET S/reviews/:rid"]
    },
    "Sessions" => %{
      cli: ~w(session_list session_switch),
      mcp: ~w(ck_session ck_session_digest),
      api: ["GET /sessions", "POST /sessions", "GET /sessions/:id"],
      web: ["GET /:org_slug/sessions", "GET /new/session", "GET S", "GET S/activity"]
    },
    "Tasks" => %{
      cli: ~w(task_claim task_heartbeat task_checks task_report task_complete pause resume
              progress),
      mcp: ~w(ck_task ck_goal),
      api: [
        "POST /sessions/:session_id/tasks",
        "PATCH /tasks/:id",
        "POST /tasks/:id/complete",
        "POST /tasks/:id/pause",
        "POST /tasks/:id/resume",
        "POST /tasks/:id/claim",
        "POST /tasks/:id/heartbeat",
        "POST /tasks/:id/checks",
        "POST /tasks/:id/report"
      ],
      web: ["GET S/tasks"]
    },
    "Running and routing agents" => %{
      cli: ~w(run_task run_session run_cloud_agent execute_session route_agent worker_start
              runtime_export),
      mcp: ~w(ck_route ck_delegate ck_workspace_agent ck_copilot),
      api: [
        "POST /tasks/:id/run",
        "POST /sessions/:id/run",
        "POST /sessions/:id/execute",
        "POST /route-agent"
      ]
    },
    "Proofs" => %{
      cli: ~w(proofs proof proof_verify),
      mcp: ~w(ck_proof_read),
      api: ["GET /proofs", "GET /proofs/:id", "GET /proof/:task_id"],
      web: ["GET S/proofs", "GET S/proofs/:proof_id"]
    },
    "Benchmark results" => %{
      cli: ~w(benchmark_list benchmark_show benchmark_compare benchmark_export eval_list),
      mcp: ~w(ck_benchmark_list ck_benchmark_result_read),
      api: [
        "GET /benchmarks",
        "GET /benchmarks/runs/:id",
        "GET /benchmarks/runs/:id/compare",
        "GET /benchmarks/runs/:id/export"
      ],
      web: ["GET WS/benchmarks", "GET WS/benchmarks/runs/:id"]
    },
    "Running benchmarks" => %{
      cli: ~w(benchmark_run benchmark_import eval_run obs_benchmark_run),
      api: ["POST /benchmarks/runs", "POST /benchmarks/runs/:id/import"],
      web: ["GET WS/benchmarks"]
    },
    "Observability reports" => %{
      cli: ~w(obs_status obs_run obs_loop_status obs_problems obs_costs obs_imports obs_trends
              obs_regressions obs_recommend obs_evals obs_evals_persisted obs_benchmark_drafts
              obs_benchmark_scenarios obs_benchmark_history obs_promotions obs_compare
              obs_timeline obs_memory obs_memory_quality obs_export),
      mcp: ~w(ck_observability ck_failure_clusters ck_tool_health),
      api: [
        "GET /observability/status",
        "GET /observability/loop",
        "GET /observability/problems",
        "GET /observability/costs",
        "GET /observability/compare",
        "GET /observability/imports",
        "GET /observability/trends",
        "GET /observability/regressions",
        "GET /observability/recommendations",
        "GET /observability/evals",
        "GET /observability/evals/saved",
        "GET /observability/benchmarks/drafts",
        "GET /observability/benchmarks/scenarios",
        "GET /observability/benchmarks/history",
        "GET /observability/promotions",
        "GET /observability/memory-quality",
        "GET /observability/sessions/:id",
        "GET /observability/sessions/:id/timeline",
        "GET /observability/sessions/:id/memory",
        "GET /observability/sessions/:id/export"
      ],
      web: [
        "GET WS/observability",
        "GET WS/observability/loop",
        "GET WS/observability/compare",
        "GET WS/observability/costs",
        "GET WS/observability/evals",
        "GET WS/observability/imports",
        "GET WS/observability/memory-quality",
        "GET WS/observability/recommendations",
        "GET WS/observability/trends",
        "GET WS/observability/promotions",
        "GET WS/observability/benchmark",
        "GET S/observability",
        "GET S/observability/export.json",
        "GET /observability/sessions/:id/export.json"
      ]
    },
    "Changing the learning loop" => %{
      cli: ~w(obs_evals_save obs_benchmark_draft obs_benchmark_approve obs_benchmark_reject
              obs_benchmark_archive obs_benchmark_materialize obs_import baseline_compute),
      web: ["GET WS/observability/evals", "GET WS/observability/benchmark"]
    },
    "Audit log and history" => %{
      cli: ~w(audit_log audit_export graph_show),
      mcp: ~w(ck_trace_packet ck_experience_index ck_experience_read ck_experience_search),
      api: ["GET /sessions/:id/audit-log", "GET /sessions/:id/graph"],
      web: [
        "GET S/observability/audit-log/:format",
        "GET /observability/sessions/:id/audit-log/:format"
      ]
    },
    "Release and deployment" => %{
      cli: ~w(release_ready deploy_analyze deploy_cost deploy_dns deploy_migration
              deploy_scaling),
      mcp: ~w(ck_deployment_advisor),
      api: ["POST /release/readiness"],
      web: ["GET S/release", "GET S/ship", "GET S/deploy-review"]
    },
    "Memory" => %{
      cli: ~w(memory_search),
      mcp: ~w(ck_memory_search ck_memory_record ck_memory_archive),
      api: ["GET /memory/search", "POST /memory", "DELETE /memory/:id"]
    },
    "Budget and spend" => %{
      cli: ~w(org_budget_show cost_optimize cost_compare token_audit),
      mcp: ~w(ck_budget ck_cost_optimizer ck_token_audit),
      api: ["GET /budget"]
    },
    "Budget caps" => %{cli: ~w(org_budget_set), web: ["GET /:org_slug/settings"]},
    "Membership and roles" => %{
      cli: ~w(org_invite org_members user_create),
      web: [
        "GET /:org_slug/settings",
        "GET /invitations/:token",
        "GET /auth/invitation/:token"
      ]
    },
    "Organizations and workspaces" => %{
      cli: ~w(org_create org_list workspace_create),
      web: [
        "GET /new/org",
        "GET /:org_slug",
        "GET /:org_slug/workspaces",
        "GET WS"
      ]
    },
    "Policy sets" => %{
      cli: ~w(policy_set_create policy_set_list policy_set_apply),
      api: [
        "GET /workspaces/:id/policy-sets",
        "POST /workspaces/:id/policy-sets",
        "POST /workspaces/:id/policy-sets/:policy_set_id/apply"
      ],
      web: ["GET /:org_slug/settings", "GET WS/settings"]
    },
    "Service accounts" => %{
      cli: ~w(service_account_create service_account_list service_account_revoke
              service_account_rotate),
      api: [
        "GET /workspaces/:id/service-accounts",
        "POST /workspaces/:id/service-accounts",
        "POST /service-accounts/:id/rotate",
        "DELETE /service-accounts/:id",
        "GET /service-accounts/:id/events"
      ],
      web: ["GET WS/service-accounts"]
    },
    "Workspace tool policy" => %{
      cli: ~w(workspace_tool_policy_get workspace_tool_policy_set),
      api: ["GET /workspaces/:id/tool-policy", "PUT /workspaces/:id/tool-policy"],
      web: ["GET WS/settings", "GET WS/tool-policy"]
    },
    "Webhooks" => %{
      cli: ~w(webhook_create webhook_list webhook_replay),
      api: [
        "GET /workspaces/:id/webhooks",
        "POST /workspaces/:id/webhooks",
        "POST /webhooks/:id/replay"
      ],
      web: ["GET WS/webhooks"]
    },
    "Model providers" => %{
      cli: ~w(provider_list provider_show provider_doctor provider_default provider_set_key
              provider_set_base_url provider_set_model provider_set_fallback_chain),
      api: ["GET /providers", "GET /providers/status", "POST /providers/default"]
    },
    "Skills and plugins" => %{
      cli: ~w(skills_list skills_validate skills_export skills_install skills_doctor
              plugin_export plugin_install),
      mcp: ~w(ck_skill_list ck_skill_load ck_skill_validate ck_skill_evolution),
      api: [
        "GET /skills",
        "GET /skills/:name",
        "GET /skills/targets",
        "GET /skills/token-audit",
        "POST /skills/token-audit",
        "GET /skills/download-bundle",
        "POST /skills/export",
        "POST /skills/install",
        "POST /skills/prune-duplicates"
      ]
    },
    "Files, git and code" => %{
      cli: ~w(sandbox_status sandbox_config),
      mcp: ~w(ck_fs_ls ck_fs_read ck_fs_find ck_fs_grep ck_git_status ck_git_diff ck_git_commit
              ck_worktree_list ck_worktree_switch ck_checkpoint_create ck_checkpoint_list
              ck_checkpoint_restore ck_rollback ck_execute_code)
    },
    "Outcomes and regressions" => %{
      cli: ~w(outcome_record outcome_score outcome_leaderboard),
      mcp: ~w(ck_outcome_tracker ck_regression_result ck_loop),
      api: ["GET /improvement"]
    },
    "Outside services" => %{mcp: ~w(ck_external_service)},
    "GitHub repositories" => %{
      cli: ~w(govern_bind_github govern_list_github govern_unbind_github),
      api: ["POST /governance/install/github"],
      web: ["GET WS/repos"]
    },
    "Cloud sync" => %{
      cli: ~w(cloud_connect cloud_doctor cloud_sync_migrate cloud_sync_pull cloud_sync_push
              telemetry_enable telemetry_disable),
      api: [
        "POST /cloud/v1/telemetry",
        "POST /cloud/v1/runtime/callbacks",
        "POST /cloud/v1/workspaces/register",
        "POST /cloud/v1/sync/push",
        "POST /cloud/v1/sync/pull",
        "GET /cloud/v1/orgs/:slug/usage"
      ]
    },
    "Self-hosting" => %{
      cli: ~w(selfhost_install_guide selfhost_manifest selfhost_pack selfhost_verify)
    },
    "Model proxy" => %{
      api: [
        "POST /proxy/openai/:proxy_token/v1/responses",
        "POST /proxy/openai/:proxy_token/v1/chat/completions",
        "POST /proxy/openai/:proxy_token/v1/completions",
        "POST /proxy/openai/:proxy_token/v1/embeddings",
        "GET /proxy/openai/:proxy_token/v1/models",
        "GET /proxy/openai/:proxy_token/v1/realtime",
        "POST /proxy/anthropic/:proxy_token/v1/messages",
        "POST /proxy/gemini/:proxy_token/v1beta/chat/completions",
        "GET /proxy/gemini/:proxy_token/v1beta/openai/models"
      ]
    },
    "Protocol endpoints" => %{
      api: [
        "GET /.well-known/oauth-protected-resource/mcp",
        "GET /.well-known/oauth-protected-resource",
        "GET /.well-known/oauth-authorization-server",
        "GET /.well-known/agent-card.json",
        "GET /.well-known/agent.json",
        "GET /mcp",
        "POST /mcp",
        "DELETE /mcp",
        "POST /a2a"
      ]
    },
    "Personal data" => %{web: ["GET /me/export.json", "POST /me/erase"]},
    "Public pages and old links" => %{
      web: [
        "GET /",
        "GET /docs",
        "GET /docs/getting-started",
        "GET /docs/agents",
        "GET /docs/governance",
        "GET /docs/observability",
        "GET /docs/skills",
        "GET /getting-started",
        "GET /about",
        "GET /contact",
        "GET /privacy",
        "GET /developers",
        "GET /llms.txt",
        "GET /sitemap.xml",
        "GET /organizations",
        "GET /organizations/:slug",
        "GET /organizations/:slug/settings",
        "GET /organizations/:slug/workspaces/:id",
        "GET /organizations/:slug/workspaces/:id/settings",
        "GET /workspaces/:id/*rest",
        "GET /policies",
        "GET /proofs",
        "GET /proofs/:id",
        "GET /findings",
        "GET /sessions",
        "GET /sessions/start",
        "GET /sessions/:id",
        "GET /sessions/:id/reviews",
        "GET /sessions/:id/reviews/:rid",
        "GET /sessions/:id/deploy-review",
        "GET /observability",
        "GET /observability/loop",
        "GET /observability/benchmark",
        "GET /observability/compare",
        "GET /observability/costs",
        "GET /observability/evals",
        "GET /observability/imports",
        "GET /observability/memory-quality",
        "GET /observability/recommendations",
        "GET /observability/trends",
        "GET /observability/problems",
        "GET /observability/promotions",
        "GET /observability/benchmarks/drafts",
        "GET /observability/benchmarks/scenarios",
        "GET /observability/benchmarks/history",
        "GET /observability/regressions",
        "GET /observability/sessions/:id",
        "GET /observability/sessions/:id/timeline",
        "GET /observability/sessions/:id/memory",
        "GET /:org_slug/*rest",
        "* /*path"
      ]
    }
  }

  @people_only [
    "Review approval",
    "Budget caps",
    "Membership and roles",
    "Organizations and workspaces",
    "Policy sets",
    "Service accounts"
  ]

  # What each scope opens. `admin` and `*` stand for all of them.
  @scopes %{
    "mcp:access" => "Protocol endpoints",
    "a2a:access" => "Protocol endpoints",
    "audit:read" => "Audit log and history",
    "audit:export" => "Audit log and history",
    "budget:read" => "Budget and spend",
    "budget:write" => "Budget and spend",
    "cost:read" => "Budget and spend",
    "context:read" => "Context",
    "delegate:run" => "Running and routing agents",
    "route:read" => "Running and routing agents",
    "findings:read" => "Findings",
    "findings:write" => "Findings",
    "memory:read" => "Memory",
    "memory:write" => "Memory",
    "outcome:read" => "Outcomes and regressions",
    "outcome:write" => "Outcomes and regressions",
    "regression:write" => "Outcomes and regressions",
    "policy_sets:read" => "Policy sets",
    "policy_sets:write" => "Policy sets",
    "proofs:read" => "Proofs",
    "reviews:read" => "Review requests",
    "reviews:write" => "Review requests",
    "review:write" => "Review requests",
    "service_accounts:read" => "Service accounts",
    "service_accounts:write" => "Service accounts",
    "sessions:read" => "Sessions",
    "sessions:write" => "Sessions",
    "skills:read" => "Skills and plugins",
    "skills:write" => "Skills and plugins",
    "tasks:claim" => "Tasks",
    "tasks:execute" => "Tasks",
    "tasks:read" => "Tasks",
    "tasks:report" => "Tasks",
    "validate:run" => "Validation",
    "webhooks:read" => "Webhooks",
    "webhooks:write" => "Webhooks",
    "workspace:read" => "Workspace tool policy",
    "workspace:write" => "Workspace tool policy"
  }
  # No tool or endpoint accepts it.
  @unused_scopes ["review:respond"]

  defp doc, do: File.read!(@doc_path)

  defp matrix do
    for "| " <> row <- String.split(doc(), "\n"),
        [name | cells] = row |> String.split("|") |> Enum.map(&String.trim/1),
        name not in ["Capability", "---"],
        do: {name, cells}
  end

  defp actual(:cli), do: Enum.map(Catalog.commands(), &to_string/1)

  defp actual(:mcp),
    do: [AskPerson.tool_name() | Enum.map(Protocol.tool_schemas(tool_groups: :all), & &1["name"])]

  defp actual(:api), do: routes(true)
  defp actual(:web), do: routes(false)

  defp routes(api?) do
    for route <- ControlKeelWeb.Router.__routes__(),
        String.starts_with?(route.path, @api_prefixes) == api? do
      path =
        route.path
        |> String.replace_prefix("/api/v1", "")
        |> String.replace_prefix("/:org_slug/workspaces/:ws_slug/sessions/:id", "S")
        |> String.replace_prefix("/:org_slug/workspaces/:ws_slug", "WS")

      "#{route.verb |> to_string() |> String.upcase()} #{path}"
    end
  end

  defp offered(name, :local_mcp), do: get_in(@inventory, [name, :mcp]) || []

  defp offered(name, :hosted_mcp),
    do: Enum.filter(offered(name, :local_mcp), &(&1 in ProtocolInterop.hosted_tool_names()))

  defp offered(name, surface), do: get_in(@inventory, [name, surface]) || []

  test "every row has a rule for each surface and a reason" do
    rows = matrix()
    names = Enum.map(rows, &elem(&1, 0))

    assert names == Enum.uniq(names)
    assert Enum.sort(names) == @inventory |> Map.keys() |> Enum.sort()

    for {name, cells} <- rows do
      assert [cli, local, hosted, api, web, reason, ""] = cells, "#{name} needs seven columns"
      assert Enum.all?([cli, local, hosted, api, web], &(&1 in ~w(required optional forbidden)))
      assert reason != "", "#{name} needs a reason"
    end
  end

  test "every command, tool and route belongs to a capability" do
    for kind <- [:cli, :mcp, :api, :web] do
      listed = Enum.flat_map(@inventory, fn {_name, items} -> Map.get(items, kind, []) end)
      actual = actual(kind)

      assert Enum.uniq(actual) -- listed == [], "new #{kind} entries: add them to @inventory"
      assert Enum.uniq(listed) -- actual == [], "#{kind} entries in @inventory no longer exist"

      # One page can serve several capabilities; the rest do one thing.
      if kind != :web, do: assert(listed -- Enum.uniq(listed) == [])
    end
  end

  test "each surface offers what the matrix requires and nothing it forbids" do
    for {name, cells} <- matrix(), {surface, rule} <- Enum.zip(@surfaces, cells) do
      case rule do
        "required" ->
          assert offered(name, surface) != [], "#{name}: #{surface} must offer it"

        "forbidden" ->
          assert offered(name, surface) == [], "#{name}: #{surface} must not offer it"

        "optional" ->
          :ok
      end
    end
  end

  describe "people only" do
    test "the page lists the same capabilities" do
      [_, section] = String.split(doc(), "## People only")

      assert Regex.scan(~r/^- (.+)$/m, section, capture: :all_but_first) ==
               Enum.map(@people_only, &[&1])
    end

    test "no MCP tool maps to one, except the local review tool" do
      rules = Map.new(matrix())

      for name <- @people_only do
        assert offered(name, :hosted_mcp) == []
        assert Enum.at(rules[name], 2) == "forbidden"

        expected = if name == "Review approval", do: ["ck_review_feedback"], else: []
        assert offered(name, :local_mcp) == expected
      end
    end

    test "no scope maps to one, except the two that the API documents" do
      assert Enum.sort(Map.keys(@scopes) ++ @unused_scopes) ==
               Enum.sort(Scopes.all() -- ["*", "admin"])

      assert Enum.all?(Map.values(@scopes), &Map.has_key?(@inventory, &1))

      people_only = for {scope, name} <- @scopes, name in @people_only, do: scope

      assert Enum.sort(people_only) ==
               ~w(policy_sets:read policy_sets:write service_accounts:read service_accounts:write)

      protocol_scopes = Enum.map(ProtocolAccess.protocol_scopes(), &Scopes.canonicalize/1)
      assert Enum.filter(people_only, &(&1 in protocol_scopes)) == []
      assert ProtocolInterop.hosted_mcp_scopes() -- ProtocolAccess.protocol_scopes() == []
      assert Enum.filter(@unused_scopes, &(&1 in ProtocolInterop.hosted_mcp_scopes())) == []
    end

    test "even an admin service account cannot approve a review", %{conn: conn} do
      review = review_fixture()
      session = ControlKeel.Mission.get_session(review.session_id)

      %{token: token} =
        service_account_fixture(%{workspace_id: session.workspace_id, scopes: "admin"})

      assert conn
             |> put_req_header("authorization", "Bearer #{token}")
             |> post("/api/v1/reviews/#{review.id}/respond", %{decision: "approved"})
             |> json_response(403)
    end
  end
end
