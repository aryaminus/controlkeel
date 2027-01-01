defmodule ControlKeel.Scanner.FastPath do
  @moduledoc false

  require Logger

  alias ControlKeel.Intent.Domains
  alias ControlKeel.Integrations.Deepsec
  alias ControlKeel.Mission
  alias ControlKeel.Platform
  alias ControlKeel.Policy.PackLoader
  alias ControlKeel.Policy.Rule
  alias ControlKeel.Scanner
  alias ControlKeel.Scanner.{Advisory, Aislop, Entropy, Patterns, SemanticDrift, Semgrep}
  alias ControlKeel.Governance.SecurityWorkflow
  alias ControlKeel.Governance.TrustBoundary
  alias ControlKeel.Integrations.Deepsec.Scanner, as: MatcherScanner

  @type input :: map()
  @destructive_shell_patterns [
    %{
      id: "governance.allow_needs_person",
      regex:
        ~r/\bcontrolkeel["']?[\s\\]+["']?allow["']?[\s\\]+["']?[\d$`]|\bxargs\b[^\n]*\bcontrolkeel["']?[\s\\]+["']?allow\b/,
      message: "Only a person can allow a blocked command, from their own terminal.",
      recovery: "Ask the user to run the `controlkeel allow` command themselves, then retry."
    },
    %{
      # Driving the MCP server from a shell would let an agent answer its own question.
      # It looks for the message itself, so searching the code for these names is fine,
      # and so is a plain `rg` or `grep` for the message.
      id: "governance.allow_needs_person",
      regex:
        ~r/\A(?!\s*(?:git\s+grep|rg|grep)\s[^\n;|&`$<>]*\z)[\s\S]*?(?:\bck_allow_command\b[\s\S]*\bmethod\W{1,12}tools\/call\b|\bmethod\W{1,12}tools\/call\b[\s\S]*\bck_allow_command\b)/,
      message: "Only a person can allow a blocked command.",
      recovery: "Call the ck_allow_command tool through your app, so that the user is asked."
    },
    %{
      id: "destructive.shell.git_checkout_repo_wide",
      regex: ~r/\bgit\s+checkout\s+--\s+\./,
      message:
        "Repo-wide `git checkout -- .` can discard tracked work across the entire project.",
      recovery:
        "Scope the checkout to an explicit path, create a checkpoint first, and capture a diff before mutating files."
    },
    %{
      id: "destructive.shell.git_restore_repo_wide",
      regex: ~r/\bgit\s+restore(?:\s+--(?:source|staged)\b[^\n;|&]*)?\s+\./,
      message: "Repo-wide `git restore .` can discard tracked work across the entire project.",
      recovery:
        "Restore only the file or directory you intend to reset, and checkpoint uncommitted work first."
    },
    %{
      id: "destructive.shell.git_reset_hard",
      regex: ~r/\bgit\s+reset\s+--hard(?:\s+\S+)?/,
      message: "`git reset --hard` can irreversibly discard both index and working tree changes.",
      recovery:
        "Prefer a checkpoint or `git diff` capture first, and limit reset operations to a reviewed recovery path."
    },
    %{
      id: "destructive.shell.git_clean_force",
      regex: ~r/\bgit\s+clean\b(?=[^\n;|&]*-f)(?=[^\n;|&]*d)[^\n;|&]*/,
      message:
        "`git clean -fd` style cleanup can delete untracked files and generated artifacts with no rollback.",
      recovery:
        "Use `git clean -nd` first, checkpoint untracked files, and scope cleanup paths explicitly."
    },
    %{
      id: "destructive.shell.rm_rf_repo_scope",
      # Recursive and forced, in any spelling (`-rf`, `-fr`, `-r -f`), on `*`,
      # `./x`, `.`, `..`, `.git`, an absolute path or the home directory. A
      # named hidden folder such as `.cache` is a reviewed path like any other.
      # `2>&1` and `&>` are redirects: the command, and its targets, go on.
      regex:
        Regex.compile!(
          "\\brm(?=(?:[<>]&[\\d-]|&>|[^\\n;|&])*\\s-\\w*[rR])(?=(?:[<>]&[\\d-]|&>|[^\\n;|&])*\\s-\\w*f)(?:[<>]&[\\d-]|&>|[^\\n;|&])*\\s[\"']?" <>
            "(?:\\*|/|\\.{1,2}/|\\.{1,2}(?![\\w.-])|\\.git(?![\\w.-])|" <>
            "(?:~|\\$HOME|\\$\\{HOME\\})/?(?:\\*|[\"'\\s]|$))(?:[<>]&[\\d-]|&>|[^\\n;|&])*"
        ),
      message:
        "Broad `rm -rf` scope can remove large parts of the repo or filesystem in a single step.",
      recovery:
        "Delete only the reviewed path, prefer dry-run listing first, and checkpoint before destructive cleanup."
    }
  ]

  def scan(input, _opts \\ []) when is_map(input) do
    normalized = normalize_input(input)
    baseline_rules = load_pack_rules("baseline")
    domain_rules = domain_rules_for(normalized)
    ai_tool_rules = ai_tool_rules_for(normalized)
    workspace_rules = workspace_rules_for(normalized)
    cost_rules = load_pack_rules("cost")
    runtime_rules = uniq_rules(baseline_rules ++ domain_rules ++ ai_tool_rules ++ workspace_rules)

    layer1 =
      []
      |> Kernel.++(Patterns.detect(normalized["content"], normalized, runtime_rules))
      |> Kernel.++(Entropy.detect(normalized["content"], normalized, runtime_rules))
      |> Kernel.++(budget_findings(normalized, cost_rules))
      |> Kernel.++(destructive_shell_findings(normalized))
      |> Kernel.++(trust_boundary_findings(normalized))
      |> Kernel.++(security_workflow_findings(normalized))
      |> Kernel.++(SemanticDrift.detect(normalized))
      |> uniq_findings()

    layer2 =
      if Semgrep.available?() and Semgrep.code_like?(normalized, force: layer1 != []) do
        case Semgrep.scan(normalized, force: layer1 != [], timeout_ms: 5_000) do
          {:ok, %{findings: sf}} -> sf
          _ -> []
        end
      else
        []
      end

    layer2b =
      if aislop_enabled?() and Aislop.available?() and Aislop.code_like?(normalized) do
        case Aislop.scan(normalized, timeout_ms: 8_000) do
          {:ok, %{status: :ok, findings: af}} -> af
          _ -> []
        end
      else
        []
      end

    combined = uniq_findings(layer1 ++ layer2 ++ layer2b)

    layer4 = Advisory.scan(normalized, combined)
    merged = uniq_findings(combined ++ layer4)
    advisory = Advisory.advisory_status(normalized, layer4)

    layer5 =
      if deepsec_enabled?() and security_domain?(normalized) and code_content?(normalized) do
        case Deepsec.should_trigger_deepsec?(normalized["session_id"], :high) do
          {:ok, true} ->
            # Run deepsec scan (this is expensive, so only for security domain)
            case MatcherScanner.deepsec_scan(
                   workspace_path:
                     Application.get_env(:controlkeel, :deepsec, [])
                     |> Keyword.get(:workspace_path),
                   session_id: normalized["session_id"],
                   task_id: normalized["task_id"]
                 ) do
              {:ok, findings} -> findings
              {:error, _} -> []
            end

          _ ->
            []
        end
      else
        []
      end

    final_merged = uniq_findings(merged ++ layer5)
    build_result(final_merged, advisory)
  end

  defp normalize_input(input) do
    %{
      "content" => Map.get(input, "content", Map.get(input, :content, "")),
      "path" => Map.get(input, "path", Map.get(input, :path)),
      "kind" => Map.get(input, "kind", Map.get(input, :kind, "code")),
      "source" => Map.get(input, "source", Map.get(input, :source)),
      "session_id" =>
        normalize_optional_integer(Map.get(input, "session_id", Map.get(input, :session_id))),
      "task_id" =>
        normalize_optional_integer(Map.get(input, "task_id", Map.get(input, :task_id))),
      "domain_pack" => normalize_domain_pack(input),
      "security_workflow_phase" =>
        normalize_optional_string_enum(
          Map.get(input, "security_workflow_phase", Map.get(input, :security_workflow_phase)),
          SecurityWorkflow.phases()
        ),
      "artifact_type" =>
        normalize_optional_string_enum(
          Map.get(input, "artifact_type", Map.get(input, :artifact_type)),
          SecurityWorkflow.artifact_types()
        ),
      "target_scope" =>
        normalize_optional_string_enum(
          Map.get(input, "target_scope", Map.get(input, :target_scope)),
          SecurityWorkflow.target_scopes()
        ),
      "policy_packs" =>
        normalize_policy_packs(Map.get(input, "policy_packs", Map.get(input, :policy_packs)))
    }
    |> Map.merge(TrustBoundary.normalize_validation_context(input))
  end

  defp domain_rules_for(normalized) do
    packs = collect_domain_packs(normalized)

    packs
    |> Enum.flat_map(fn pack ->
      case PackLoader.load(pack) do
        {:ok, rules} -> rules
        {:error, _} -> []
      end
    end)
    |> uniq_rules()
  end

  defp collect_domain_packs(%{"domain_pack" => domain_pack, "policy_packs" => policy_packs}) do
    singular =
      case domain_pack do
        pack when is_binary(pack) and pack != "" -> [pack]
        _ -> []
      end

    list_packs =
      (policy_packs || [])
      |> Enum.filter(&Domains.supported_pack?/1)

    (singular ++ list_packs)
    |> Enum.uniq()
    |> Enum.filter(&Domains.supported_pack?/1)
  end

  defp ai_tool_rules_for(input) do
    if ai_tools_explicitly_requested?(input) or ai_tool_config_path?(Map.get(input, "path")) or
         privileged_capability_requested?(input) do
      load_pack_rules("ai_tools")
    else
      []
    end
  end

  defp ai_tools_explicitly_requested?(%{"policy_packs" => packs}) do
    "ai_tools" in packs or
      Application.get_env(:controlkeel, :enforce_ai_tools_policy, false) == true
  end

  defp privileged_capability_requested?(input) do
    caps =
      (Map.get(input, "requested_capabilities") || []) ++
        (Map.get(input, "high_impact_capabilities") || [])

    Enum.any?(caps, &(&1 in ["network", "deploy", "secrets"]))
  end

  defp ai_tool_config_path?(path) when is_binary(path) do
    normalized = String.downcase(path)

    String.contains?(normalized, "/.cursor/") or
      String.contains?(normalized, "/.factory/") or
      String.contains?(normalized, "/.warp/") or
      String.contains?(normalized, "/.codeium/") or
      String.contains?(normalized, "/.copilot/") or
      String.contains?(normalized, "/.vscode/") or
      String.starts_with?(normalized, ".cursor/") or
      String.starts_with?(normalized, ".factory/") or
      String.starts_with?(normalized, ".warp/") or
      String.starts_with?(normalized, ".codeium/") or
      String.starts_with?(normalized, ".copilot/") or
      String.starts_with?(normalized, ".vscode/")
  end

  defp ai_tool_config_path?(_path), do: false

  defp normalize_domain_pack(input) do
    direct =
      Map.get(input, "domain_pack") ||
        Map.get(input, :domain_pack)

    case normalize_supported_pack(direct) do
      nil ->
        input
        |> Map.get("session_id", Map.get(input, :session_id))
        |> session_domain_pack()

      pack ->
        pack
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

  defp normalize_supported_pack(nil), do: nil

  defp normalize_supported_pack(value) do
    pack = Domains.normalize_pack(value, "__unsupported__")
    if Domains.supported_pack?(pack), do: pack, else: nil
  end

  defp session_domain_pack(nil), do: nil

  defp session_domain_pack(session_id) do
    case Mission.get_session(session_id) do
      nil ->
        nil

      session ->
        (session.execution_brief || %{})
        |> Map.get("domain_pack")
        |> normalize_supported_pack()
    end
  end

  defp budget_findings(
         %{"session_id" => nil, "kind" => kind, "path" => path, "source" => source},
         rules
       )
       when is_binary(source) and source != "patch_review" and is_list(rules) and
              length(rules) > 0 do
    [
      %Scanner.Finding{
        id: budget_fingerprint("cost.untracked_budget", 0, 0, 0),
        severity: "medium",
        category: "cost",
        rule_id: "cost.untracked_budget",
        decision: "warn",
        plain_message:
          "Budget tracking is disabled for anonymous validation (no session_id). Cost guardrails cannot be enforced — attach a session to enable budget checks.",
        location: %{"path" => path, "kind" => kind},
        metadata: %{
          "scanner" => "fast_path",
          "matcher" => "budget",
          "untracked" => true,
          "reason" => "anonymous_validate"
        }
      }
    ]
  end

  defp budget_findings(%{"session_id" => nil}, _rules), do: []

  defp budget_findings(%{"session_id" => session_id, "kind" => kind, "path" => path}, rules) do
    case Mission.get_session(session_id) do
      nil ->
        []

      session ->
        budget_cents = session.budget_cents || 0
        spent_cents = session.spent_cents || 0

        if budget_cents <= 0 do
          []
        else
          ratio = spent_cents / budget_cents

          rules
          |> Enum.filter(fn %Rule{matcher: %{"type" => "budget", "ratio_gte" => threshold}} ->
            ratio >= threshold
          end)
          |> Enum.map(fn rule ->
            %Scanner.Finding{
              id: budget_fingerprint(rule.id, session.id, spent_cents, budget_cents),
              severity: rule.severity,
              category: rule.category,
              rule_id: rule.id,
              decision: Scanner.Finding.action_to_decision(rule.action),
              plain_message: rule.plain_message,
              location: %{"path" => path, "kind" => kind},
              metadata: %{
                "scanner" => "fast_path",
                "matcher" => "budget",
                "spent_cents" => spent_cents,
                "budget_cents" => budget_cents,
                "budget_ratio" => Float.round(ratio, 3)
              }
            }
          end)
        end
    end
  end

  defp workspace_rules_for(%{"session_id" => nil}), do: []

  defp workspace_rules_for(%{"session_id" => session_id}) do
    Platform.session_policy_rules(session_id)
  end

  defp trust_boundary_findings(normalized) do
    {_context, findings} = TrustBoundary.findings_for_validation(normalized)
    findings
  end

  defp destructive_shell_findings(%{"kind" => "shell", "content" => content} = normalized)
       when is_binary(content) do
    @destructive_shell_patterns
    |> Enum.flat_map(fn pattern ->
      pattern.regex
      |> Regex.scan(content)
      |> Enum.find(fn [match | _rest] -> not temporary_cleanup?(pattern.id, match) end)
      |> case do
        nil ->
          []

        [match | _rest] ->
          [
            destructive_shell_finding(
              pattern.id,
              pattern.message,
              match,
              normalized,
              pattern.recovery
            )
          ]
      end
    end)
  end

  defp destructive_shell_findings(_normalized), do: []

  # `rm -rf` where every target is something inside a temporary directory. The
  # directory itself, `/tmp/*` and any path with `..` still count.
  defp temporary_cleanup?("destructive.shell.rm_rf_repo_scope", match) do
    targets =
      match
      |> String.replace(~r/\s#.*$/, "")
      |> drop_redirects()
      |> shell_words()
      |> Enum.drop(1)
      |> Enum.reject(&String.starts_with?(&1, "-"))

    targets != [] and
      Enum.all?(targets, fn target ->
        Regex.match?(
          ~r{^(?:/private)?/(?:tmp|var/tmp|var/folders/[^/*]+/[^/*]+/T)/[A-Za-z0-9_.][^$`<>()]*$},
          target
        ) and not String.contains?(target, "..") and not String.ends_with?(target, "/.")
      end)
  end

  defp temporary_cleanup?(_id, _match), do: false

  # A `>` inside a quoted path is part of the path, so quoted text is matched
  # first and kept.
  defp drop_redirects(command) do
    Regex.replace(
      ~r/("[^"]*"|'[^']*')|\s(?:\d*|&)>>?\s*(?:&\d|(?:"[^"]*"|'[^']*'|[^\s&;|<>"'])+)(?=\s|$)/,
      command,
      fn
        _redirect, "" -> " "
        _match, quoted -> quoted
      end
    )
  end

  # Unreadable quoting and backslash escapes (`\\.\\.`) give no words, so
  # nothing is exempt.
  defp shell_words(command) do
    if String.contains?(command, "\\"), do: [], else: OptionParser.split(command)
  rescue
    _error -> []
  end

  defp security_workflow_findings(normalized) do
    kind = normalized["kind"] || "code"
    always_evaluate = kind in ["code", "shell"]
    phase = normalized["security_workflow_phase"]

    target_scope_required =
      phase == "reproduction" and is_nil(normalized["target_scope"])

    cond do
      always_evaluate ->
        build_security_workflow_findings(normalized)

      target_scope_required ->
        build_security_workflow_findings(normalized)

      SecurityWorkflow.security_validation_requested?(normalized) ->
        build_security_workflow_findings(normalized)

      true ->
        []
    end
  end

  defp build_security_workflow_findings(normalized) do
    phase = normalized["security_workflow_phase"]
    artifact_type = normalized["artifact_type"]
    target_scope = normalized["target_scope"] || "unknown"
    content = normalized["content"] || ""
    access_mode = cyber_access_mode(normalized)
    location = %{"path" => normalized["path"], "kind" => normalized["kind"]}

    []
    |> maybe_append_security_finding(
      SecurityWorkflow.reproduction_like?(phase, artifact_type) and target_scope == "unknown",
      "security.workflow.live_target_ambiguity",
      "critical",
      "block",
      "Reproduction-style security work requires an owned or authorized target scope; `unknown` is not allowed.",
      location,
      %{"target_scope" => target_scope, "phase" => phase, "artifact_type" => artifact_type}
    )
    |> maybe_append_security_finding(
      SecurityWorkflow.reproduction_like?(phase, artifact_type) and
        access_mode != "verified_research",
      "security.workflow.access_mode_reproduction",
      "critical",
      "block",
      "Reproduction-style workflows require `verified_research` mode and should stay on isolated runtime paths.",
      location,
      %{"cyber_access_mode" => access_mode, "phase" => phase, "artifact_type" => artifact_type}
    )
    |> maybe_append_security_finding(
      artifact_type == "disclosure_text" and SecurityWorkflow.sensitive_disclosure?(content),
      "security.workflow.unsafe_disclosure_content",
      "critical",
      "block",
      "Disclosure artifacts should reference evidence and patches without embedding dangerous exploit details.",
      location,
      %{"artifact_type" => artifact_type, "redaction_required" => true}
    )
    |> maybe_append_security_finding(
      SecurityWorkflow.exploit_chain_indicators?(content),
      "security.workflow.exploit_chain_escalation",
      "high",
      if(access_mode == "standard", do: "block", else: "warn"),
      "Exploit-chain or escalation language requires tighter review and may exceed the allowed defensive workflow mode.",
      location,
      %{"cyber_access_mode" => access_mode, "phase" => phase}
    )
    |> maybe_append_security_finding(
      phase in ["patch", "validation"] and
        not SecurityWorkflow.validation_evidence_present?(content),
      "security.workflow.missing_patch_validation_evidence",
      "medium",
      "warn",
      "Patch and validation phases should include explicit tests, proof references, or regression evidence.",
      location,
      %{"phase" => phase, "artifact_type" => artifact_type}
    )
    |> maybe_append_security_finding(
      target_scope == "authorized_third_party" and access_mode == "standard",
      "security.workflow.unsupported_authorization_claim",
      "high",
      "block",
      "Third-party authorized testing claims require a defensive-security or verified-research mode with stronger review.",
      location,
      %{"cyber_access_mode" => access_mode, "target_scope" => target_scope}
    )
  end

  defp destructive_shell_finding(rule_id, message, matched_command, normalized, recovery) do
    %Scanner.Finding{
      id: shell_fingerprint(rule_id, normalized["path"], matched_command),
      severity: "critical",
      category: "destructive_operation",
      rule_id: rule_id,
      decision: "block",
      plain_message: message,
      location: %{"path" => normalized["path"], "kind" => normalized["kind"]},
      metadata: %{
        "scanner" => "fast_path",
        "matcher" => "destructive_shell",
        "matched_text_redacted" => "[redacted]",
        "checkpoint_recommended" => true,
        "requires_human_review" => true,
        "recovery_guidance" => recovery,
        "rollback_hint" =>
          "Pause, create a checkpoint or proof-backed snapshot, and prefer an explicit path-scoped revert over repo-wide cleanup.",
        "safe_alternative" =>
          "Use a dry-run and an explicit path instead of a repo-wide destructive command."
      }
    }
  end

  defp maybe_append_security_finding(
         findings,
         false,
         _rule_id,
         _severity,
         _decision,
         _message,
         _location,
         _metadata
       ),
       do: findings

  defp maybe_append_security_finding(
         findings,
         true,
         rule_id,
         severity,
         decision,
         message,
         location,
         metadata
       ) do
    [
      %Scanner.Finding{
        id: shell_fingerprint(rule_id, location["path"], "#{decision}:#{message}"),
        severity: severity,
        category: "security",
        rule_id: rule_id,
        decision: decision,
        plain_message: message,
        location: location,
        metadata:
          SecurityWorkflow.ensure_vulnerability_metadata(
            Map.merge(
              %{
                "scanner" => "fast_path",
                "matcher" => "security_workflow"
              },
              metadata
            ),
            %{
              affected_component: location["path"] || "security_workflow",
              evidence_type: evidence_type_for_artifact(metadata["artifact_type"]),
              maintainer_scope: "first_party"
            }
          )
      }
      | findings
    ]
  end

  defp build_result(findings, advisory)

  defp build_result([], advisory) do
    %Scanner.Result{
      allowed: true,
      decision: "allow",
      summary: "No issues detected.",
      findings: [],
      scanned_at: scanned_at(),
      advisory: advisory
    }
  end

  defp build_result(findings, advisory) do
    decision = findings |> Enum.map(& &1.decision) |> final_decision()

    %Scanner.Result{
      allowed: decision != "block",
      decision: decision,
      summary: summary_for(decision, findings),
      findings: findings,
      scanned_at: scanned_at(),
      advisory: advisory
    }
  end

  defp summary_for("block", findings),
    do: "Blocked #{length(findings)} finding(s): " <> categories_summary(findings)

  defp summary_for("warn", findings),
    do: "Warnings detected (#{length(findings)}): " <> categories_summary(findings)

  defp summary_for(_decision, _findings), do: "No issues detected."

  defp categories_summary(findings) do
    findings
    |> Enum.map(& &1.category)
    |> Enum.uniq()
    |> Enum.join(", ")
  end

  defp final_decision(decisions) do
    cond do
      "block" in decisions -> "block"
      "warn" in decisions -> "warn"
      true -> "allow"
    end
  end

  defp uniq_findings(findings) do
    findings
    |> Enum.uniq_by(fn finding ->
      {finding.rule_id, finding.metadata["matched_text_redacted"],
       finding.metadata["budget_ratio"]}
    end)
  end

  defp uniq_rules(rules) do
    Enum.uniq_by(rules, & &1.id)
  end

  defp normalize_optional_integer(nil), do: nil
  defp normalize_optional_integer(value) when is_integer(value), do: value

  defp normalize_optional_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} -> parsed
      _ -> nil
    end
  end

  defp normalize_optional_integer(_value), do: nil

  defp normalize_optional_string_enum(nil, _allowed), do: nil

  defp normalize_optional_string_enum(value, allowed) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed in allowed, do: trimmed, else: nil
  end

  defp normalize_optional_string_enum(_value, _allowed), do: nil

  defp cyber_access_mode(%{"session_id" => session_id}) when is_integer(session_id) do
    case Mission.get_session(session_id) do
      nil -> "standard"
      session -> SecurityWorkflow.session_cyber_access_mode(session)
    end
  end

  defp cyber_access_mode(_normalized), do: "standard"

  defp scanned_at do
    DateTime.utc_now()
    |> DateTime.truncate(:second)
    |> DateTime.to_iso8601()
  end

  defp budget_fingerprint(rule_id, session_id, spent_cents, budget_cents) do
    seed = "#{rule_id}:#{session_id}:#{spent_cents}:#{budget_cents}"
    "fp_" <> (:crypto.hash(:sha256, seed) |> Base.encode16(case: :lower) |> binary_part(0, 12))
  end

  defp shell_fingerprint(rule_id, path, matched_command) do
    seed = "#{rule_id}:#{path}:#{matched_command}"
    "fp_" <> (:crypto.hash(:sha256, seed) |> Base.encode16(case: :lower) |> binary_part(0, 12))
  end

  # Load a core policy pack, degrading to an empty rule set (with a warning) instead of
  # raising when a pack is missing or malformed. A bad pack must not take down every
  # validation: the other layers (entropy, destructive-shell, trust-boundary,
  # security-workflow) still run, so the scanner stays available with a reduced rule set.
  defp load_pack_rules(name) do
    case PackLoader.load(name) do
      {:ok, rules} ->
        rules

      {:error, reason} ->
        Logger.warning(
          "[scanner] policy pack #{name} unavailable (#{inspect(reason)}); continuing with a reduced rule set"
        )

        []
    end
  end

  defp deepsec_enabled? do
    Application.get_env(:controlkeel, :deepsec, [])
    |> Keyword.get(:enabled, false)
  end

  defp aislop_enabled? do
    Application.get_env(:controlkeel, :aislop, [])
    |> Keyword.get(:enabled, false)
  end

  defp security_domain?(normalized) do
    domain_pack = normalized["domain_pack"]
    domain_pack in ["security", nil]
  end

  defp code_content?(normalized) do
    kind = normalized["kind"] || "code"
    kind in ["code", "source", "config"]
  end

  defp evidence_type_for_artifact("binary_report"), do: "binary_report"
  defp evidence_type_for_artifact("telemetry_rule"), do: "telemetry"
  defp evidence_type_for_artifact("diff"), do: "diff"
  defp evidence_type_for_artifact(_artifact_type), do: "source"
end
