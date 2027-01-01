defmodule ControlKeel.Mcp.ProtocolInterop do
  @moduledoc false

  alias ControlKeel.Accounts
  alias ControlKeel.Cloud.Guardrails
  alias ControlKeel.Cloud.Mcp.AuditLog
  alias ControlKeel.Cloud.Mcp.Policy
  alias ControlKeel.MCP.Arguments
  alias ControlKeel.MCP.Protocol
  alias ControlKeel.Mission
  alias ControlKeel.MCP.Tools.ReviewHelpers
  alias ControlKeel.Platform.ServiceAccount
  alias ControlKeel.Project.Local
  alias ControlKeel.Mcp.ProtocolAccess
  alias ControlKeel.Governance.SecurityWorkflow
  alias ControlKeelWeb.Endpoint

  @hosted_tool_scope_map %{
    "ck_context" => ["mcp:access", "context:read"],
    "ck_experience_index" => ["mcp:access", "context:read"],
    "ck_experience_read" => ["mcp:access", "context:read"],
    "ck_trace_packet" => ["mcp:access", "context:read"],
    "ck_failure_clusters" => ["mcp:access", "context:read"],
    "ck_tool_health" => ["mcp:access", "context:read"],
    "ck_skill_evolution" => ["mcp:access", "context:read"],
    "ck_validate" => ["mcp:access", "validate:run"],
    "ck_finding" => ["mcp:access", "finding:write"],
    "ck_review_submit" => ["mcp:access", "review:write"],
    "ck_review_status" => ["mcp:access", "review:read"],
    "ck_proof_read" => ["mcp:access", "proofs:read"],
    "ck_benchmark_list" => ["mcp:access", "proofs:read"],
    "ck_benchmark_result_read" => ["mcp:access", "proofs:read"],
    "ck_regression_result" => ["mcp:access", "regression:write"],
    "ck_memory_search" => ["mcp:access", "memory:read"],
    "ck_memory_record" => ["mcp:access", "memory:write"],
    "ck_memory_archive" => ["mcp:access", "memory:write"],
    "ck_budget" => ["mcp:access", "budget:write"],
    "ck_route" => ["mcp:access", "route:read"],
    "ck_delegate" => ["mcp:access", "delegate:run"],
    "ck_cost_optimizer" => ["mcp:access", "cost:read"],
    "ck_outcome_tracker" => ["mcp:access", "outcome:read", "outcome:write"],
    "ck_skill_list" => ["mcp:access", "skills:read"],
    "ck_skill_load" => ["mcp:access", "skills:read"]
  }
  @a2a_skill_ids ~w(
    ck_context
    ck_validate
    ck_finding
    ck_review_submit
    ck_review_status
    ck_budget
    ck_route
    ck_delegate
  )

  # These tools check the workspace in their own queries, so a record from
  # another workspace gets the same answer as a missing one.
  @own_workspace_tools ~w(ck_proof_read ck_benchmark_list ck_benchmark_result_read)

  def handle_mcp_request(request, auth_context) when is_map(request) do
    request
    |> put_own_workspace(auth_context)
    |> Protocol.handle_request(
      tool_names: hosted_tool_names(),
      authorize: fn tool_name, arguments ->
        authorize_hosted_tool_call(auth_context, tool_name, arguments, "mcp")
      end
    )
  end

  defp put_own_workspace(
         %{"params" => %{"name" => name, "arguments" => %{}}} = request,
         %{service_account: %ServiceAccount{workspace_id: workspace_id}}
       )
       when name in @own_workspace_tools do
    put_in(request, ["params", "arguments", "workspace_id"], workspace_id)
  end

  defp put_own_workspace(request, _auth_context), do: request

  def hosted_mcp_scopes do
    @hosted_tool_scope_map
    |> Map.values()
    |> List.flatten()
    |> Enum.uniq()
  end

  @local_only_tools ~w(
    ck_attach
    ck_checkpoint_create
    ck_checkpoint_list
    ck_checkpoint_restore
    ck_context_pack
    ck_copilot
    ck_deployment_advisor
    ck_execute_code
    ck_experience_search
    ck_external_service
    ck_fs_find
    ck_fs_grep
    ck_fs_ls
    ck_fs_read
    ck_git_commit
    ck_git_diff
    ck_git_status
    ck_goal
    ck_load_resources
    ck_loop
    ck_mcp_discover
    ck_observability
    ck_result_peek
    ck_review_feedback
    ck_rollback
    ck_session
    ck_session_digest
    ck_skill_validate
    ck_task
    ck_token_audit
    ck_workspace_agent
    ck_worktree_list
    ck_worktree_switch
  )

  def hosted_tool_names do
    Map.keys(@hosted_tool_scope_map)
  end

  def local_only_tool_names do
    @local_only_tools
  end

  def authorize_hosted_tool_call(auth_context, tool_name, arguments, resource_id)
      when is_map(auth_context) and is_binary(tool_name) and is_map(arguments) do
    with {:ok, workspace_id} <- require_workspace(auth_context),
         :ok <- Policy.check(auth_context, tool_name, resource_id),
         :ok <- Accounts.check_workspace_tool_policy(workspace_id, tool_name),
         :ok <- Guardrails.scan(arguments, tool_name),
         :ok <- refuse_host_access(tool_name, arguments),
         :ok <- verify_resource_access(auth_context, resource_id),
         :ok <- verify_tool_scopes(auth_context.scopes, tool_name, resource_id),
         :ok <- verify_workspace_scope(auth_context.service_account, tool_name, arguments),
         :ok <- verify_cyber_access(auth_context.service_account, tool_name, arguments) do
      audit_record(:allowed, auth_context, tool_name, arguments, resource_id, nil)
      :ok
    else
      {:error, reason} = err ->
        audit_record(:denied, auth_context, tool_name, arguments, resource_id, reason)
        err
    end
  end

  # A hosted tool call must resolve to exactly one workspace.
  #
  # `check_workspace_tool_policy(nil, _) -> :ok` is correct for the local stdio
  # transport (no workspace means single-user local), but on the hosted path it
  # meant an auth context that resolved no workspace skipped tool policy
  # entirely. Requiring resolution here closes that bypass and makes the
  # workspace the authorization boundary it is supposed to be.
  defp require_workspace(auth_context) do
    case workspace_id_from_auth(auth_context) do
      id when is_integer(id) ->
        if ControlKeel.Runtime.Mode.current() != :local and
             Accounts.workspace_org_suspended?(id) do
          {:error, {:policy, :org_suspended}}
        else
          {:ok, id}
        end

      _ ->
        {:error, {:policy, :workspace_unresolved}}
    end
  end

  defp audit_record(outcome, auth_context, tool_name, arguments, resource_id, reason) do
    AuditLog.record(outcome, %{
      service_account: Map.get(auth_context, :service_account),
      tool_name: tool_name,
      resource: resource_id,
      arguments: arguments,
      scopes: Map.get(auth_context, :scopes),
      denial_reason: audit_denial_token(reason)
    })
  end

  defp audit_denial_token(nil), do: nil
  defp audit_denial_token(reason) when is_binary(reason), do: reason
  defp audit_denial_token(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp audit_denial_token({:forbidden, reason}), do: "forbidden:#{inspect(reason)}"
  defp audit_denial_token({:invalid_arguments, _}), do: "invalid_arguments"
  defp audit_denial_token({:policy, sub}) when is_atom(sub), do: "policy:#{sub}"
  defp audit_denial_token({:guardrail, name}) when is_atom(name), do: "guardrail:#{name}"
  defp audit_denial_token({tag, _}) when is_atom(tag), do: Atom.to_string(tag)
  defp audit_denial_token(other), do: inspect(other) |> String.slice(0, 80)

  def handle_a2a_request(request, auth_context) when is_map(request) do
    with %{"jsonrpc" => "2.0", "id" => id, "method" => "message/send", "params" => params} <-
           request,
         :ok <- verify_resource_access(auth_context, "a2a"),
         {:ok, tool_name, arguments, message} <- decode_a2a_message(params),
         :ok <- verify_a2a_tool(tool_name),
         :ok <- authorize_a2a_tool_call(auth_context, tool_name, arguments),
         {:ok, result} <- Protocol.dispatch_tool(tool_name, arguments) do
      json_rpc_ok(id, response_message(message, result))
    else
      %{"jsonrpc" => "2.0", "id" => id} ->
        json_rpc_error(id, -32601, "Method not found")

      {:error, {:forbidden, reason}} ->
        json_rpc_error(Map.get(request, "id"), -32001, reason)

      {:error, {:invalid_arguments, reason}} ->
        json_rpc_error(Map.get(request, "id"), -32602, reason)

      {:error, reason} ->
        json_rpc_error(Map.get(request, "id"), -32000, inspect(reason))

      _ ->
        json_rpc_error(Map.get(request, "id"), -32600, "Invalid Request")
    end
  end

  def agent_card do
    base = Endpoint.url()

    %{
      "name" => "ControlKeel",
      "description" =>
        "Hosted governance agent for ControlKeel context, validation, findings, budgets, routing, and delegated execution.",
      "protocolVersion" => "0.3.0",
      "version" => to_string(Application.spec(:controlkeel, :vsn) || "0.2.0"),
      "url" => base <> "/a2a",
      "skills" => Enum.map(@a2a_skill_ids, &a2a_skill/1),
      "capabilities" => %{"pushNotifications" => false},
      "defaultInputModes" => ["text"],
      "defaultOutputModes" => ["text"],
      "additionalInterfaces" => [
        %{"url" => base <> "/a2a", "transport" => "JSONRPC"}
      ]
    }
  end

  defp authorize_a2a_tool_call(auth_context, tool_name, arguments) do
    with {:ok, workspace_id} <- require_workspace(auth_context),
         :ok <- Policy.check(auth_context, tool_name, "a2a"),
         :ok <- Accounts.check_workspace_tool_policy(workspace_id, tool_name),
         :ok <- Guardrails.scan(arguments, tool_name),
         :ok <- refuse_host_access(tool_name, arguments),
         :ok <- verify_tool_scopes(auth_context.scopes, tool_name, "a2a"),
         :ok <- verify_workspace_scope(auth_context.service_account, tool_name, arguments),
         :ok <- verify_cyber_access(auth_context.service_account, tool_name, arguments) do
      audit_record(:allowed, auth_context, tool_name, arguments, "a2a", nil)
      :ok
    else
      {:error, reason} = err ->
        audit_record(:denied, auth_context, tool_name, arguments, "a2a", reason)
        err
    end
  end

  # The caller of a hosted tool is another machine's agent. Paths would name
  # directories on this server, and only a person may clear what blocks it.
  @host_path_arguments ~w(project_root package_root)

  defp refuse_host_access(tool_name, arguments) do
    cond do
      path = Enum.find(@host_path_arguments, &Map.has_key?(arguments, &1)) ->
        {:error, {:forbidden, "`#{path}` is not accepted by hosted tools"}}

      tool_name == "ck_skill_evolution" and Map.get(arguments, "install") not in [nil, false] ->
        {:error, {:forbidden, "`install` is not available on hosted tools"}}

      tool_name == "ck_finding" and clears_findings?(arguments) ->
        {:error, {:forbidden, "Findings must be cleared by a person on hosted deployments"}}

      true ->
        :ok
    end
  end

  defp clears_findings?(arguments) do
    Map.get(arguments, "mode") in ["resolve", "dismiss"] or
      Map.get(arguments, "decision") == "allow"
  end

  defp verify_cyber_access(%ServiceAccount{} = service_account, "ck_validate", arguments) do
    access_mode = SecurityWorkflow.service_account_cyber_access_mode(service_account)
    phase = Map.get(arguments, "security_workflow_phase")
    artifact_type = Map.get(arguments, "artifact_type")
    target_scope = Map.get(arguments, "target_scope")

    cond do
      SecurityWorkflow.reproduction_like?(phase, artifact_type) and
          access_mode != "verified_research" ->
        {:error,
         {:forbidden, "Reproduction-style security validation requires verified_research mode."}}

      SecurityWorkflow.reproduction_like?(phase, artifact_type) and
          target_scope in [nil, "unknown"] ->
        {:error,
         {:forbidden,
          "Reproduction-style security validation requires an owned or authorized target scope."}}

      true ->
        :ok
    end
  end

  defp verify_cyber_access(%ServiceAccount{} = service_account, "ck_delegate", arguments) do
    access_mode = SecurityWorkflow.service_account_cyber_access_mode(service_account)

    with {:ok, task} <- delegated_task(arguments),
         true <- SecurityWorkflow.task_requires_verified_research?(task) || :skip do
      cond do
        access_mode != "verified_research" ->
          {:error,
           {:forbidden,
            "Delegating reproduction-phase security work requires verified_research mode."}}

        Map.get(arguments, "mode") != "runtime" ->
          {:error,
           {:forbidden, "Delegated reproduction-phase security work must use runtime mode."}}

        true ->
          :ok
      end
    else
      :skip -> :ok
      {:error, _reason} -> :ok
    end
  end

  defp verify_cyber_access(_service_account, _tool_name, _arguments), do: :ok

  defp delegated_task(%{"task_id" => task_id}) do
    with {:ok, parsed_id} <- Arguments.normalize_integer(task_id, "task_id"),
         %{} = task <- Mission.get_task(parsed_id) do
      {:ok, task}
    else
      _ -> {:error, :not_found}
    end
  end

  defp delegated_task(_arguments), do: {:error, :not_found}

  defp workspace_id_from_auth(%{service_account: %ServiceAccount{workspace_id: id}}), do: id
  defp workspace_id_from_auth(_), do: nil

  defp verify_resource_access(%{scopes: scopes}, resource_id) do
    access_scope =
      case ProtocolAccess.normalize_resource(resource_id) do
        {:ok, %{access_scope: scope}} -> scope
        _ -> nil
      end

    if access_scope && access_scope in scopes do
      :ok
    else
      {:error, {:forbidden, "Access token is missing #{access_scope}."}}
    end
  end

  defp verify_tool_scopes(scopes, tool_name, resource_id) do
    case required_tool_scopes(tool_name, resource_id) do
      {:ok, required} ->
        if Enum.all?(required, &(&1 in scopes)) do
          :ok
        else
          {:error, {:forbidden, "Access token is missing the required scopes for #{tool_name}."}}
        end

      {:error, :unsupported_tool} ->
        {:error, {:invalid_arguments, "Unsupported hosted tool"}}
    end
  end

  defp verify_workspace_scope(%ServiceAccount{workspace_id: id}, tool_name, %{
         "workspace_id" => id
       })
       when tool_name in @own_workspace_tools,
       do: :ok

  defp verify_workspace_scope(%ServiceAccount{} = service_account, tool_name, arguments)
       when is_map(arguments) do
    with :ok <- verify_session_argument(service_account, tool_name, arguments["session_id"]),
         :ok <- verify_record(service_account, "task_id", arguments, &Mission.get_task/1),
         :ok <- verify_record(service_account, "review_id", arguments, &Mission.get_review/1) do
      maybe_verify_workspace_argument(service_account, Map.get(arguments, "workspace_id"))
    end
  end

  # Without a session, tools use the project this server was started in. That is
  # only the caller's if it is in the caller's workspace.
  defp verify_session_argument(service_account, tool_name, nil) do
    if takes_session?(tool_name) and server_bound_elsewhere?(service_account),
      do: {:error, {:invalid_arguments, "`session_id` is required"}},
      else: :ok
  end

  defp verify_session_argument(service_account, _tool_name, session_id) do
    with {:ok, id} <- Arguments.normalize_integer(session_id, "session_id") do
      own_session(service_account, Mission.get_session(id), "Session not found")
    end
  end

  defp verify_record(service_account, key, arguments, fetch) do
    missing = if key == "task_id", do: "Task not found", else: "Review not found"

    with value when not is_nil(value) <- Map.get(arguments, key),
         {:ok, id} <- Arguments.normalize_integer(value, key) do
      record = fetch.(id)
      own_session(service_account, record && Mission.get_session(record.session_id), missing)
    else
      nil -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # A record in another workspace answers like one that does not exist.
  defp own_session(%ServiceAccount{workspace_id: id}, %{workspace_id: id}, _missing), do: :ok
  defp own_session(_account, _session, missing), do: {:error, {:invalid_arguments, missing}}

  # Looks through every tool, including ones a server setting hides. A tool with
  # no schema counts as taking a session.
  defp takes_session?(tool_name) do
    case Enum.find(Protocol.tool_schemas(tool_groups: :all), &(&1["name"] == tool_name)) do
      nil -> true
      tool -> is_map_key(get_in(tool, ["inputSchema", "properties"]) || %{}, "session_id")
    end
  end

  defp server_bound_elsewhere?(%ServiceAccount{workspace_id: workspace_id}) do
    [File.cwd!(), ReviewHelpers.resolved_project_root()]
    |> Enum.uniq()
    |> Enum.any?(fn root ->
      case Local.load(root) do
        {:ok, _binding, session} -> session.workspace_id != workspace_id
        _ -> false
      end
    end)
  end

  defp maybe_verify_workspace_argument(_service_account, nil), do: :ok

  defp maybe_verify_workspace_argument(%ServiceAccount{} = service_account, workspace_id) do
    with {:ok, parsed_id} <- Arguments.normalize_integer(workspace_id, "workspace_id") do
      if parsed_id == service_account.workspace_id do
        :ok
      else
        {:error, {:forbidden, "Workspace access is outside the service account workspace."}}
      end
    end
  end

  defp required_tool_scopes(tool_name, "a2a") do
    case Map.fetch(@hosted_tool_scope_map, tool_name) do
      {:ok, scopes} ->
        {:ok, scopes |> Enum.reject(&(&1 == "mcp:access")) |> Kernel.++(["a2a:access"])}

      :error ->
        {:error, :unsupported_tool}
    end
  end

  defp required_tool_scopes(tool_name, _resource_id) do
    case Map.fetch(@hosted_tool_scope_map, tool_name) do
      {:ok, scopes} -> {:ok, scopes}
      :error -> {:error, :unsupported_tool}
    end
  end

  defp verify_a2a_tool(tool_name) when tool_name in @a2a_skill_ids, do: :ok
  defp verify_a2a_tool(_tool_name), do: {:error, {:invalid_arguments, "Unsupported A2A tool"}}

  defp decode_a2a_message(%{"message" => %{"parts" => [part | _]} = message}) do
    with %{"kind" => "text", "text" => payload} <- part,
         {:ok, %{"tool" => tool_name, "arguments" => arguments}} <- Jason.decode(payload),
         true <- is_binary(tool_name) and is_map(arguments) do
      {:ok, tool_name, arguments, message}
    else
      _ ->
        {:error,
         {:invalid_arguments,
          "A2A message payload must be JSON text containing tool and arguments."}}
    end
  end

  defp decode_a2a_message(_params) do
    {:error, {:invalid_arguments, "message/send requires a message payload."}}
  end

  defp response_message(message, result) do
    %{
      "kind" => "message",
      "messageId" => message_id(),
      "role" => "agent",
      "parts" => [%{"kind" => "text", "text" => Jason.encode!(result)}],
      "contextId" => Map.get(message, "contextId")
    }
  end

  defp a2a_skill("ck_context") do
    %{
      "id" => "ck_context",
      "name" => "Mission context",
      "description" => "Read session context, findings, budget, and boundary summary.",
      "tags" => ["context", "governance"]
    }
  end

  defp a2a_skill("ck_validate") do
    %{
      "id" => "ck_validate",
      "name" => "Validation",
      "description" => "Run governed validation before risky code or config changes.",
      "tags" => ["validation", "safety"]
    }
  end

  defp a2a_skill("ck_finding") do
    %{
      "id" => "ck_finding",
      "name" => "Finding persistence",
      "description" => "Persist governed findings and obtain ruling state.",
      "tags" => ["findings", "governance"]
    }
  end

  defp a2a_skill("ck_review_submit") do
    %{
      "id" => "ck_review_submit",
      "name" => "Review submission",
      "description" => "Submit a plan, diff, or completion packet for governed browser review.",
      "tags" => ["review", "planning"]
    }
  end

  defp a2a_skill("ck_review_status") do
    %{
      "id" => "ck_review_status",
      "name" => "Review status",
      "description" => "Check review status, notes, and browser link for the current task.",
      "tags" => ["review", "status"]
    }
  end

  defp a2a_skill("ck_budget") do
    %{
      "id" => "ck_budget",
      "name" => "Budget controls",
      "description" => "Estimate or commit governed budget usage.",
      "tags" => ["budget", "cost"]
    }
  end

  defp a2a_skill("ck_route") do
    %{
      "id" => "ck_route",
      "name" => "Agent routing",
      "description" => "Recommend the best AI agent for the current task and risk tier.",
      "tags" => ["routing", "orchestration"]
    }
  end

  defp a2a_skill("ck_delegate") do
    %{
      "id" => "ck_delegate",
      "name" => "Delegated execution",
      "description" => "Ask ControlKeel to run or hand off a task to another governed agent.",
      "tags" => ["delegation", "execution"]
    }
  end

  defp json_rpc_ok(id, result), do: %{"jsonrpc" => "2.0", "id" => id, "result" => result}

  defp json_rpc_error(id, code, message) do
    %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => message}}
  end

  defp message_id do
    Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
  end
end
