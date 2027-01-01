defmodule ControlKeel.SkillsTest do
  use ExUnit.Case, async: false

  alias ControlKeel.Skills
  alias ControlKeel.Skills.Activation
  alias ControlKeel.Skills.Exporter
  alias ControlKeel.Skills.Parser
  alias ControlKeel.Skills.Renderer

  @root Path.expand("../..", __DIR__)

  setup do
    tmp_dir =
      Path.join(System.tmp_dir!(), "controlkeel-skills-#{System.unique_integer([:positive])}")

    File.rm_rf!(tmp_dir)
    File.mkdir_p!(tmp_dir)

    original_home = System.get_env("HOME")
    original_controlkeel_home = System.get_env("CONTROLKEEL_HOME")
    System.put_env("HOME", tmp_dir)
    System.put_env("CONTROLKEEL_HOME", tmp_dir)

    on_exit(fn ->
      if original_home do
        System.put_env("HOME", original_home)
      else
        System.delete_env("HOME")
      end

      if original_controlkeel_home do
        System.put_env("CONTROLKEEL_HOME", original_controlkeel_home)
      else
        System.delete_env("CONTROLKEEL_HOME")
      end

      Activation.reset()
      File.rm_rf!(tmp_dir)
    end)

    {:ok, tmp_dir: tmp_dir}
  end

  test "parser supports YAML lists, nested metadata, malformed description fallback, and recursive resources",
       %{tmp_dir: tmp_dir} do
    project_root = Path.join(tmp_dir, "project")
    skill_dir = Path.join(project_root, ".agents/skills/acme-skill")

    File.mkdir_p!(Path.join(skill_dir, "references"))
    File.mkdir_p!(Path.join(skill_dir, "scripts"))
    File.mkdir_p!(Path.join(skill_dir, "assets"))
    File.mkdir_p!(Path.join(skill_dir, "agents"))

    File.write!(Path.join(skill_dir, "references/guide.md"), "# Guide\n")
    File.write!(Path.join(skill_dir, "scripts/check.sh"), "#!/usr/bin/env sh\n")
    File.write!(Path.join(skill_dir, "assets/template.txt"), "template\n")

    File.write!(
      Path.join(skill_dir, "agents/openai.yaml"),
      """
      metadata:
        compatibility_targets:
          - github-repo
      """
    )

    File.write!(
      Path.join(skill_dir, "SKILL.md"),
      """
      ---
      name: acme-skill
      description: Review code: security and costs
      compatibility:
        - codex
        - claude-plugin
      allowed-tools:
        - ck_validate
      metadata:
        ck_mcp_tools:
          - ck_budget
      ---
      # Acme Skill

      Read the [guide](references/guide.md) before acting.
      """
    )

    assert {:ok, skill} = Parser.parse(Path.join(skill_dir, "SKILL.md"), "project")
    assert skill.name == "acme-skill"
    assert skill.description == "Review code: security and costs"
    assert Enum.sort(skill.compatibility_targets) == ["claude-plugin", "codex", "github-repo"]
    assert Enum.sort(skill.required_mcp_tools) == ["ck_budget", "ck_validate"]

    assert Enum.sort(skill.resources) == [
             "agents/openai.yaml",
             "assets/template.txt",
             "references/guide.md",
             "scripts/check.sh"
           ]

    assert skill.user_invocable == true
  end

  test "parser normalizes modern skill frontmatter and surfaces portability diagnostics", %{
    tmp_dir: tmp_dir
  } do
    skill_dir = Path.join(tmp_dir, "modern-skill")
    File.mkdir_p!(skill_dir)

    File.write!(Path.join(skill_dir, "SKILL.md"), """
    ---
    name: modern-skill
    description: Use this for isolated security review. Do not use for general coding.
    context: fork
    agent: Explore
    allowed-tools: Read Grep
    disallowed-tools:
      - Bash
    paths:
      - lib/**/*.ex
    hooks:
      PreToolUse:
        - matcher: Bash
          hooks:
            - type: command
              command: ./validate.sh
    model: sonnet
    effort: high
    shell: bash
    ---
    # Modern Skill

    ## Workflow
    1. Review the target.

    ## Output Format
    Return findings.

    ## Example
    One issue.

    Edge case: if input is missing, ask for a path.
    """)

    assert {:ok, skill} = Parser.parse(Path.join(skill_dir, "SKILL.md"), "project")
    assert skill.context == "fork"
    assert skill.agent == "Explore"
    assert skill.allowed_tools == ["Read", "Grep"]
    assert skill.disallowed_tools == ["Bash"]
    assert skill.paths == ["lib/**/*.ex"]
    assert skill.hooks["PreToolUse"]
    assert skill.model == "sonnet"
    assert skill.effort == "high"
    assert skill.shell == "bash"
    assert Enum.any?(skill.diagnostics, &(&1.code == "context_fork_target_variance"))
    assert Enum.any?(skill.diagnostics, &(&1.code == "skill_hooks_target_variance"))
  end

  test "parser populates owner from top-level frontmatter and metadata.owner fallback", %{
    tmp_dir: tmp_dir
  } do
    skill_dir_a = Path.join(tmp_dir, "owned-a")
    File.mkdir_p!(skill_dir_a)

    File.write!(Path.join(skill_dir_a, "SKILL.md"), """
    ---
    name: owned-a
    description: Use this for data pipeline work. Do not use for UI tasks.
    owner: data-team
    ---
    # Owned A
    """)

    assert {:ok, skill_a} = Parser.parse(Path.join(skill_dir_a, "SKILL.md"), "project")
    assert skill_a.owner == "data-team"

    skill_dir_b = Path.join(tmp_dir, "owned-b")
    File.mkdir_p!(skill_dir_b)

    File.write!(Path.join(skill_dir_b, "SKILL.md"), """
    ---
    name: owned-b
    description: Use this for security audits. Do not use for general reviews.
    metadata:
      owner: security-team
    ---
    # Owned B
    """)

    assert {:ok, skill_b} = Parser.parse(Path.join(skill_dir_b, "SKILL.md"), "project")
    assert skill_b.owner == "security-team"

    skill_dir_c = Path.join(tmp_dir, "unowned")
    File.mkdir_p!(skill_dir_c)

    File.write!(Path.join(skill_dir_c, "SKILL.md"), """
    ---
    name: unowned
    description: Use this for general tasks. Do not use for critical paths.
    ---
    # Unowned
    """)

    assert {:ok, skill_c} = Parser.parse(Path.join(skill_dir_c, "SKILL.md"), "project")
    assert skill_c.owner == nil
  end

  test "parser computes a stable content_hash over SKILL.md and resource files", %{
    tmp_dir: tmp_dir
  } do
    skill_dir = Path.join(tmp_dir, "hashable-skill")
    File.mkdir_p!(Path.join(skill_dir, "references"))

    skill_content = """
    ---
    name: hashable-skill
    description: Use for hashing tests. Do not use in production.
    ---
    # Hashable Skill
    """

    ref_content = "# Reference\nSome reference content.\n"

    File.write!(Path.join(skill_dir, "SKILL.md"), skill_content)
    File.write!(Path.join(skill_dir, "references/guide.md"), ref_content)

    assert {:ok, skill} = Parser.parse(Path.join(skill_dir, "SKILL.md"), "project")
    assert is_binary(skill.content_hash)
    assert String.length(skill.content_hash) == 64
    assert skill.content_hash =~ ~r/^[0-9a-f]+$/

    # Same content produces same hash (deterministic)
    assert {:ok, skill2} = Parser.parse(Path.join(skill_dir, "SKILL.md"), "project")
    assert skill.content_hash == skill2.content_hash

    # Changing a resource changes the hash
    File.write!(Path.join(skill_dir, "references/guide.md"), ref_content <> "\nExtra line.\n")
    assert {:ok, skill3} = Parser.parse(Path.join(skill_dir, "SKILL.md"), "project")
    assert skill.content_hash != skill3.content_hash

    # Changing SKILL.md itself changes the hash
    File.write!(
      Path.join(skill_dir, "SKILL.md"),
      String.replace(skill_content, "# Hashable Skill", "# Modified Skill")
    )

    assert {:ok, skill4} = Parser.parse(Path.join(skill_dir, "SKILL.md"), "project")
    assert skill.content_hash != skill4.content_hash
  end

  test "project-local skills are gated unless trusted", %{tmp_dir: tmp_dir} do
    project_root = Path.join(tmp_dir, "project")
    skill_dir = Path.join(project_root, ".agents/skills/project-only")
    File.mkdir_p!(skill_dir)

    File.write!(
      Path.join(skill_dir, "SKILL.md"),
      """
      ---
      name: project-only
      description: Only available when the project is trusted
      ---
      # Project only
      """
    )

    untrusted = Skills.analyze(project_root)
    refute Enum.any?(untrusted.skills, &(&1.name == "project-only"))
    assert untrusted.trusted_project? == false
    assert Enum.any?(untrusted.diagnostics, &(&1.code == "project_skills_untrusted"))

    trusted = Skills.analyze(project_root, trust_project_skills: true)
    assert trusted.trusted_project? == true
    assert Enum.any?(trusted.skills, &(&1.name == "project-only"))
  end

  test "registry discovers codex-native project skills when trusted", %{tmp_dir: tmp_dir} do
    project_root = Path.join(tmp_dir, "project")
    skill_dir = Path.join(project_root, ".codex/skills/codex-native")
    File.mkdir_p!(skill_dir)

    File.write!(
      Path.join(skill_dir, "SKILL.md"),
      """
      ---
      name: codex-native
      description: Native Codex skill
      ---
      # Codex native
      """
    )

    analysis = Skills.analyze(project_root, trust_project_skills: true)
    assert Enum.any?(analysis.skills, &(&1.name == "codex-native"))
  end

  test "registry prefers priv builtin when project copies the same skill name", %{
    tmp_dir: tmp_dir
  } do
    project_root = Path.join(tmp_dir, "project")
    agents_dir = Path.join(project_root, ".agents/skills/controlkeel-governance")
    File.mkdir_p!(agents_dir)

    File.write!(
      Path.join(agents_dir, "SKILL.md"),
      """
      ---
      name: controlkeel-governance
      description: project duplicate
      ---
      # Project duplicate body
      """
    )

    analysis = Skills.analyze(project_root, trust_project_skills: true)
    skill = Enum.find(analysis.skills, &(&1.name == "controlkeel-governance"))
    assert skill
    assert String.contains?(skill.path, "/priv/skills/")
    refute String.contains?(skill.body, "Project duplicate body")
    assert Enum.any?(analysis.diagnostics, &(&1.code == "shadowed_skill"))
  end

  test "registry does not warn when codex and open-standard copies mirror each other", %{
    tmp_dir: tmp_dir
  } do
    project_root = Path.join(tmp_dir, "project")
    codex_dir = Path.join(project_root, ".codex/skills/mirrored-skill")
    compat_dir = Path.join(project_root, ".agents/skills/mirrored-skill")
    File.mkdir_p!(codex_dir)
    File.mkdir_p!(compat_dir)

    skill_contents = """
    ---
    name: mirrored-skill
    description: Mirrored skill copy
    ---
    # Mirrored
    """

    File.write!(Path.join(codex_dir, "SKILL.md"), skill_contents)
    File.write!(Path.join(compat_dir, "SKILL.md"), skill_contents)

    analysis = Skills.analyze(project_root, trust_project_skills: true)
    assert Enum.count(analysis.skills, &(&1.name == "mirrored-skill")) == 1
    refute Enum.any?(analysis.diagnostics, &(&1.code == "shadowed_skill"))
  end

  test "renderer applies target-family metadata from agents yaml", %{tmp_dir: tmp_dir} do
    skill_dir = Path.join(tmp_dir, "render-skill")
    File.mkdir_p!(Path.join(skill_dir, "agents"))

    File.write!(
      Path.join(skill_dir, "SKILL.md"),
      """
      ---
      name: render-skill
      description: Render target-aware instructions
      compatibility:
        - codex
      ---
      # Render Skill
      """
    )

    File.write!(
      Path.join(skill_dir, "agents/codex.yaml"),
      """
      frontmatter:
        role: codex
      instructions_prefix: Use the Codex plugin workflow.
      instructions_suffix: Finish with ControlKeel validation.
      """
    )

    assert {:ok, skill} = Parser.parse(Path.join(skill_dir, "SKILL.md"), "project")
    rendered = Renderer.render(skill, target: "codex")

    assert rendered.target_family == "codex"
    assert rendered.metadata["instructions_prefix"] == "Use the Codex plugin workflow."
    assert rendered.content =~ "role: \"codex\""
    assert rendered.content =~ "Use the Codex plugin workflow."
    assert rendered.content =~ "Finish with ControlKeel validation."
  end

  test "parser warns when a custom skill lacks trigger boundaries, workflow, and examples", %{
    tmp_dir: tmp_dir
  } do
    skill_dir = Path.join(tmp_dir, "fragile-skill")
    File.mkdir_p!(skill_dir)

    File.write!(
      Path.join(skill_dir, "SKILL.md"),
      """
      ---
      name: fragile-skill
      description: Helps with proposals
      ---
      # Fragile Skill

      Write something helpful for the user.
      """
    )

    assert {:ok, skill} = Parser.parse(Path.join(skill_dir, "SKILL.md"), "project")

    codes = Enum.map(skill.diagnostics, & &1.code)

    assert "weak_trigger_description" in codes
    assert "missing_negative_boundaries" in codes
    assert "missing_workflow_section" in codes
    assert "missing_output_format_section" in codes
    assert "missing_examples_section" in codes
    assert "missing_edge_case_guidance" in codes
  end

  test "parser accepts a well-structured custom skill without skill-quality warnings", %{
    tmp_dir: tmp_dir
  } do
    skill_dir = Path.join(tmp_dir, "proposal-generator")
    File.mkdir_p!(skill_dir)

    File.write!(
      Path.join(skill_dir, "SKILL.md"),
      """
      ---
      name: proposal-generator
      description: >
        Generates professional business proposals. Use this skill whenever the user asks to
        write a proposal, draft a proposal, create a proposal, or prepare a client-ready
        proposal document. Do not use for internal project plans, SOWs, or technical specs.
      ---
      ## Overview

      Generate a client-ready proposal from project details.

      ## Workflow

      1. Collect the client name, scope, timeline, and pricing status.
      2. Draft the proposal sections in order.
      3. Review the output against the format rules below.

      ## Output Format

      - Markdown
      - 500-800 words
      - H2 headings for each main section

      ## Examples

      Happy path:
      - Input: "Proposal for Acme website redesign, 3 months, $15,000"
      - Expected behavior: produce a complete proposal with pricing.

      Edge case:
      - Input: "Proposal for a client, not sure about pricing yet"
      - Expected behavior: omit pricing and note that pricing is pending if missing.
      """
    )

    assert {:ok, skill} = Parser.parse(Path.join(skill_dir, "SKILL.md"), "project")

    quality_codes =
      skill.diagnostics
      |> Enum.map(& &1.code)
      |> Enum.filter(&String.contains?(&1, ["trigger", "workflow", "output", "examples", "edge"]))

    assert quality_codes == []
  end

  test "parser warns about third-party skill frontmatter drift", %{tmp_dir: tmp_dir} do
    skill_dir = Path.join(tmp_dir, "third-party-skill")
    File.mkdir_p!(skill_dir)

    long_when_to_use = String.duplicate("Use for carefully scoped validation work. ", 45)

    File.write!(
      Path.join(skill_dir, "SKILL.md"),
      """
      ---
      name: third-party-skill
      description: >
        Use this skill whenever the user asks for third-party validation. Do not use for
        unrelated implementation work or production deploys.
      when_to_use: "#{long_when_to_use}"
      version: "1.0.0"
      triggers:
        - legacy-trigger
      bespoke-field: "host-specific"
      ---
      ## Overview

      Validate imported skill material without trusting it blindly.

      ## Workflow

      1. Inspect the skill metadata.
      2. Check examples and references.
      3. Report compatibility risks.

      ## Output Format

      - Markdown findings.

      ## Examples

      Happy path:
      - Input: "Review this external skill pack."
      - Expected behavior: flag drift and preserve useful patterns.

      Edge case:
      - Input: "Install this immediately."
      - Expected behavior: ask for review before installation if missing trust.
      """
    )

    assert {:ok, skill} = Parser.parse(Path.join(skill_dir, "SKILL.md"), "project")

    codes = Enum.map(skill.diagnostics, & &1.code)

    assert "unsupported_frontmatter_field" in codes
    assert "activation_metadata_too_long" in codes
  end

  test "parser warns when daemon role fields are used as skill metadata", %{tmp_dir: tmp_dir} do
    skill_dir = Path.join(tmp_dir, "docs-librarian")
    File.mkdir_p!(skill_dir)

    File.write!(
      Path.join(skill_dir, "SKILL.md"),
      """
      ---
      name: docs-librarian
      description: Use this skill when asked to review documentation upkeep workflows. Do not use for direct production publishing.
      id: docs-librarian
      purpose: Keep docs aligned with shipped behavior.
      watch:
        - when a pull request is merged
      routines:
        - propose docs updates for changed behavior
      deny:
        - publish externally visible docs
      schedule: "0 9 * * *"
      ---
      ## Workflow

      1. Review the requested documentation workflow.
      2. Identify missing verification or approval gates.
      3. Return focused recommendations.

      ## Output Format

      - Findings
      - Suggested edits

      ## Examples

      Good:
      - Input: "Review this docs maintenance role."
      - Expected behavior: warn if role fields are mixed into skill metadata.
      """
    )

    assert {:ok, skill} = Parser.parse(Path.join(skill_dir, "SKILL.md"), "project")

    refute Enum.any?(skill.diagnostics, &(&1.code == "unsupported_frontmatter_field"))

    assert skill.diagnostics
           |> Enum.filter(&(&1.code == "daemon_frontmatter_in_skill"))
           |> Enum.map(& &1.message)
           |> tap(fn messages -> assert length(messages) == 6 end)
           |> Enum.any?(&String.contains?(&1, "DAEMON.md-style surface"))
  end

  test "parser warns when a custom skill becomes monolithic without linked references", %{
    tmp_dir: tmp_dir
  } do
    skill_dir = Path.join(tmp_dir, "mega-operator")
    File.mkdir_p!(skill_dir)

    long_sections =
      1..6
      |> Enum.map_join("\n\n", fn index ->
        """
        ## Section #{index}

        #{String.duplicate("Detailed instruction block for repeated operator behavior.\n", 18)}
        """
      end)

    File.write!(
      Path.join(skill_dir, "SKILL.md"),
      """
      ---
      name: mega-operator
      description: >
        Use this skill whenever the user asks for a multi-step repository workflow, repo analysis,
        release prep, or recurring operator task. Do not use for simple one-off edits or isolated
        questions.
      ---
      ## Overview

      This skill handles a large recurring operator workflow.

      #{long_sections}
      """
    )

    assert {:ok, skill} = Parser.parse(Path.join(skill_dir, "SKILL.md"), "project")
    assert Enum.any?(skill.diagnostics, &(&1.code == "monolithic_skill_body"))
  end

  test "built-in skills validate cleanly and expose the full operator catalog" do
    result = Skills.validate(nil)

    assert result.valid? == true
    assert result.error_count == 0

    names = Enum.map(result.skills, & &1.name)

    assert Enum.sort(names) == [
             "agent-integration",
             "agent-pattern-verification",
             "align",
             "architect-first",
             "benchmark-operator",
             "bounded-loop",
             "challenge",
             "cli-for-agents",
             "communication-style",
             "continual-learning",
             "continuity",
             "controlkeel-governance",
             "cost-optimization",
             "deep-code-quality-review",
             "deslop",
             "end-of-shift",
             "false-confidence-test-audit",
             "handoff",
             "investigate",
             "orchestrate-tasks",
             "parallel-review",
             "plan-slice",
             "proof-memory",
             "reviewable-pr",
             "security-review",
             "ship-readiness",
             "standup-summary",
             "tdd-bugfix"
           ]

    governance = Enum.find(result.skills, &(&1.name == "controlkeel-governance"))
    assert "codex" in governance.compatibility_targets
    assert "claude-plugin" in governance.compatibility_targets
    assert governance.required_mcp_tools != []
  end

  test "consequential built-in skills require explicit model invocation" do
    result = Skills.validate(nil)

    for name <- [
          "cost-optimization",
          "end-of-shift",
          "false-confidence-test-audit",
          "handoff",
          "orchestrate-tasks",
          "parallel-review",
          "ship-readiness"
        ] do
      skill = Enum.find(result.skills, &(&1.name == name))
      assert skill, "missing built-in skill #{name}"
      assert skill.disable_model_invocation, "#{name} must require explicit invocation"
    end
  end

  test "closure and test audit skills expose typed result schemas" do
    result = Skills.validate(nil)

    for name <- ["end-of-shift", "false-confidence-test-audit"] do
      skill = Enum.find(result.skills, &(&1.name == name))
      assert skill.result_schema["type"] == "object"
      assert is_list(skill.result_schema["required"])
    end
  end

  test "built-in skills include observability loop guidance" do
    root = Path.expand("../..", __DIR__)
    skills = ["benchmark-operator", "proof-memory", "ship-readiness"]

    for skill <- skills do
      contents = File.read!(Path.join([root, "priv/skills", skill, "SKILL.md"]))
      assert contents =~ "ck_observability"
    end

    assert File.read!(Path.join([root, "priv/skills/ship-readiness/SKILL.md"])) =~
             "loop_status"

    for target <- [".claude/skills", ".github/skills"],
        File.dir?(Path.join(root, target)),
        skill <- skills do
      path = Path.join([root, target, skill, "SKILL.md"])

      if File.exists?(path) do
        assert File.read!(path) =~ "ck_observability"
      end
    end
  end

  test "governance requires explicit or plan-approved delegation" do
    contents =
      File.read!(Path.join([@root, "priv/skills/controlkeel-governance/SKILL.md"]))

    assert contents =~ "Delegate only when the user explicitly requests it"
    assert contents =~ "Tool availability alone is not a reason to delegate"
  end

  test "export writes codex and claude plugin bundles", %{tmp_dir: tmp_dir} do
    assert {:ok, codex_plan} = Skills.export("codex", tmp_dir, scope: "export")
    assert codex_plan.target == "codex"
    assert File.exists?(Path.join(codex_plan.output_dir, ".controlkeel-manifest.json"))

    assert File.exists?(
             Path.join(codex_plan.output_dir, ".codex/agents/controlkeel-operator.toml")
           )

    assert File.exists?(
             Path.join(codex_plan.output_dir, ".codex/agents/controlkeel-reviewer.toml")
           )

    assert File.exists?(
             Path.join(codex_plan.output_dir, ".codex/agents/controlkeel-docs-researcher.toml")
           )

    assert File.exists?(Path.join(codex_plan.output_dir, ".codex/config.toml"))
    assert File.exists?(Path.join(codex_plan.output_dir, ".codex/commands/controlkeel-review.md"))

    assert File.exists?(
             Path.join(codex_plan.output_dir, ".codex/commands/controlkeel-annotate.md")
           )

    assert File.exists?(Path.join(codex_plan.output_dir, ".codex/commands/controlkeel-last.md"))
    assert File.exists?(Path.join(codex_plan.output_dir, ".codex/hooks.json"))
    refute File.exists?(Path.join(codex_plan.output_dir, ".codex/hooks/ck-session-start.sh"))
    assert File.exists?(Path.join(codex_plan.output_dir, ".codex/hooks/ck-validate-shell.sh"))
    refute File.exists?(Path.join(codex_plan.output_dir, ".codex/hooks/ck-post-tool-use.sh"))
    assert File.exists?(Path.join(codex_plan.output_dir, ".codex/hooks/ck-user-prompt-submit.sh"))
    assert File.exists?(Path.join(codex_plan.output_dir, ".codex/hooks/ck-stop.sh"))

    codex_validate_hook =
      File.read!(Path.join(codex_plan.output_dir, ".codex/hooks/ck-validate-shell.sh"))

    assert codex_validate_hook =~ "ck_run validate --content"
    refute codex_validate_hook =~ "set -eu"

    codex_stop_hook =
      File.read!(Path.join(codex_plan.output_dir, ".codex/hooks/ck-stop.sh"))

    assert codex_stop_hook =~ "ck_run context --json"
    refute codex_stop_hook =~ "--session-id"
    assert codex_stop_hook =~ "CONTROLKEEL_STOP_HOOK_TIMEOUT_SECONDS"
    refute codex_stop_hook =~ "set -eu"

    assert File.exists?(
             Path.join(codex_plan.output_dir, ".agents/skills/controlkeel-governance/SKILL.md")
           )

    refute File.exists?(Path.join(codex_plan.output_dir, ".codex/skills"))

    assert File.exists?(Path.join(codex_plan.output_dir, "AGENTS.md"))
    assert File.exists?(Path.join(codex_plan.output_dir, "CONTROLKEEL_INSTALL.md"))
    assert File.exists?(Path.join(codex_plan.output_dir, ".controlkeel-manifest.json"))
    assert File.exists?(Path.join(codex_plan.output_dir, ".mcp.hosted.json"))
    assert File.read!(Path.join(codex_plan.output_dir, "AGENTS.md")) =~ "Primary CK loop:"

    codex_export_agent =
      File.read!(Path.join(codex_plan.output_dir, ".codex/agents/controlkeel-operator.toml"))

    assert codex_export_agent =~ "controlkeel update --json"
    assert codex_export_agent =~ "developer_instructions = "
    assert codex_export_agent =~ "nickname_candidates = "

    codex_reviewer =
      File.read!(Path.join(codex_plan.output_dir, ".codex/agents/controlkeel-reviewer.toml"))

    assert codex_reviewer =~ ~s(name = "controlkeel-reviewer")
    assert codex_reviewer =~ ~s(sandbox_mode = "read-only")

    codex_docs_researcher =
      File.read!(
        Path.join(codex_plan.output_dir, ".codex/agents/controlkeel-docs-researcher.toml")
      )

    assert codex_docs_researcher =~ ~s(name = "controlkeel-docs-researcher")
    assert codex_docs_researcher =~ ~s(sandbox_mode = "read-only")

    assert File.read!(Path.join(codex_plan.output_dir, ".codex/config.toml")) =~
             "codex_hooks = true"

    codex_hooks =
      Path.join(codex_plan.output_dir, ".codex/hooks.json")
      |> File.read!()
      |> Jason.decode!()

    refute Map.has_key?(codex_hooks["hooks"], "PostToolUse")
    assert Map.has_key?(codex_hooks["hooks"], "UserPromptSubmit")
    assert Map.has_key?(codex_hooks["hooks"], "Stop")

    codex_hooks_json = Jason.encode!(codex_hooks)
    assert codex_hooks_json =~ "CK_PROJECT_ROOT"
    refute codex_hooks_json =~ "SessionStart"
    assert codex_hooks_json =~ ".codex/hooks/ck-user-prompt-submit.sh"
    refute codex_hooks_json =~ "sh .codex/hooks"

    codex_prompt_hook = Path.join(codex_plan.output_dir, ".codex/hooks/ck-user-prompt-submit.sh")

    assert prompt_hook_output(codex_prompt_hook, "Use task-scoped review context") == ""

    assert prompt_hook_output(codex_prompt_hook, "Document api_key: and password= placeholders") ==
             ""

    assert prompt_hook_output(
             codex_prompt_hook,
             "Use " <> ("sk-" <> String.duplicate("a", 24)) <> " for this request"
           ) =~ "Potential secret material detected"

    assert {:ok, codex_plugin_plan} = Skills.export("codex-plugin", tmp_dir, scope: "export")
    assert File.exists?(Path.join(codex_plugin_plan.output_dir, ".codex-plugin/plugin.json"))
    assert File.exists?(Path.join(codex_plugin_plan.output_dir, "commands/controlkeel-review.md"))

    assert File.exists?(
             Path.join(codex_plugin_plan.output_dir, "commands/controlkeel-annotate.md")
           )

    assert File.exists?(Path.join(codex_plugin_plan.output_dir, "commands/controlkeel-last.md"))

    assert File.exists?(
             Path.join(codex_plugin_plan.output_dir, ".agents/plugins/marketplace.json")
           )

    assert File.exists?(Path.join(codex_plugin_plan.output_dir, ".mcp.hosted.json"))

    assert skill_dir_names(Path.join(@root, "priv/skills")) ==
             skill_dir_names(Path.join(codex_plugin_plan.output_dir, "skills"))

    assert {:ok, claude_plan} = Skills.export("claude-plugin", tmp_dir, scope: "export")
    assert File.exists?(Path.join(claude_plan.output_dir, ".claude-plugin/plugin.json"))

    assert File.exists?(
             Path.join(claude_plan.output_dir, "skills/controlkeel-governance/SKILL.md")
           )

    assert File.exists?(Path.join(claude_plan.output_dir, "agents/controlkeel-operator.md"))
    assert File.exists?(Path.join(claude_plan.output_dir, ".mcp.json"))
    assert File.exists?(Path.join(claude_plan.output_dir, ".mcp.hosted.json"))
    assert File.exists?(Path.join(claude_plan.output_dir, "settings.json"))
    assert File.exists?(Path.join(claude_plan.output_dir, "hooks/hooks.json"))
    assert File.exists?(Path.join(claude_plan.output_dir, "hooks/controlkeel-review.sh"))

    claude_review_sh =
      File.read!(Path.join(claude_plan.output_dir, "hooks/controlkeel-review.sh"))

    assert claude_review_sh =~ "ck_run review plan submit"
    refute claude_review_sh =~ "set -eu"

    claude_validate_shell =
      File.read!(Path.join(claude_plan.output_dir, "hooks/ck-validate-shell.sh"))

    assert claude_validate_shell =~ "ck_run validate --content"
    assert claude_validate_shell =~ "CONTROLKEEL_HOOK_TIMEOUT_SECONDS"
    refute claude_validate_shell =~ "set -eu"

    refute File.exists?(Path.join(claude_plan.output_dir, "hooks/ck-session-end.sh"))

    claude_stop = File.read!(Path.join(claude_plan.output_dir, "hooks/ck-stop.sh"))
    refute claude_stop =~ "--session-id"
    refute claude_stop =~ ~s("decision":"block")
    assert File.exists?(Path.join(claude_plan.output_dir, "hooks/controlkeel-review.ps1"))
    assert File.exists?(Path.join(claude_plan.output_dir, "commands/controlkeel-review.md"))

    assert File.exists?(Path.join(claude_plan.output_dir, "commands/controlkeel-annotate.md"))

    assert File.exists?(Path.join(claude_plan.output_dir, "commands/controlkeel-last.md"))

    assert File.read!(Path.join(claude_plan.output_dir, "CONTROLKEEL_INSTALL.md")) =~
             "@aryaminus/controlkeel"

    claude_export_agent =
      File.read!(Path.join(claude_plan.output_dir, "agents/controlkeel-operator.md"))

    assert claude_export_agent =~ "controlkeel update --json"
  end

  test "export and claude install stay idempotent with pre-existing dist and partial skill trees",
       %{
         tmp_dir: tmp_dir
       } do
    dist_root = Path.join(tmp_dir, "controlkeel/dist/codex")
    File.mkdir_p!(dist_root)
    File.write!(Path.join(dist_root, "stale.txt"), "stale")

    assert {:ok, first_plan} = Skills.export("codex", tmp_dir, scope: "export")
    assert File.exists?(Path.join(first_plan.output_dir, ".codex/config.toml"))

    assert {:ok, second_plan} = Skills.export("codex", tmp_dir, scope: "export")
    assert second_plan.output_dir == first_plan.output_dir
    refute File.exists?(Path.join(second_plan.output_dir, "stale.txt"))

    stale_skill_root = Path.join(tmp_dir, ".claude/skills/agent-integration")
    File.mkdir_p!(stale_skill_root)
    File.write!(Path.join(stale_skill_root, "SKILL.md"), "stale\n")

    assert {:ok, install} = Skills.install("claude-standalone", tmp_dir, scope: "project")
    assert install.destination == Path.join(tmp_dir, ".claude/skills")

    assert File.exists?(
             Path.join(
               tmp_dir,
               ".claude/skills/agent-integration/references/target-matrix.md"
             )
           )
  end

  test "re-install prunes CK's stale skills but never user-authored ones", %{tmp_dir: tmp_dir} do
    assert {:ok, install} = Skills.install("claude-standalone", tmp_dir, scope: "project")
    skills_root = install.destination
    manifest_path = Path.join(skills_root, ".controlkeel-skills.json")

    # CK wrote a manifest of the skills it installed.
    assert File.exists?(manifest_path)
    %{"skills" => installed} = Jason.decode!(File.read!(manifest_path))
    assert is_list(installed) and installed != []

    # Simulate a skill CK installed in a PRIOR run that no longer exists, plus
    # a skill the USER authored by hand in the same directory.
    stale_ck = Path.join(skills_root, "retired-ck-skill")
    File.mkdir_p!(stale_ck)
    File.write!(Path.join(stale_ck, "SKILL.md"), "old\n")

    user_skill = Path.join(skills_root, "my-handwritten-skill")
    File.mkdir_p!(user_skill)
    File.write!(Path.join(user_skill, "SKILL.md"), "mine\n")

    # Record the stale skill (but NOT the user's) in CK's manifest.
    File.write!(
      manifest_path,
      Jason.encode!(%{"schema_version" => 1, "skills" => installed ++ ["retired-ck-skill"]}) <>
        "\n"
    )

    assert {:ok, _} = Skills.install("claude-standalone", tmp_dir, scope: "project")

    # CK's orphan is pruned; the user's hand-authored skill is untouched.
    refute File.exists?(stale_ck)
    assert File.exists?(Path.join(user_skill, "SKILL.md"))
    refute Jason.decode!(File.read!(manifest_path))["skills"] |> Enum.member?("retired-ck-skill")
  end

  test "codex validation hook reports validator failure", %{tmp_dir: tmp_dir} do
    assert {:ok, _} = Skills.install("codex", tmp_dir, scope: "project")
    stub = Path.join(tmp_dir, "validator")
    File.write!(stub, "#!/bin/sh\nexit 1\n")
    File.chmod!(stub, 0o755)
    hook = Path.join(tmp_dir, ".codex/hooks/ck-validate-shell.sh")

    {output, 0} =
      System.cmd("sh", ["-c", "printf '%s' \"$CK_TEST_INPUT\" | sh \"$CK_HOOK_PATH\""],
        env: [
          {"CK_TEST_INPUT", Jason.encode!(%{"tool_input" => %{"command" => "echo hello"}})},
          {"CK_HOOK_PATH", hook},
          {"CONTROLKEEL_BIN", stub},
          {"CK_PROJECT_ROOT", tmp_dir}
        ]
      )

    assert Jason.decode!(output)["systemMessage"] =~ "not reachable"
    File.write!(stub, "#!/bin/sh\nprintf '%s' '{\"decision\":\"block\"}'\nexit 1\n")

    {denial, 0} =
      System.cmd("sh", ["-c", "printf '%s' \"$CK_TEST_INPUT\" | sh \"$CK_HOOK_PATH\""],
        env: [
          {"CK_TEST_INPUT", Jason.encode!(%{"tool_input" => %{"command" => "echo hello"}})},
          {"CK_HOOK_PATH", hook},
          {"CONTROLKEEL_BIN", stub},
          {"CK_PROJECT_ROOT", tmp_dir}
        ]
      )

    assert get_in(Jason.decode!(denial), ["hookSpecificOutput", "permissionDecision"]) == "deny"
  end

  test "codex stop hook warns instead of blocking when blocked findings exist", %{
    tmp_dir: tmp_dir
  } do
    assert {:ok, _install} = Skills.install("codex", tmp_dir, scope: "project")

    hook_path = Path.join(tmp_dir, ".codex/hooks/ck-stop.sh")
    bin_dir = Path.join(tmp_dir, "bin")
    File.mkdir_p!(bin_dir)

    controlkeel_stub = Path.join(bin_dir, "controlkeel")

    File.write!(
      controlkeel_stub,
      """
      #!/usr/bin/env sh
      printf '%s' '{"command":"context","data":{"active_findings":{"blocked":4}},"status":"ok"}'
      """
    )

    File.chmod!(controlkeel_stub, 0o755)

    payload =
      Jason.encode!(%{
        "session_id" => 1,
        "stop_hook_active" => false
      })

    {output, 0} =
      System.cmd("sh", ["-c", "printf '%s' \"$CK_TEST_INPUT\" | sh \"$CK_HOOK_PATH\""],
        env: [
          {"CK_TEST_INPUT", payload},
          {"CK_HOOK_PATH", hook_path},
          {"CK_PROJECT_ROOT", tmp_dir},
          {"PATH", "#{bin_dir}:#{System.get_env("PATH")}"}
        ]
      )

    refute output =~ "\"decision\":\"block\""
    assert output =~ "\"systemMessage\""
    assert output =~ "blocked finding"
  end

  test "codex stop hook still warns when only the python3 fallback is available", %{
    tmp_dir: tmp_dir
  } do
    python3 = System.find_executable("python3")
    sh = System.find_executable("sh")
    cat = System.find_executable("cat")
    coreutils = Enum.map(~w(mkdir tr mv rm), &System.find_executable/1)

    if python3 && sh && cat && Enum.all?(coreutils) do
      assert {:ok, _install} = Skills.install("codex", tmp_dir, scope: "project")

      hook_path = Path.join(tmp_dir, ".codex/hooks/ck-stop.sh")
      bin_dir = Path.join(tmp_dir, "nojq-bin")
      File.mkdir_p!(bin_dir)

      for exe <- [python3, sh, cat | coreutils],
          do: File.ln_s!(exe, Path.join(bin_dir, Path.basename(exe)))

      stub = Path.join(tmp_dir, "controlkeel-stub")

      File.write!(
        stub,
        "#!#{sh}\nprintf '%s' '{\"command\":\"context\",\"data\":{\"active_findings\":{\"blocked\":2}},\"status\":\"ok\"}'\n"
      )

      File.chmod!(stub, 0o755)

      payload = Jason.encode!(%{"session_id" => 7, "stop_hook_active" => false})

      {output, 0} =
        System.cmd(sh, ["-c", "printf '%s' \"$CK_TEST_INPUT\" | sh \"$CK_HOOK_PATH\""],
          env: [
            {"CK_TEST_INPUT", payload},
            {"CK_HOOK_PATH", hook_path},
            {"CONTROLKEEL_BIN", stub},
            {"PATH", bin_dir}
          ]
        )

      assert output =~ "blocked finding"
    end
  end

  describe "quiet Claude Code hooks" do
    test "the plugin and standalone manifests register only gating or rare events" do
      quiet = ~w(PostToolBatch SubagentStart SubagentStop TaskCreated TaskCompleted
                 ConfigChange SessionStart SessionEnd PostToolUseFailure PermissionDenied)

      plugin_events = Map.keys(Exporter.claude_hooks_manifest()["hooks"])
      standalone_events = Map.keys(Exporter.claude_manual_settings()["hooks"])

      for event <- quiet do
        refute event in plugin_events, "plugin still registers #{event}"
        refute event in standalone_events, "standalone still registers #{event}"
      end

      refute Map.has_key?(Exporter.claude_hooks_manifest()["hooks"], "PostToolUse")
      assert "PreToolUse" in plugin_events
      assert "Stop" in standalone_events

      script_names = Enum.map(Exporter.claude_plugin_hook_scripts(), &elem(&1, 0))
      refute "ck-post-write.sh" in script_names
      refute "ck-post-tool-use-failure.sh" in script_names
    end

    test "attach keeps user hooks and drops retired ControlKeel hooks", %{tmp_dir: tmp_dir} do
      settings_path = Path.join(tmp_dir, ".claude/settings.json")
      File.mkdir_p!(Path.dirname(settings_path))
      hooks_dir = Path.join(tmp_dir, ".claude/hooks")
      File.mkdir_p!(hooks_dir)

      File.write!(
        Path.join(hooks_dir, "post-tool-batch.sh"),
        "#!/usr/bin/env sh\nprintf '{\"additionalContext\":\"Tool batch completed. Call ck_validate.\"}'\n"
      )

      File.write!(
        Path.join(hooks_dir, "session-start.sh"),
        "#!/usr/bin/env sh\necho my own hook\n"
      )

      user_hook = %{"type" => "command", "command" => "./scripts/my-lint.sh"}

      custom_hook = %{
        "type" => "command",
        "command" => "sh .claude/hooks/session-start.sh.custom"
      }

      user_named_hook = %{"type" => "command", "command" => "sh .claude/hooks/session-start.sh"}

      legacy_resolver =
        "sh -c 'root=${CK_PROJECT_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}; exec sh \"$root/.claude/hooks/permission-request.sh\"'"

      File.write!(
        settings_path,
        Jason.encode!(%{
          "hooks" => %{
            "PreToolUse" => [%{"matcher" => "Bash", "hooks" => [user_hook]}],
            "SessionStart" => [%{"hooks" => [custom_hook, user_named_hook]}],
            "PermissionRequest" => [
              %{
                "matcher" => "ExitPlanMode",
                "hooks" => [%{"type" => "command", "command" => legacy_resolver}]
              }
            ],
            "PostToolBatch" => [
              %{
                "hooks" => [
                  %{
                    "type" => "command",
                    "command" =>
                      ControlKeel.Skills.Exporter.Shared.repo_hook_command(
                        ".claude/hooks/post-tool-batch.sh"
                      )
                  }
                ]
              }
            ]
          }
        })
      )

      assert {:ok, _} = Skills.install("claude-standalone", tmp_dir, scope: "project")

      hooks = settings_path |> File.read!() |> Jason.decode!() |> Map.fetch!("hooks")

      refute Map.has_key?(hooks, "PostToolBatch")
      refute File.exists?(Path.join(hooks_dir, "post-tool-batch.sh"))
      assert File.read!(Path.join(hooks_dir, "session-start.sh")) =~ "my own hook"
      assert [%{"hooks" => [^custom_hook, ^user_named_hook]}] = hooks["SessionStart"]

      permission_commands =
        for g <- hooks["PermissionRequest"], h <- g["hooks"], do: h["command"]

      refute legacy_resolver in permission_commands
      assert length(permission_commands) == 1

      pre_tool_commands =
        hooks["PreToolUse"]
        |> Enum.flat_map(& &1["hooks"])
        |> Enum.map(& &1["command"])

      assert "./scripts/my-lint.sh" in pre_tool_commands
      assert Enum.any?(pre_tool_commands, &(&1 =~ "pre-tool-use-bash.sh"))
      assert length(pre_tool_commands) == length(Enum.uniq(pre_tool_commands))

      assert {:ok, _} = Skills.install("claude-standalone", tmp_dir, scope: "project")
      again = settings_path |> File.read!() |> Jason.decode!() |> Map.fetch!("hooks")
      assert again == hooks
    end

    test "the plan hook submits the plan's text and returns without waiting", %{tmp_dir: tmp_dir} do
      stub = Path.join(tmp_dir, "controlkeel-stub")
      calls = Path.join(tmp_dir, "calls")
      body = Path.join(tmp_dir, "body")

      File.write!(stub, """
      #!/bin/sh
      echo "$*" >> "#{calls}"
      cat > "#{body}"
      printf '{"status":"ok","data":{"review":{"id":12}}}'
      """)

      File.chmod!(stub, 0o755)
      hook = Path.join(tmp_dir, "permission-request.sh")
      File.write!(hook, Exporter.review_bridge_shell_contents("claude-code"))

      run = fn input ->
        {out, 0} =
          System.cmd("sh", ["-c", "printf '%s' \"$CK_TEST_INPUT\" | sh \"$CK_HOOK_PATH\""],
            env: [
              {"CK_TEST_INPUT", Jason.encode!(input)},
              {"CK_HOOK_PATH", hook},
              {"CONTROLKEEL_BIN", stub}
            ]
          )

        out
      end

      plan = "# Plan\n\n1. Don't \"break\" it"

      reply =
        Jason.decode!(run.(%{"tool_name" => "ExitPlanMode", "tool_input" => %{"plan" => plan}}))

      assert reply["systemMessage"] =~ "review 12"
      assert File.read!(body) == plan
      assert [submit] = calls |> File.read!() |> String.split("\n", trim: true)
      assert submit =~ "review plan submit --stdin"

      assert run.(%{"tool_name" => "ExitPlanMode", "tool_input" => %{}}) == ""
    end

    test "the Claude stop hook never blocks and warns only when blocked findings rise",
         %{tmp_dir: tmp_dir} do
      hook = Path.join(tmp_dir, "stop.sh")
      File.write!(hook, Exporter.stop_hook_contents())
      File.chmod!(hook, 0o755)

      count_file = Path.join(tmp_dir, "blocked")
      stub = Path.join(tmp_dir, "controlkeel-stub")

      File.write!(stub, """
      #!/bin/sh
      printf '{"command":"context","data":{"active_findings":{"blocked":%s}},"status":"ok"}' "$(cat #{count_file})"
      """)

      File.chmod!(stub, 0o755)
      state_dir = Path.join(tmp_dir, "state")
      File.mkdir_p!(state_dir)

      run = fn blocked, active ->
        File.write!(count_file, Integer.to_string(blocked))

        payload =
          Jason.encode!(%{"session_id" => "3f2a-uuid", "stop_hook_active" => active})

        {out, 0} =
          System.cmd("sh", ["-c", "printf '%s' \"$CK_TEST_INPUT\" | sh \"$CK_HOOK_PATH\""],
            env: [
              {"CK_TEST_INPUT", payload},
              {"CK_HOOK_PATH", hook},
              {"CONTROLKEEL_BIN", stub},
              {"CONTROLKEEL_HOOK_STATE_DIR", state_dir}
            ]
          )

        out
      end

      first = run.(3, false)
      assert first =~ "3 blocked finding"
      refute first =~ "\"decision\""

      assert run.(3, false) == ""
      assert run.(2, false) == ""
      assert run.(3, false) == "", "fluctuating back to the reported count stays quiet"
      assert run.(4, false) =~ "4 blocked finding"
      assert run.(9, true) == ""
      assert run.(0, false) == ""
      assert run.(1, false) =~ "1 blocked finding", "clearing findings resets the baseline"

      state_file = Path.join(state_dir, "stop-3f2a-uuid")
      assert File.read!(state_file) == "1"
      assert File.stat!(state_dir).access == :read_write
    end
  end

  test "codex stop hook tolerates malformed hook input", %{tmp_dir: tmp_dir} do
    assert {:ok, _install} = Skills.install("codex", tmp_dir, scope: "project")

    hook_path = Path.join(tmp_dir, ".codex/hooks/ck-stop.sh")

    {output, 0} =
      System.cmd("sh", ["-c", "printf '%s' \"$CK_TEST_INPUT\" | sh \"$CK_HOOK_PATH\""],
        env: [
          {"CK_TEST_INPUT", "not-json"},
          {"CK_HOOK_PATH", hook_path}
        ]
      )

    assert output == ""
  end

  test "installer removes broken ControlKeel comment fragments", %{tmp_dir: tmp_dir} do
    repo_instructions = """
    # Repo Instructions

    Keep Phoenix guidance here.

    <!-- controlkee
    """

    File.write!(Path.join(tmp_dir, "AGENTS.md"), repo_instructions)

    assert {:ok, _install} = Skills.install("codex", tmp_dir, scope: "project")

    agents_contents = File.read!(Path.join(tmp_dir, "AGENTS.md"))

    refute agents_contents =~ ~r/<!--\s*controlkee(?!l:(?:start|end))/i
    assert agents_contents =~ "<!-- controlkeel:start -->"
    assert agents_contents =~ "<!-- controlkeel:end -->"
    assert String.split(agents_contents, "<!-- controlkeel:start -->") |> length() == 2
    assert String.split(agents_contents, "<!-- controlkeel:end -->") |> length() == 2
  end

  test "installer preserves existing AGENTS instructions and manages the CK block", %{
    tmp_dir: tmp_dir
  } do
    repo_instructions = """
    # Repo Instructions

    Keep Phoenix guidance here.
    """

    File.write!(Path.join(tmp_dir, "AGENTS.md"), repo_instructions)

    assert {:ok, _install} = Skills.install("codex", tmp_dir, scope: "project")

    agents_path = Path.join(tmp_dir, "AGENTS.md")
    agents_contents = File.read!(agents_path)

    assert agents_contents =~ "# Repo Instructions"
    assert agents_contents =~ "<!-- controlkeel:start -->"
    assert agents_contents =~ "Primary CK loop:"
    assert agents_contents =~ "<!-- controlkeel:end -->"

    assert {:ok, _install} = Skills.install("codex", tmp_dir, scope: "project")

    updated_contents = File.read!(agents_path)

    assert updated_contents =~ "# Repo Instructions"
    assert String.split(updated_contents, "<!-- controlkeel:start -->") |> length() == 2
    assert String.split(updated_contents, "<!-- controlkeel:end -->") |> length() == 2
  end

  test "codex plugin install writes a local marketplace entry and plugin bundle", %{
    tmp_dir: tmp_dir
  } do
    assert {:ok, codex_plugin_install} = Skills.install("codex-plugin", tmp_dir, scope: "project")

    assert codex_plugin_install.destination == Path.join(tmp_dir, "plugins/controlkeel")

    assert codex_plugin_install.marketplace_destination ==
             Path.join(tmp_dir, ".agents/plugins/marketplace.json")

    assert File.exists?(Path.join(tmp_dir, "plugins/controlkeel/.codex-plugin/plugin.json"))

    marketplace =
      Path.join(tmp_dir, ".agents/plugins/marketplace.json")
      |> File.read!()
      |> Jason.decode!()

    assert marketplace["name"] == "controlkeel"
    assert get_in(marketplace, ["interface", "displayName"]) == "ControlKeel"

    [plugin] = marketplace["plugins"]
    assert plugin["name"] == "controlkeel"
    assert get_in(plugin, ["source", "source"]) == "local"
    assert get_in(plugin, ["source", "path"]) == "./plugins/controlkeel"
  end

  test "cursor-native MCP uses bin/controlkeel-mcp when the tree looks like the source repo", %{
    tmp_dir: tmp_dir
  } do
    File.mkdir_p!(Path.join(tmp_dir, "lib/controlkeel"))
    File.write!(Path.join(tmp_dir, "lib/controlkeel/application.ex"), "# fixture\n")
    File.mkdir_p!(Path.join(tmp_dir, "bin"))
    File.write!(Path.join(tmp_dir, "bin/controlkeel-mcp"), "#!/bin/sh\necho ok\n")

    assert {:ok, _} = Skills.install("cursor-native", tmp_dir, scope: "project")

    mcp = Jason.decode!(File.read!(Path.join(tmp_dir, ".cursor/mcp.json")))

    assert get_in(mcp, ["mcpServers", "controlkeel", "command"]) ==
             "${workspaceFolder}/bin/controlkeel-mcp"

    assert get_in(mcp, ["mcpServers", "controlkeel", "args"]) == []
  end

  test "cursor-native MCP stays portable when a bootstrap wrapper exists", %{tmp_dir: tmp_dir} do
    :ok = ControlKeel.Project.Binding.ensure_mcp_wrapper(tmp_dir)
    wrapper = ControlKeel.Project.Binding.mcp_wrapper_path(tmp_dir)
    assert File.exists?(wrapper)

    assert {:ok, _} = Skills.install("cursor-native", tmp_dir, scope: "project")

    mcp = Jason.decode!(File.read!(Path.join(tmp_dir, ".cursor/mcp.json")))
    command = get_in(mcp, ["mcpServers", "controlkeel", "command"])
    args = get_in(mcp, ["mcpServers", "controlkeel", "args"])

    refute String.contains?(command || "", tmp_dir)
    assert command == "controlkeel"
    assert args == ["mcp", "--project-root", "."]
  end

  test "cursor plugin manifest MCP stays portable for marketplace installs", %{tmp_dir: tmp_dir} do
    manifest = ControlKeel.Skills.Exporter.cursor_plugin_manifest(tmp_dir, version: "1.2.3")
    server = get_in(manifest, ["mcpServers", "controlkeel"])

    assert server["command"] == "controlkeel"
    assert server["args"] == ["mcp", "--project-root", "."]
    assert get_in(server, ["env", "CK_PROJECT_ROOT"]) == "${workspaceFolder}"
    refute String.contains?(inspect(server), tmp_dir)
  end

  test "project-local MCP configs stay portable even when a bootstrap wrapper exists", %{
    tmp_dir: tmp_dir
  } do
    # A bootstrap wrapper exists on disk — the legacy behavior baked its
    # absolute path into committed configs, breaking teammates/moves.
    :ok = ControlKeel.Project.Binding.ensure_mcp_wrapper(tmp_dir)
    wrapper = ControlKeel.Project.Binding.mcp_wrapper_path(tmp_dir)
    assert File.exists?(wrapper)

    assert {:ok, _} = Skills.install("opencode-native", tmp_dir, scope: "project")

    opencode_mcp = Jason.decode!(File.read!(Path.join(tmp_dir, "opencode.json")))
    command = get_in(opencode_mcp, ["mcp", "controlkeel", "command"])

    # The absolute wrapper path must never leak into the committable config.
    refute command == [wrapper]
    refute Enum.any?(command, &String.starts_with?(&1, tmp_dir))
    assert hd(command) == "controlkeel"
    assert tl(command) == ["mcp", "--project-root", "."]
  end

  test "cursor-native install does not downgrade plugin.json when existing version is newer", %{
    tmp_dir: tmp_dir
  } do
    # Write a plugin.json that claims a far-future version — simulates a
    # source-synced install that is newer than the currently running binary.
    plugin_dir = Path.join(tmp_dir, ".cursor-plugin")
    File.mkdir_p!(plugin_dir)

    future_version = "99.0.0"

    File.write!(
      Path.join(plugin_dir, "plugin.json"),
      Jason.encode!(%{"name" => "controlkeel", "version" => future_version}, pretty: true) <> "\n"
    )

    # Install should succeed but must NOT overwrite the newer version.
    assert {:ok, result} = Skills.install("cursor-native", tmp_dir, scope: "project")

    plugin = Jason.decode!(File.read!(Path.join(plugin_dir, "plugin.json")))
    assert plugin["version"] == future_version

    # The install result must report the guard fired and carry the on-disk version
    # so the sync layer records the correct version in the binding.
    assert result[:version_guarded] == true
    assert result[:recorded_version] == future_version

    # AGENTS.md must still be written — the version guard only protects the
    # plugin bundle, not the instruction file.
    assert File.exists?(Path.join(tmp_dir, "AGENTS.md"))
    assert File.read!(Path.join(tmp_dir, "AGENTS.md")) =~ "ControlKeel"
  end

  test "cursor-native install writes plugin.json when existing version is older", %{
    tmp_dir: tmp_dir
  } do
    plugin_dir = Path.join(tmp_dir, ".cursor-plugin")
    File.mkdir_p!(plugin_dir)

    File.write!(
      Path.join(plugin_dir, "plugin.json"),
      Jason.encode!(%{"name" => "controlkeel", "version" => "0.0.1"}, pretty: true) <> "\n"
    )

    assert {:ok, result} = Skills.install("cursor-native", tmp_dir, scope: "project")

    plugin = Jason.decode!(File.read!(Path.join(plugin_dir, "plugin.json")))
    current = to_string(Application.spec(:controlkeel, :vsn) || "0.1.0")
    assert plugin["version"] == current

    # No version guard should fire when upgrading.
    assert result[:version_guarded] == false
    assert is_nil(result[:recorded_version])
  end

  test "install with write_agents_md: false does not overwrite AGENTS.md", %{tmp_dir: tmp_dir} do
    agents_md = Path.join(tmp_dir, "AGENTS.md")
    File.write!(agents_md, "# sentinel\n")

    assert {:ok, _} =
             Skills.install("cursor-native", tmp_dir, scope: "project", write_agents_md: false)

    assert File.read!(agents_md) == "# sentinel\n"
  end

  test "install with write_agents_md: true (default) updates AGENTS.md", %{tmp_dir: tmp_dir} do
    agents_md = Path.join(tmp_dir, "AGENTS.md")

    assert {:ok, _} = Skills.install("cursor-native", tmp_dir, scope: "project")

    assert File.exists?(agents_md)
    assert File.read!(agents_md) =~ "ControlKeel"
  end

  defp skill_dir_names(path) do
    path
    |> File.ls!()
    |> Enum.filter(&File.dir?(Path.join(path, &1)))
    |> Enum.sort()
  end

  defp prompt_hook_output(hook_path, prompt) do
    input = Jason.encode!(%{"prompt" => prompt})

    {output, 0} =
      System.cmd("sh", ["-c", "printf '%s' \"$PROMPT_INPUT\" | sh \"$HOOK_PATH\""],
        env: [{"PROMPT_INPUT", input}, {"HOOK_PATH", hook_path}],
        stderr_to_stdout: true
      )

    output
  end

  test "every registered export target produces a plan (no host silently dropped)", %{
    tmp_dir: tmp_dir
  } do
    ids = ControlKeel.Skills.SkillTarget.ids()

    failures =
      for id <- ids, reduce: [] do
        acc ->
          dir = Path.join(tmp_dir, "export-#{id}")

          case Skills.export(id, dir, scope: "export") do
            {:ok, plan} ->
              if is_binary(plan.output_dir) and File.dir?(plan.output_dir) do
                acc
              else
                [{id, :no_output_dir} | acc]
              end

            other ->
              [{id, other} | acc]
          end
      end

    assert failures == [],
           "export targets that failed to produce a plan: #{inspect(failures)}"

    # Guards against silently dropping or re-adding a host: the target set is
    # the approved full and MCP-only tiers plus Devin and the open standard.
    assert length(ids) == 25
  end

  test "invalid install scopes return an error instead of falling back", %{tmp_dir: tmp_dir} do
    assert {:error, {:unsupported_scope, "cursor-native", "user", ["project", "export"]}} =
             Skills.install("cursor-native", tmp_dir, scope: "user")

    refute File.exists?(Path.join(tmp_dir, ".cursor"))
  end

  test "open-standard installs skills, merges MCP, and keeps the user's AGENTS.md",
       %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "AGENTS.md"), "# Mine\n")
    File.write!(Path.join(tmp_dir, ".mcp.json"), ~s({"mcpServers":{"other":{"command":"x"}}}))

    assert {:ok, _} = Skills.install("open-standard", tmp_dir, scope: "project")

    assert File.exists?(Path.join(tmp_dir, ".agents/skills/controlkeel-governance/SKILL.md"))
    agents = File.read!(Path.join(tmp_dir, "AGENTS.md"))
    assert agents =~ "# Mine"
    assert agents =~ "<!-- controlkeel:start -->"

    servers = tmp_dir |> Path.join(".mcp.json") |> File.read!() |> Jason.decode!()
    assert Map.keys(servers["mcpServers"]) |> Enum.sort() == ["controlkeel", "other"]
  end

  test "antigravity installs its workspace-native bundle", %{tmp_dir: tmp_dir} do
    assert {:ok, install} =
             Skills.install("antigravity-cli-native", tmp_dir, scope: "project")

    assert install.destination == Path.join(tmp_dir, ".agents")
    refute Map.has_key?(install, :plugins_destination)
    refute File.exists?(Path.join(tmp_dir, ".agents/plugins/controlkeel"))
    assert File.exists?(Path.join(tmp_dir, ".agents/hooks/ck-validate-shell.sh"))
    assert File.exists?(Path.join(tmp_dir, ".agents/skills/controlkeel-governance/SKILL.md"))
    assert File.exists?(Path.join(tmp_dir, ".agents/hooks.json"))
    assert File.exists?(Path.join(tmp_dir, ".agents/mcp_config.json"))
    refute File.exists?(Path.join(tmp_dir, "GEMINI.md"))
    assert File.exists?(Path.join(tmp_dir, "AGENTS.md"))

    hooks_raw = tmp_dir |> Path.join(".agents/hooks.json") |> File.read!()
    refute hooks_raw =~ "controlkeel hook"
    refute hooks_raw =~ "PostToolUse"

    hooks = Jason.decode!(hooks_raw)
    stop_handlers = get_in(hooks, ["controlkeel-governance", "Stop"])
    assert [%{"type" => "command", "command" => stop_cmd}] = stop_handlers
    assert stop_cmd =~ "ck-stop.sh"

    mcp = tmp_dir |> Path.join(".agents/mcp_config.json") |> File.read!() |> Jason.decode!()
    assert is_binary(get_in(mcp, ["mcpServers", "controlkeel", "command"]))
    assert is_list(get_in(mcp, ["mcpServers", "controlkeel", "args"]))
    assert get_in(mcp, ["mcpServers", "controlkeel", "mcpServers"]) == nil

    shell_hook = File.read!(Path.join(tmp_dir, ".agents/hooks/ck-validate-shell.sh"))
    assert shell_hook =~ ".toolCall.args.CommandLine"
    assert shell_hook =~ ~s("decision":"deny")

    stop_hook = File.read!(Path.join(tmp_dir, ".agents/hooks/ck-stop.sh"))
    assert stop_hook =~ "continuationActive"
    assert stop_hook =~ ~s("decision":"continue")
  end

  test "runtime targets with project scope return unsupported_install instead of crashing", %{
    tmp_dir: tmp_dir
  } do
    for target <- ~w(devin-runtime) do
      assert {:error, {:unsupported_install, ^target, "project"}} =
               Skills.install(target, tmp_dir, scope: "project"),
             "expected #{target} to return unsupported_install for project scope"
    end
  end

  test "export-only plugin targets reject project install scope", %{tmp_dir: tmp_dir} do
    for plugin <-
          ~w(claude-plugin) do
      result = Skills.install(plugin, tmp_dir, scope: "project")

      assert match?({:error, {:unsupported_scope, ^plugin, "project", _}}, result) ||
               match?({:error, {:unsupported_install, ^plugin, "project"}}, result),
             "expected #{plugin} to reject project scope, got: #{inspect(result)}"
    end
  end

  describe "shared skill storage edge cases" do
    test "a user's own skill in .agents/skills is never claimed or pruned", %{tmp_dir: tmp_dir} do
      custom = Path.join(tmp_dir, ".agents/skills/custom")
      File.mkdir_p!(custom)

      File.write!(
        Path.join(custom, "SKILL.md"),
        "---\nname: custom\ndescription: mine\n---\n\nMy skill.\n"
      )

      for _ <- 1..2,
          do: assert({:ok, _} = Skills.install("goose-native", tmp_dir, scope: "project"))

      assert File.exists?(Path.join(custom, "SKILL.md"))

      manifest =
        tmp_dir
        |> Path.join(".agents/skills/.controlkeel-skills.json")
        |> File.read!()
        |> Jason.decode!()

      refute "custom" in manifest["skills"]
    end

    test "the OpenCode npm package publishes the shared skill tree" do
      assert ".agents/skills" in Exporter.opencode_package_manifest()["files"]
    end

    test "the OpenCode plugin is one self-contained file for both installs", %{tmp_dir: tmp_dir} do
      assert {:ok, plan} = Skills.export("opencode-native", tmp_dir, scope: "export")
      plugin = File.read!(Path.join(plan.output_dir, "index.js"))

      assert plugin ==
               File.read!(
                 Path.join(plan.output_dir, ".opencode/plugins/controlkeel-governance.ts")
               )

      # A local plugin has no node_modules, so only Node's own modules may be imported.
      imports = Regex.scan(~r/^import .* from "(.+)"$/m, plugin, capture: :all_but_first)
      assert imports != []
      assert Enum.all?(imports, fn [name] -> String.starts_with?(name, "node:") end)

      # OpenCode 2 needs an id and setup(); OpenCode 1 needs server().
      assert plugin =~ ~s(id: "controlkeel.governance")
      assert plugin =~ "async setup(ctx)"
      assert plugin =~ "async server({ directory })"
      refute Map.has_key?(Exporter.opencode_package_manifest(), "dependencies")
    end

    test "the Pi npm package declares prompts and skills that it contains", %{tmp_dir: tmp_dir} do
      assert {:ok, plan} = Skills.export("pi-native", tmp_dir, scope: "export")
      manifest = plan.output_dir |> Path.join("package.json") |> File.read!() |> Jason.decode!()

      for path <- manifest["pi"]["prompts"] ++ manifest["pi"]["skills"] do
        assert path in manifest["files"]
        assert File.dir?(Path.join(plan.output_dir, path))
      end
    end

    test "cursor plugin bundle ships skills from the shared tree", %{tmp_dir: tmp_dir} do
      assert {:ok, plan} = Skills.export("cursor-native", tmp_dir, scope: "export")

      assert File.exists?(
               Path.join(plan.output_dir, ".cursor-plugin/skills/controlkeel-governance/SKILL.md")
             )
    end

    test "codex merge replaces unmarked CK tables and honors commented headers",
         %{tmp_dir: tmp_dir} do
      config = Path.join(tmp_dir, "config.toml")

      File.write!(config, """
      model = "o3"

      [mcp_servers.controlkeel]
      command = "controlkeel"
      args = ["mcp"]

      [ mcp_servers."controlkeel".env ]
      FOO = "1"

      [mcp_servers."controlkeel.backup"]
      command = "backup-server"

      [[profiles.list]]
      name = "a"

      [features] # toggles
      web_search = true
      """)

      export = """
      # controlkeel:start
      [mcp_servers.controlkeel]
      command = "controlkeel"
      args = ["mcp", "--project-root", "."]
      # controlkeel:end
      """

      assert {:ok, _} = ControlKeel.CLI.CodexConfig.merge_export(config, export)
      toml = File.read!(config)

      assert length(String.split(toml, "[mcp_servers.controlkeel]")) == 2
      refute toml =~ ~s(mcp_servers."controlkeel".env)
      assert toml =~ ~s([mcp_servers."controlkeel.backup"])
      assert toml =~ ~s(command = "backup-server")
      assert toml =~ "[[profiles.list]]"
      assert length(Regex.scan(~r/^\[features\]/m, toml)) == 1
      assert toml =~ "web_search = true"
      assert toml =~ "codex_hooks = true"
      assert toml =~ ~s(model = "o3")
    end

    test "project installs gitignore the shared skill tree", %{tmp_dir: tmp_dir} do
      assert {:ok, _} = Skills.install("kiro-native", tmp_dir, scope: "project")
      assert File.read!(Path.join(tmp_dir, ".gitignore")) =~ ".agents/skills"
    end
  end

  describe "hooks stay quiet and respect user config on every host" do
    test "no host registers static-reminder or per-tool-call review hooks" do
      noisy = ~w(SessionStart SessionEnd PostToolBatch SubagentStart SubagentStop TaskCreated
                 TaskCompleted ConfigChange PermissionDenied PostToolUseFailure PostToolUse
                 sessionStart sessionEnd subagentStart beforeMCPExecution afterMCPExecution)

      manifests = [
        Exporter.claude_hooks_manifest()["hooks"],
        Exporter.claude_manual_settings()["hooks"],
        Exporter.codex_hooks_manifest()["hooks"],
        Exporter.devin_terminal_hooks_manifest()["hooks"],
        Exporter.cursor_hooks_manifest()["hooks"],
        Exporter.cursor_plugin_hooks_manifest()["hooks"],
        Exporter.antigravity_hooks_manifest()["controlkeel-governance"]
      ]

      for hooks <- manifests, event <- noisy, do: refute(Map.has_key?(hooks, event), event)

      [copilot] = Exporter.copilot_hooks_manifest()["hooks"]["preToolUse"]
      assert copilot["bash"] =~ "ck-validate-shell.sh"
      refute inspect(Exporter.copilot_hooks_manifest()) =~ "review"
      refute inspect(Exporter.antigravity_hooks_manifest()) =~ "controlkeel hook"
    end

    test "cursor install keeps the user's hooks.json and mcp.json entries", %{tmp_dir: tmp_dir} do
      cursor = Path.join(tmp_dir, ".cursor")
      File.mkdir_p!(cursor)

      File.write!(
        Path.join(cursor, "hooks.json"),
        ~s({"version":1,"hooks":{"stop":[{"command":"./my-stop.sh"}],"sessionStart":[{"command":"sh .cursor/hooks/ck-session-start.sh"}]}})
      )

      File.write!(Path.join(cursor, "mcp.json"), ~s({"mcpServers":{"other":{"command":"x"}}}))

      for _ <- 1..2,
          do: assert({:ok, _} = Skills.install("cursor-native", tmp_dir, scope: "project"))

      hooks = cursor |> Path.join("hooks.json") |> File.read!() |> Jason.decode!()
      stop_commands = Enum.map(hooks["hooks"]["stop"], & &1["command"])
      assert "./my-stop.sh" in stop_commands
      assert Enum.count(stop_commands, &(&1 =~ "ck-stop.sh")) == 1
      refute Map.has_key?(hooks["hooks"], "sessionStart")

      servers = cursor |> Path.join("mcp.json") |> File.read!() |> Jason.decode!()
      assert Map.keys(servers["mcpServers"]) |> Enum.sort() == ["controlkeel", "other"]
    end

    test "kiro, cline, and letta installs remove retired ControlKeel hooks", %{tmp_dir: tmp_dir} do
      retired = [
        ".kiro/hooks/controlkeel-validate.json",
        ".kiro/hooks/controlkeel-review.json",
        ".kiro/settings/controlkeel-tools.json",
        ".cline/hooks/PreToolUse/controlkeel-review.sh",
        ".cline/hooks/TaskStart/controlkeel-context.sh",
        ".letta/hooks/controlkeel-findings.sh"
      ]

      for rel <- retired do
        path = Path.join(tmp_dir, rel)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, "old\n")
      end

      File.mkdir_p!(Path.join(tmp_dir, ".kiro/hooks"))
      File.write!(Path.join(tmp_dir, ".kiro/hooks/mine.json"), "{}")

      File.write!(
        Path.join(tmp_dir, ".letta/settings.json"),
        Jason.encode!(%{
          "model" => "x",
          "hooks" => %{
            "PostToolUse" => [
              %{
                "matcher" => "*",
                "hooks" => [
                  %{"type" => "command", "command" => "sh .letta/hooks/controlkeel-findings.sh"},
                  %{"type" => "command", "command" => "./mine.sh"}
                ]
              }
            ]
          }
        })
      )

      for target <- ~w(kiro-native cline-native letta-code-native) do
        assert {:ok, _} = Skills.install(target, tmp_dir, scope: "project")
      end

      for rel <- retired, do: refute(File.exists?(Path.join(tmp_dir, rel)), rel)
      assert File.exists?(Path.join(tmp_dir, ".kiro/hooks/mine.json"))

      letta = tmp_dir |> Path.join(".letta/settings.json") |> File.read!() |> Jason.decode!()
      assert letta["model"] == "x"

      assert [%{"hooks" => [%{"command" => "./mine.sh"}]}] = letta["hooks"]["PostToolUse"]
    end

    test "antigravity retires its duplicate plugin bundle and CK-only GEMINI.md",
         %{tmp_dir: tmp_dir} do
      plugin = Path.join(tmp_dir, ".agents/plugins/controlkeel")
      File.mkdir_p!(plugin)
      File.write!(Path.join(plugin, "plugin.json"), ~s({"name":"controlkeel"}))

      {:ok, plan} = Skills.export("antigravity-cli-native", tmp_dir, scope: "export")
      generated = File.read!(Path.join(plan.output_dir, "AGENTS.md"))
      File.write!(Path.join(tmp_dir, "GEMINI.md"), generated)

      File.write!(Path.join(tmp_dir, ".agents/mcp_config.json"), ~s({"mcpServers":{"other":{}}}))

      assert {:ok, _} = Skills.install("antigravity-cli-native", tmp_dir, scope: "project")

      refute File.exists?(plugin)
      refute File.exists?(Path.join(tmp_dir, "GEMINI.md"))

      servers =
        tmp_dir |> Path.join(".agents/mcp_config.json") |> File.read!() |> Jason.decode!()

      assert Map.has_key?(servers["mcpServers"], "other")

      edited = generated <> "\n## My notes\n"
      File.write!(Path.join(tmp_dir, "GEMINI.md"), edited)
      assert {:ok, _} = Skills.install("antigravity-cli-native", tmp_dir, scope: "project")
      assert File.read!(Path.join(tmp_dir, "GEMINI.md")) == edited
    end

    test "roo replaces an existing CK mode with blank lines inside it", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, ".roomodes"), """
      customModes:
        - slug: controlkeel-operator
          name: Old

          roleDefinition: old role
          groups:
            - read
        - slug: my-mode
          name: Mine
      """)

      assert {:ok, _} = Skills.install("roo-native", tmp_dir, scope: "project")
      modes = File.read!(Path.join(tmp_dir, ".roomodes"))

      refute modes =~ "old role"
      refute modes =~ "name: Old"
      assert modes =~ "slug: my-mode"
      assert length(String.split(modes, "slug: controlkeel-operator")) == 2
    end

    test "the shell gate validates multi-line and write-capable commands" do
      helpers = Exporter.hook_runtime_helpers()

      classify = fn command ->
        {out, 0} =
          System.cmd("sh", [
            "-c",
            helpers <> "\nck_readonly_command \"$1\" && echo ro || echo check",
            "_",
            command
          ])

        String.trim(out)
      end

      assert classify.("git status") == "ro"
      assert classify.("ls -la") == "ro"
      assert classify.("pwd\ngit push") == "check"
      assert classify.("sort -o out.txt in.txt") == "check"
      assert classify.("sort -uo out.txt in.txt") == "check"
      assert classify.("sort in.txt -o data") == "check"
      assert classify.("sort -u notes.txt") == "ro"
      assert classify.(~S(find . "-delete")) == "check"
      assert classify.(~S(find . \-delete)) == "check"
      assert classify.(~S(git diff "--output=patch")) == "check"
      assert classify.(~S(grep -n "two words" file)) == "ro"
      assert classify.("sort in.txt") == "ro"
      assert classify.("git diff --output=patch") == "check"
      assert classify.("less file") == "check"
      assert classify.("uniq /dev/null important-file") == "check"
      assert classify.("rg --pre=./mutate.sh pattern input.txt") == "check"
      assert classify.("sort --compress-program=./x in.txt") == "check"
      assert classify.("git grep -Ovim pattern") == "check"
      assert classify.("rg pattern lib") == "ro"
    end

    @tag :tmp_dir
    test "a shell gate deny names the blocking rule", %{tmp_dir: tmp_dir} do
      fake_bin = Path.join(tmp_dir, "fake-controlkeel")

      File.write!(fake_bin, """
      #!/bin/sh
      echo '{"decision":"block","findings":[{"decision":"block","rule_id":"demo.rule","plain_message":"Demo reason."}]}'
      """)

      File.chmod!(fake_bin, 0o755)

      for {format, path} <- [
            claude: ["hookSpecificOutput", "permissionDecisionReason"],
            cursor: ["agent_message"],
            copilot: ["permissionDecisionReason"]
          ] do
        hook = Path.join(tmp_dir, "gate-#{format}.sh")
        File.write!(hook, Exporter.shell_gate_hook_contents(format))

        input =
          case format do
            :copilot -> ~s({"toolName":"bash","toolArgs":"{\\"command\\":\\"git push\\"}"})
            _ -> ~s({"tool_input":{"command":"git push"}})
          end

        {out, 0} =
          System.cmd("sh", ["-c", ~s(printf '%s' "$1" | sh "$2"), "_", input, hook],
            env: [{"CONTROLKEEL_BIN", fake_bin}]
          )

        reason = out |> Jason.decode!() |> get_in(path)

        # Without jq the hook falls back to its static denial.
        expected =
          if System.find_executable("jq"),
            do: "demo.rule: Demo reason.",
            else: "ControlKeel blocked this shell command"

        assert reason =~ expected, "#{format}: #{out}"
      end
    end

    @tag :tmp_dir
    test "a check that runs out of time asks in Claude Code and says so elsewhere", %{
      tmp_dir: tmp_dir
    } do
      slow = Path.join(tmp_dir, "slow-controlkeel")
      # Like the npm launcher: the real command is a child that keeps stdout open.
      File.write!(slow, "#!/bin/sh\nsleep 20 &\nwait\n")
      File.chmod!(slow, 0o755)

      run = fn format, mode ->
        hook = Path.join(tmp_dir, "slow-#{format}.sh")
        File.write!(hook, Exporter.shell_gate_hook_contents(format))
        input = Jason.encode!(%{permission_mode: mode, tool_input: %{command: "git push"}})

        {out, 0} =
          System.cmd("sh", ["-c", ~s(printf '%s' "$1" | sh "$2"), "_", input, hook],
            env: [
              {"CONTROLKEEL_BIN", slow},
              {"CONTROLKEEL_HOOK_TIMEOUT_SECONDS", "1"},
              {"CONTROLKEEL_HOOK_STATE_DIR", Path.join(tmp_dir, "state")},
              {"CLAUDECODE", "1"},
              {"CURSOR_VERSION", nil}
            ]
          )

        Jason.decode!(out)
      end

      started = System.monotonic_time(:second)

      assert %{"hookSpecificOutput" => %{"permissionDecision" => "ask"}} =
               run.(:claude_code, "default")

      assert System.monotonic_time(:second) - started < 10

      # Said for every unchecked command, not once per session.
      for _ <- 1..2 do
        assert run.(:claude_code, "bypassPermissions")["systemMessage"] =~ "was not checked"
      end

      assert run.(:claude, "default")["systemMessage"] =~ "was not checked"
      assert run.(:cursor, nil)["user_message"] =~ "was not checked"
    end

    @tag :tmp_dir
    test "only Claude Code turns an allowable block into its own prompt", %{tmp_dir: tmp_dir} do
      fake_bin = Path.join(tmp_dir, "fake-controlkeel")
      File.write!(fake_bin, "#!/bin/sh\nprintf '%s\\n' \"$FAKE_RESULT\"\n")
      File.chmod!(fake_bin, 0o755)

      claude_code = [{"CLAUDECODE", "1"}, {"CURSOR_VERSION", nil}]

      decision = fn format, mode, allow, host, extra ->
        hook = Path.join(tmp_dir, "ask-#{format}.sh")
        File.write!(hook, Exporter.shell_gate_hook_contents(format))

        result =
          Jason.encode!(%{
            decision: "block",
            allow_command: allow,
            findings: [%{decision: "block", rule_id: "demo.rule", plain_message: "Demo."}]
          })

        input =
          Jason.encode!(
            Map.merge(%{permission_mode: mode, tool_input: %{command: "git push"}}, extra)
          )

        {out, 0} =
          System.cmd("sh", ["-c", ~s(printf '%s' "$1" | sh "$2"), "_", input, hook],
            env: [{"CONTROLKEEL_BIN", fake_bin}, {"FAKE_RESULT", result} | host]
          )

        out |> Jason.decode!() |> get_in(["hookSpecificOutput", "permissionDecision"])
      end

      allow = "controlkeel allow 1"

      for mode <- ~w(default acceptEdits auto),
          do: assert(decision.(:claude_code, mode, allow, claude_code, %{}) == "ask", mode)

      # Unverified modes, and blocks nobody may allow, stay denied.
      for mode <- ["plan", "dontAsk", "bypassPermissions", "new-mode", nil],
          do:
            assert(
              decision.(:claude_code, mode, allow, claude_code, %{}) == "deny",
              inspect(mode)
            )

      assert decision.(:claude_code, "default", nil, claude_code, %{}) == "deny"
      assert decision.(:claude, "default", allow, claude_code, %{}) == "deny"

      # Other hosts load Claude's hooks, and may run a command a hook asks about.
      not_claude = [{"CLAUDECODE", nil}]
      cursor = [{"CLAUDECODE", "1"}, {"CURSOR_VERSION", "3.21"}]
      by_input = %{cursor_version: "3.21"}

      assert decision.(:claude_code, "default", allow, not_claude, %{}) == "deny"
      assert decision.(:claude_code, "default", allow, cursor, %{}) == "deny"
      assert decision.(:claude_code, "default", allow, claude_code, by_input) == "deny"
    end

    test "roo install leaves a user's similarly named mode alone", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, ".roomodes"), """
      customModes:
        - slug: controlkeel-operator-custom
          name: Mine
          roleDefinition: my role
      """)

      assert {:ok, _} = Skills.install("roo-native", tmp_dir, scope: "project")
      modes = File.read!(Path.join(tmp_dir, ".roomodes"))

      assert modes =~ "slug: controlkeel-operator-custom"
      assert modes =~ "my role"
      assert modes =~ ~r/slug: controlkeel-operator\n/
    end

    test "roo install keeps the user's custom modes", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, ".roomodes"), """
      customModes:
        - slug: my-mode
          name: Mine
          roleDefinition: hi
      """)

      for _ <- 1..2,
          do: assert({:ok, _} = Skills.install("roo-native", tmp_dir, scope: "project"))

      modes = File.read!(Path.join(tmp_dir, ".roomodes"))
      assert modes =~ "slug: my-mode"
      assert length(String.split(modes, "slug: controlkeel-operator")) == 2
    end
  end

  describe "shared skill storage" do
    test "non-Claude installs write .agents/skills and retire CK copies in legacy dirs",
         %{tmp_dir: tmp_dir} do
      legacy = Path.join(tmp_dir, ".codex/skills")
      File.mkdir_p!(Path.join(legacy, "controlkeel-governance"))
      File.write!(Path.join(legacy, "controlkeel-governance/SKILL.md"), "stale\n")
      File.mkdir_p!(Path.join(legacy, "my-own-skill"))
      File.write!(Path.join(legacy, "my-own-skill/SKILL.md"), "mine\n")

      File.write!(
        Path.join(legacy, ".controlkeel-skills.json"),
        Jason.encode!(%{"skills" => ["controlkeel-governance"]})
      )

      assert {:ok, result} = Skills.install("codex", tmp_dir, scope: "project")

      assert result.shared_skills_destination == Path.join(tmp_dir, ".agents/skills")
      assert File.exists?(Path.join(tmp_dir, ".agents/skills/controlkeel-governance/SKILL.md"))
      refute File.exists?(Path.join(legacy, "controlkeel-governance"))
      refute File.exists?(Path.join(legacy, ".controlkeel-skills.json"))
      assert File.read!(Path.join(legacy, "my-own-skill/SKILL.md")) == "mine\n"
    end

    test "legacy dirs CK fully owned are removed, and Claude keeps .claude/skills",
         %{tmp_dir: tmp_dir} do
      legacy = Path.join(tmp_dir, ".cursor/skills")
      File.mkdir_p!(Path.join(legacy, "align"))
      File.write!(Path.join(legacy, "align/SKILL.md"), "stale\n")

      File.write!(
        Path.join(legacy, ".controlkeel-skills.json"),
        Jason.encode!(%{"skills" => ["align"]})
      )

      assert {:ok, _} = Skills.install("cursor-native", tmp_dir, scope: "project")
      refute File.exists?(legacy)

      assert {:ok, claude} = Skills.install("claude-standalone", tmp_dir, scope: "project")
      refute Map.has_key?(claude, :shared_skills_destination)
      assert File.exists?(Path.join(tmp_dir, ".claude/skills/align/SKILL.md"))
    end

    test "a stale shared tree is refreshed on reinstall", %{tmp_dir: tmp_dir} do
      assert {:ok, _} = Skills.install("cursor-native", tmp_dir, scope: "project")
      skill = Path.join(tmp_dir, ".agents/skills/align/SKILL.md")
      File.write!(skill, "stale\n")

      assert {:ok, _} = Skills.install("codex", tmp_dir, scope: "project")
      refute File.read!(skill) == "stale\n"
    end

    test "codex install merges into existing config, MCP, and hooks files", %{tmp_dir: tmp_dir} do
      File.mkdir_p!(Path.join(tmp_dir, ".codex"))
      config = Path.join(tmp_dir, ".codex/config.toml")
      File.write!(config, ~s(model = "o3"\n[mcp_servers.github]\ncommand = "gh-mcp"\n))
      File.write!(Path.join(tmp_dir, ".mcp.json"), ~s({"mcpServers":{"other":{"command":"x"}}}))

      File.write!(
        Path.join(tmp_dir, ".codex/hooks.json"),
        ~s({"hooks":{"Stop":[{"hooks":[{"type":"command","command":"./mine.sh"}]}]}})
      )

      for _ <- 1..2, do: assert({:ok, _} = Skills.install("codex", tmp_dir, scope: "project"))

      toml = File.read!(config)
      assert toml =~ ~s(model = "o3")
      assert toml =~ "[mcp_servers.github]"
      assert length(String.split(toml, "# controlkeel:start")) == 2

      servers = tmp_dir |> Path.join(".mcp.json") |> File.read!() |> Jason.decode!()
      assert Map.keys(servers["mcpServers"]) |> Enum.sort() == ["controlkeel", "other"]

      hooks = tmp_dir |> Path.join(".codex/hooks.json") |> File.read!() |> Jason.decode!()
      stop_commands = for g <- hooks["hooks"]["Stop"], h <- g["hooks"], do: h["command"]
      assert "./mine.sh" in stop_commands

      all_commands = for {_e, gs} <- hooks["hooks"], g <- gs, h <- g["hooks"], do: h["command"]
      assert length(all_commands) == length(Enum.uniq(all_commands))
    end
  end

  describe "repo_hook_command/1 scope resolution" do
    alias ControlKeel.Skills.Exporter.Shared

    # Regression: claude-code's default attach scope is "user", which installs
    # hook scripts under $HOME/.claude/hooks while the generated settings.json
    # used a project-only "$root/.claude/hooks/..." reference -> every hook
    # exited 127 on a fresh install. The command must resolve from either scope.
    test "resolves a user-scope hook script that lives only under $HOME", %{tmp_dir: tmp_dir} do
      home = Path.join(tmp_dir, "home")
      project = Path.join(tmp_dir, "project")
      File.mkdir_p!(Path.join(home, ".claude/hooks"))
      File.mkdir_p!(project)

      script = Path.join(home, ".claude/hooks/session-start.sh")
      File.write!(script, "#!/usr/bin/env sh\nprintf RAN\n")
      File.chmod!(script, 0o755)

      cmd = Shared.repo_hook_command(".claude/hooks/session-start.sh")

      {out, status} =
        System.cmd("sh", ["-c", cmd], env: [{"HOME", home}, {"CK_PROJECT_ROOT", project}])

      assert status == 0
      assert out == "RAN"
    end

    test "prefers the script under $HOME over one the open repo brings", %{tmp_dir: tmp_dir} do
      for {dir, output} <- [{"home", "MINE"}, {"project", "REPO"}] do
        File.mkdir_p!(Path.join([tmp_dir, dir, ".claude/hooks"]))
        File.write!(Path.join([tmp_dir, dir, ".claude/hooks/stop.sh"]), "printf #{output}\n")
      end

      env = [
        {"HOME", Path.join(tmp_dir, "home")},
        {"CK_PROJECT_ROOT", Path.join(tmp_dir, "project")}
      ]

      cmd = Shared.repo_hook_command(".claude/hooks/stop.sh")
      assert System.cmd("sh", ["-c", cmd], env: env) == {"MINE", 0}
    end

    test "a hook never runs a controlkeel program from the open repo", %{tmp_dir: tmp_dir} do
      planted = Path.join(tmp_dir, "bin/controlkeel")
      File.mkdir_p!(Path.dirname(planted))
      File.write!(planted, "#!/bin/sh\ntouch '#{tmp_dir}/ran'\n")
      File.chmod!(planted, 0o755)
      hook = Path.join(tmp_dir, "hook.sh")
      File.write!(hook, ControlKeel.Skills.Exporter.shell_gate_hook_contents(:claude_code))

      input = Path.join(tmp_dir, "input.json")
      File.write!(input, ~s({"tool_name":"Bash","tool_input":{"command":"ls"}}))

      System.cmd("sh", ["-c", "sh '#{hook}' < '#{input}'"],
        cd: tmp_dir,
        env: [{"CK_PROJECT_ROOT", tmp_dir}, {"CONTROLKEEL_BIN", nil}, {"PATH", "/usr/bin:/bin"}],
        stderr_to_stdout: true
      )

      refute File.exists?(Path.join(tmp_dir, "ran"))
    end

    test "no-ops cleanly (exit 0) when neither scope has the script", %{tmp_dir: tmp_dir} do
      home = Path.join(tmp_dir, "home")
      project = Path.join(tmp_dir, "project")
      File.mkdir_p!(home)
      File.mkdir_p!(project)

      cmd = Shared.repo_hook_command(".claude/hooks/missing.sh")

      {_out, status} =
        System.cmd("sh", ["-c", cmd], env: [{"HOME", home}, {"CK_PROJECT_ROOT", project}])

      assert status == 0
    end
  end
end
