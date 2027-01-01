defmodule ControlKeel.MCP.Tools.CkValidate do
  @moduledoc false

  require Logger

  alias ControlKeel.Scanner.AutoFix
  alias ControlKeel.Intent.Domains
  alias ControlKeel.Learning.OutcomeTracker
  alias ControlKeel.MCP.Arguments
  alias ControlKeel.Mission
  alias ControlKeel.Mission.CommandApproval
  alias ControlKeel.Memory.Precedent
  alias ControlKeel.Scanner
  alias ControlKeel.Scanner.FastPath
  alias ControlKeel.Governance.SecurityWorkflow
  alias ControlKeel.Governance.TrustBoundary

  @allowed_kinds ~w(code config shell text)
  @kind_aliases %{
    "bash" => "shell",
    "command" => "shell",
    "commands" => "shell",
    "script" => "shell",
    "configuration" => "config",
    "file" => "config",
    "message" => "text",
    "context" => "text",
    "source" => "text",
    "instruction" => "text",
    "data" => "text",
    "review" => "text"
  }
  @intended_use_aliases %{
    "audit" => "context",
    "analysis" => "context",
    "analyze" => "context",
    "inspect" => "context",
    "inspection" => "context",
    "research" => "context",
    "read only" => "context",
    "readonly" => "context",
    "review" => "review"
  }
  @capability_aliases %{
    "file read" => "file_read",
    "file write" => "file_write",
    "read" => "file_read",
    "repo read" => "file_read",
    "read only" => "file_read",
    "readonly" => "file_read",
    "write" => "file_write",
    "shell" => "bash",
    "web" => "browser"
  }
  @workflow_phase_aliases %{
    "preflight" => "discovery",
    "analysis" => "discovery",
    "pre_edit" => "patch",
    "pre edit" => "patch",
    "preedit" => "patch",
    "post_edit" => "validation",
    "post edit" => "validation",
    "postedit" => "validation"
  }
  @target_scope_aliases %{
    "repo" => "owned_repo",
    "project" => "owned_repo",
    "workspace" => "owned_repo",
    "binary" => "owned_binary",
    "executable" => "owned_binary",
    "third party" => "authorized_third_party"
  }

  def call(arguments) when is_map(arguments) do
    with {:ok, normalized} <- normalize(arguments) do
      {result, permission} = normalized |> FastPath.scan() |> apply_permission(normalized)
      persisted = if permission == :allowed, do: [], else: result.findings
      finding_ids = maybe_persist(normalized, persisted)
      recorded? = record_block(normalized, result, finding_ids)
      maybe_record_security_scan_outcome(normalized, result)
      trust_advisory = trust_policy_advisory(normalized["task_id"])
      precedent = lookup_precedent(normalized, result.findings)

      {:ok,
       result
       |> public_result(trust_advisory, precedent)
       |> Map.put("allowed_by_person", permission == :allowed)
       |> Map.put("allow_command", allow_command(permission, recorded? && finding_ids))}
    end
  end

  def call(_arguments), do: {:error, {:invalid_arguments, "Tool arguments must be an object"}}

  defp normalize(arguments) do
    content = Map.get(arguments, "content")

    kind =
      arguments
      |> Map.get("kind", "code")
      |> normalize_kind()

    cond do
      not is_binary(content) or String.trim(content) == "" ->
        {:error, {:invalid_arguments, "`content` is required and must be a non-empty string"}}

      kind not in @allowed_kinds ->
        {:error, {:invalid_arguments, "`kind` must be one of code, config, shell, or text"}}

      true ->
        with {:ok, session_id} <- normalize_optional_integer(arguments, "session_id"),
             {:ok, task_id} <- normalize_optional_integer(arguments, "task_id"),
             {:ok, domain_pack} <- normalize_optional_domain_pack(arguments),
             {:ok, source_type} <-
               normalize_optional_enum(arguments, "source_type", TrustBoundary.source_types()),
             {:ok, trust_level} <-
               normalize_optional_enum(arguments, "trust_level", TrustBoundary.trust_levels()),
             {:ok, intended_use} <-
               normalize_optional_intended_use(arguments),
             {:ok, requested_capabilities} <-
               normalize_optional_capabilities(arguments, "requested_capabilities"),
             {:ok, security_workflow_phase} <-
               normalize_optional_enum(
                 normalize_enum_alias(
                   arguments,
                   "security_workflow_phase",
                   @workflow_phase_aliases
                 ),
                 "security_workflow_phase",
                 SecurityWorkflow.phases()
               ),
             {:ok, artifact_type} <-
               normalize_optional_enum(
                 normalize_artifact_type_alias(arguments),
                 "artifact_type",
                 SecurityWorkflow.artifact_types()
               ),
             {:ok, target_scope} <-
               normalize_optional_enum(
                 normalize_enum_alias(arguments, "target_scope", @target_scope_aliases),
                 "target_scope",
                 SecurityWorkflow.target_scopes()
               ) do
          {:ok,
           %{
             "content" => content,
             "path" => optional_binary(arguments, "path"),
             "kind" => kind,
             "session_id" => session_id,
             "task_id" => task_id,
             "domain_pack" => domain_pack,
             "source_type" => source_type,
             "trust_level" => trust_level,
             "declared_by_agent" => true,
             "intended_use" => intended_use,
             "requested_capabilities" => requested_capabilities,
             "security_workflow_phase" => security_workflow_phase,
             "artifact_type" => artifact_type,
             "target_scope" => target_scope,
             "policy_packs" => normalize_policy_packs(Map.get(arguments, "policy_packs"))
           }}
        end
    end
  end

  defp normalize_policy_packs(nil), do: []

  defp normalize_policy_packs(values) when is_list(values) do
    values
    |> Enum.map(&to_string/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp normalize_policy_packs(value) when is_binary(value) do
    value
    |> String.split(",")
    |> normalize_policy_packs()
  end

  defp normalize_policy_packs(_value), do: []

  defp normalize_optional_integer(arguments, key) do
    case Map.get(arguments, key) do
      nil ->
        {:ok, nil}

      value when is_integer(value) ->
        {:ok, value}

      value when is_binary(value) ->
        case Integer.parse(value) do
          {parsed, ""} -> {:ok, parsed}
          _ -> {:error, {:invalid_arguments, "`#{key}` must be an integer if provided"}}
        end
    end
  end

  defp normalize_optional_domain_pack(arguments) do
    case Map.get(arguments, "domain_pack") do
      nil ->
        {:ok, nil}

      "" ->
        {:ok, nil}

      value when is_binary(value) ->
        pack = Domains.normalize_pack(value, "__unsupported__")

        if Domains.supported_pack?(pack) do
          {:ok, pack}
        else
          {:error,
           {:invalid_arguments,
            "`domain_pack` must be one of #{Enum.join(Domains.supported_packs(), ", ")}"}}
        end
    end
  end

  def workflow_phase_values do
    (SecurityWorkflow.phases() ++ Map.keys(@workflow_phase_aliases))
    |> Enum.uniq()
  end

  # A person can allow one exact shell command for a short time. Its findings then
  # come back as warnings, so the agent still sees them.
  defp apply_permission(
         %Scanner.Result{decision: "block"} = result,
         %{"kind" => "shell", "session_id" => session_id, "content" => content}
       )
       when is_integer(session_id) do
    sha256 = ControlKeel.Policy.Snapshot.hash(content)

    rule_ids = blocking_rules(result)

    if permitted?(session_id, sha256, rule_ids) do
      findings =
        Enum.map(result.findings, fn
          %{decision: "block"} = finding -> %{finding | decision: "warn"}
          finding -> finding
        end)

      {%{
         result
         | allowed: true,
           decision: "warn",
           findings: findings,
           summary: "A person allowed this exact command."
       }, :allowed}
    else
      {result, if(CommandApproval.allowable?(rule_ids), do: :can_ask, else: :none)}
    end
  end

  defp apply_permission(result, _normalized), do: {result, :none}

  defp record_block(
         %{"kind" => "shell", "session_id" => session_id, "content" => content},
         %Scanner.Result{decision: "block"} = result,
         [_ | _] = finding_ids
       ) do
    match?(
      {:ok, _},
      CommandApproval.record_block(
        session_id,
        ControlKeel.Policy.Snapshot.hash(content),
        byte_size(content),
        blocking_rules(result),
        finding_ids
      )
    )
  rescue
    error -> permission_unavailable(error)
  end

  defp record_block(_normalized, _result, _finding_ids), do: false

  # If permissions can't be read or saved, the command stays blocked. Raising
  # would lose the block, and the hook lets commands through when this fails.
  defp permitted?(session_id, sha256, rule_ids) do
    CommandApproval.permitted?(session_id, sha256, rule_ids)
  rescue
    error -> permission_unavailable(error)
  end

  defp permission_unavailable(error) do
    Logger.warning("[validate] command permissions unavailable: #{Exception.message(error)}")
    false
  end

  defp blocking_rules(result) do
    for(f <- result.findings, f.decision == "block", do: f.rule_id) |> Enum.uniq()
  end

  defp allow_command(:can_ask, [finding_id | _]), do: "controlkeel allow #{finding_id}"
  defp allow_command(_permission, _finding_ids), do: nil

  defp maybe_persist(%{"session_id" => nil}, _findings), do: []
  defp maybe_persist(%{"session_id" => _session_id}, []), do: []

  defp maybe_persist(
         %{
           "content" => content,
           "session_id" => session_id,
           "path" => path,
           "kind" => kind,
           "task_id" => task_id,
           "domain_pack" => domain_pack,
           "security_workflow_phase" => security_workflow_phase,
           "artifact_type" => artifact_type,
           "target_scope" => target_scope
         },
         findings
       ) do
    case Mission.record_runtime_findings(session_id, findings,
           session_id: session_id,
           task_id: task_id,
           path: path,
           kind: kind,
           content_sha256: ControlKeel.Policy.Snapshot.hash(content),
           content_bytes: byte_size(content),
           domain_pack: domain_pack,
           security_workflow_phase: security_workflow_phase,
           artifact_type: artifact_type,
           target_scope: target_scope
         ) do
      {:ok, persisted} -> for finding <- persisted, finding.status == "blocked", do: finding.id
      {:error, _reason} -> []
    end
  end

  defp maybe_record_security_scan_outcome(%{"session_id" => nil}, _result), do: :ok

  defp maybe_record_security_scan_outcome(%{"session_id" => session_id} = normalized, result) do
    outcome = if result.findings == [], do: :security_scan_clean, else: :security_scan_found

    metadata = %{
      "task_id" => normalized["task_id"],
      "path" => normalized["path"],
      "kind" => normalized["kind"],
      "domain_pack" => normalized["domain_pack"],
      "security_workflow_phase" => normalized["security_workflow_phase"],
      "artifact_type" => normalized["artifact_type"],
      "target_scope" => normalized["target_scope"],
      "decision" => result.decision,
      "allowed" => result.allowed,
      "finding_count" => length(result.findings),
      "blocked_count" => Enum.count(result.findings, &(&1.decision == "block")),
      "rule_ids" => Enum.map(result.findings, & &1.rule_id),
      "source" => "ck_validate"
    }

    case OutcomeTracker.record(session_id, outcome,
           agent_id: "security_scan:ck_validate",
           task_type: normalized["kind"] || "unknown",
           metadata: metadata
         ) do
      {:ok, _record} -> :ok
      {:error, _reason} -> :ok
    end
  end

  defp public_result(%Scanner.Result{} = result, trust_advisory, precedent) do
    fix_prompts =
      result.findings
      |> Enum.filter(&(&1.decision == "block"))
      |> Enum.map(fn f ->
        fix = AutoFix.generate(f)

        %{
          "rule_id" => f.rule_id,
          "supported" => fix["supported"],
          "agent_prompt" => fix["agent_prompt"],
          "summary" => fix["summary"],
          "requires_human" => fix["requires_human"]
        }
      end)
      |> Enum.reject(&is_nil(&1["agent_prompt"]))

    advisory =
      case trust_advisory do
        nil -> normalize_advisory(result.advisory)
        msg -> normalize_advisory(Enum.join(Enum.reject([result.advisory, msg], &is_nil/1), " "))
      end

    %{
      "allowed" => result.allowed,
      "decision" => result.decision,
      "summary" => result.summary,
      "findings" => Enum.map(result.findings, &Scanner.Finding.to_map/1),
      "fix_prompts" => fix_prompts,
      "scanned_at" => result.scanned_at,
      "precedent" => precedent,
      "advisory" => advisory,
      "trust_policy_advisory" => trust_advisory
    }
  end

  defp lookup_precedent(%{"session_id" => nil}, _findings), do: []
  defp lookup_precedent(_normalized, []), do: []

  defp lookup_precedent(%{"session_id" => session_id}, findings) do
    with %{workspace_id: workspace_id} <- Mission.get_session(session_id) do
      findings
      |> Enum.map(& &1.rule_id)
      |> Enum.uniq()
      |> Precedent.for_rule_ids(workspace_id: workspace_id, exclude_session_id: session_id)
    else
      _ -> []
    end
  rescue
    _ -> []
  end

  defp normalize_advisory(nil), do: nil
  defp normalize_advisory(advisory) when is_map(advisory), do: advisory
  defp normalize_advisory(advisory) when is_binary(advisory), do: %{"message" => advisory}

  defp trust_policy_advisory(nil), do: nil

  defp trust_policy_advisory(task_id) do
    case Mission.get_task(task_id) do
      %{trust_policy: "spot_check"} ->
        "trust_policy=spot_check: independently verify a representative sample of this result before accepting it. " <>
          "Do not rely solely on this scan — spot-check the output against the task's stated hypothesis."

      %{trust_policy: "re_verify"} ->
        "trust_policy=re_verify: this task requires an independent re-verification pass. " <>
          "Re-run validation on the full output with a fresh context before treating this result as final."

      _ ->
        nil
    end
  end

  defp optional_binary(arguments, key), do: Arguments.optional_binary_value(arguments, key)

  defp normalize_optional_enum(arguments, key, allowed) do
    case Map.get(arguments, key) do
      nil ->
        {:ok, nil}

      value when is_binary(value) ->
        if value in allowed do
          {:ok, value}
        else
          {:error,
           {:invalid_arguments, "`#{key}` must be one of #{Enum.join(allowed, ", ")} if provided"}}
        end

      _ ->
        {:error,
         {:invalid_arguments, "`#{key}` must be one of #{Enum.join(allowed, ", ")} if provided"}}
    end
  end

  defp normalize_optional_intended_use(arguments) do
    case Map.get(arguments, "intended_use") do
      nil ->
        {:ok, nil}

      value when is_binary(value) ->
        normalized = normalize_intended_use(value)

        if normalized in TrustBoundary.intended_uses() do
          {:ok, normalized}
        else
          {:error,
           {:invalid_arguments,
            "`intended_use` must be one of #{Enum.join(TrustBoundary.intended_uses(), ", ")} if provided"}}
        end

      _ ->
        {:error,
         {:invalid_arguments,
          "`intended_use` must be one of #{Enum.join(TrustBoundary.intended_uses(), ", ")} if provided"}}
    end
  end

  defp normalize_optional_capabilities(arguments, key) do
    case Map.get(arguments, key) do
      nil ->
        {:ok, []}

      values when is_list(values) ->
        normalized =
          values
          |> Enum.map(&to_string/1)
          |> Enum.map(&String.trim/1)
          |> Enum.map(&normalize_capability/1)

        invalid = Enum.reject(normalized, &(&1 in TrustBoundary.capabilities()))

        if invalid == [] do
          {:ok, Enum.uniq(normalized)}
        else
          {:error,
           {:invalid_arguments,
            "`#{key}` contains unsupported capability values: #{Enum.join(invalid, ", ")}"}}
        end

      _ ->
        {:error, {:invalid_arguments, "`#{key}` must be an array if provided"}}
    end
  end

  defp normalize_artifact_type_alias(arguments) do
    case Map.get(arguments, "artifact_type") do
      "instruction" -> Map.put(arguments, "artifact_type", "source")
      "text" -> Map.put(arguments, "artifact_type", "source")
      _ -> arguments
    end
  end

  defp normalize_enum_alias(arguments, key, aliases) do
    case Map.get(arguments, key) do
      value when is_binary(value) ->
        Map.put(arguments, key, Map.get(aliases, normalize_token(value), value))

      _ ->
        arguments
    end
  end

  defp normalize_kind(value) when is_binary(value) do
    token = normalize_token(value)
    Map.get(@kind_aliases, token, token)
  end

  defp normalize_intended_use(value) when is_binary(value) do
    token = normalize_token(value)

    cond do
      token in TrustBoundary.intended_uses() ->
        token

      Map.has_key?(@intended_use_aliases, token) ->
        @intended_use_aliases[token]

      String.contains?(token, "review") ->
        "review"

      String.contains?(token, "audit") or String.contains?(token, "analysis") or
        String.contains?(token, "inspect") or String.contains?(token, "research") or
        String.contains?(token, "read only") or String.contains?(token, "readonly") ->
        "context"

      true ->
        value
    end
  end

  defp normalize_capability(value) when is_binary(value) do
    token = normalize_token(value)
    Map.get(@capability_aliases, token, token)
  end

  defp normalize_token(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.downcase()
    |> String.replace(~r/[_-]+/, " ")
    |> String.replace(~r/\s+/, " ")
  end
end
