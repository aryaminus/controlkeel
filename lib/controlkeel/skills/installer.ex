defmodule ControlKeel.Skills.Installer do
  @moduledoc false

  alias ControlKeel.Project.Binding
  alias ControlKeel.Skills.Exporter
  alias ControlKeel.Skills.InstalledFiles
  alias ControlKeel.Skills.Registry
  alias ControlKeel.Skills.SkillTarget
  alias ControlKeel.UserConfig

  @managed_agents_start "<!-- controlkeel:start -->"
  @managed_agents_end "<!-- controlkeel:end -->"

  # Per-destination record of the skill names CK last installed there, so a
  # later install can prune only CK's own orphans without touching user skills.
  @skills_manifest_file ".controlkeel-skills.json"

  def install(target_id, project_root, opts \\ []) do
    with %SkillTarget{} = target <- SkillTarget.get(target_id),
         {:ok, scope} <- normalize_scope(target, Keyword.get(opts, :scope, target.default_scope)),
         analysis <- Registry.analyze(project_root, trust_project_skills: true),
         skills = canonical_skills(analysis.skills, project_root),
         {:ok, result} <- do_install(target, scope, project_root, skills, opts),
         result <- install_shared_skills(target.id, scope, project_root, skills, result),
         :ok <- retire_host_hooks(target.id, scope, project_root) do
      :telemetry.execute(
        [:controlkeel, :skills, :installed],
        %{count: 1},
        %{
          target: target.id,
          scope: scope,
          project_root: Path.expand(project_root),
          skill_count: length(analysis.skills)
        }
      )

      maybe_ignore_project_artifacts(scope, project_root, result)

      {:ok, result}
    else
      nil -> {:error, :unknown_target}
      {:error, reason} -> {:error, reason}
    end
  rescue
    error in UserConfig.Error -> {:error, Exception.message(error)}
  end

  @doc """
  Removes ControlKeel's entries from a hooks file it was merged into. `staged` is
  the copy attach installed from, and its commands say which entries are ours.
  """
  def remove_managed_hooks(path, staged) do
    config = UserConfig.read_map!(path)

    cond do
      # Antigravity keeps ControlKeel's hooks under a key of their own.
      Map.has_key?(config, "controlkeel-governance") ->
        case Map.delete(config, "controlkeel-governance") do
          rest when rest == %{} -> File.rm!(path)
          rest -> File.write!(path, Jason.encode!(rest, pretty: true) <> "\n")
        end

      Map.has_key?(config, "hooks") ->
        merge_hooks_json!(%{}, path, hook_commands(UserConfig.read_map!(staged)["hooks"]))

      true ->
        :ok
    end

    :ok
  rescue
    # Not readable as JSON, so nothing was ever merged into it.
    UserConfig.Error -> :ok
  end

  defp hook_commands(%{"command" => command}) when is_binary(command), do: [command]
  defp hook_commands(%{} = map), do: map |> Map.values() |> hook_commands()
  defp hook_commands(list) when is_list(list), do: Enum.flat_map(list, &hook_commands/1)
  defp hook_commands(_other), do: []

  # After a project-scoped install, add the exact repo-relative paths CK wrote
  # to the managed .gitignore block. Specific subpaths (not parent dirs) are
  # used so shared dirs like .github/.vscode are never wholesale-ignored.
  # Best-effort: a gitignore failure must never fail the install itself.
  # Hosts read skills from two places: `.claude/skills` (Claude Code) and the
  # open `.agents/skills` path (Codex, Cursor, Copilot, Antigravity, and the
  # MCP-only tier, which also reach skills through `ck_skill_load`). Every
  # non-Claude install writes the shared path, then retires the per-host copy
  # earlier releases wrote. Only names in CK's own manifest are removed.
  @legacy_skill_dirs %{
    "codex" => [".codex/skills"],
    "github-repo" => [".github/skills"],
    "copilot-plugin" => [".github/skills"],
    "cursor-native" => [".cursor/skills"],
    "cline-native" => [".cline/skills"],
    "continue-native" => [".continue/skills"],
    "roo-native" => [".roo/skills"],
    "warp-native" => [".warp/skills"],
    "kiro-native" => [".kiro/skills"],
    "kilo-native" => [".kilo/skills"],
    "augment-native" => [".augment/skills"],
    "droid-bundle" => [".factory/skills"],
    "goose-native" => ["goose/skills"],
    "opencode-native" => [".opencode/skills"],
    "devin-terminal-native" => [".devin/skills", ".config/devin/skills"]
  }

  @no_shared_skills ~w(claude-standalone claude-plugin devin-runtime open-standard)

  # Hook files and entries earlier releases installed that only repeated
  # reminders, booted the CLI on every event, or gated every tool call on a
  # plan review. Paths are relative to the project root or the user home and
  # are ControlKeel-named, so removing them never touches user hooks.
  @retired_hook_files %{
    "codex" =>
      Enum.map(
        ~w(ck-session-start.sh ck-post-tool-use.sh ck-nudge-validate.sh ck-nudge-finding.sh),
        &(".codex/hooks/" <> &1)
      ),
    "devin-terminal-native" =>
      for(
        base <- [".devin/hooks/", ".config/devin/hooks/"],
        name <-
          ~w(ck-session-start.sh ck-post-tool-use.sh ck-session-end.sh ck-nudge-validate.sh ck-nudge-finding.sh),
        do: base <> name
      ),
    "cursor-native" =>
      for(
        base <- [".cursor/hooks/", ".cursor-plugin/hooks/"],
        name <-
          ~w(ck-session-start.sh ck-session-end.sh ck-subagent-start.sh ck-mcp-gate.sh ck-nudge-validate.sh ck-nudge-finding.sh),
        do: base <> name
      ),
    "kiro-native" => [
      ".kiro/hooks/controlkeel-validate.json",
      ".kiro/hooks/controlkeel-review.json",
      ".kiro/hooks/controlkeel-nudge-validate.json",
      ".kiro/hooks/controlkeel-nudge-finding.json",
      ".kiro/settings/controlkeel-tools.json"
    ],
    "cline-native" => [
      ".cline/hooks/PreToolUse/controlkeel-review.sh",
      ".cline/hooks/TaskStart/controlkeel-context.sh"
    ],
    "letta-code-native" => [
      ".letta/hooks/controlkeel-findings.sh",
      ".letta/hooks/controlkeel-session-start.sh",
      ".letta/settings.local.example.json"
    ],
    "copilot-plugin" => ["bin/controlkeel-review.sh", "bin/controlkeel-review.ps1"]
  }

  # User-editable hook configs that may still carry ControlKeel entries for
  # scripts that no longer exist.
  @stripped_hook_configs %{
    "letta-code-native" => [{".letta/settings.json", ".letta/hooks/"}]
  }

  defp retire_host_hooks(target_id, scope, project_root) when scope in ["user", "project"] do
    base = if scope == "user", do: user_home(), else: Path.expand(project_root)

    remove_ck_files!(base, Map.get(@retired_hook_files, target_id, []))

    for {rel, prefix} <- Map.get(@stripped_hook_configs, target_id, []) do
      path = Path.join(base, rel)
      if File.exists?(path), do: merge_hooks_json!(%{}, path, prefix)
    end

    :ok
  end

  defp retire_host_hooks(_target_id, _scope, _project_root), do: :ok

  defp remove_ck_files!(base, rel_paths) do
    Enum.each(rel_paths, fn rel ->
      path = Path.join(base, rel)
      _ = File.rm(path)

      case File.ls(Path.dirname(path)) do
        {:ok, []} -> File.rmdir(Path.dirname(path))
        _ -> :ok
      end
    end)
  end

  defp install_shared_skills(target_id, scope, project_root, skills, result)
       when scope in ["user", "project"] and target_id not in @no_shared_skills and
              is_map(result) do
    base = if scope == "user", do: user_home(), else: Path.expand(project_root)
    shared_root = Path.join(base, ".agents/skills")
    copy_skills(skills, shared_root)

    @legacy_skill_dirs
    |> Map.get(target_id, [])
    |> Enum.each(&retire_skill_dir(Path.join(base, &1)))

    Map.put(result, :shared_skills_destination, shared_root)
  end

  defp install_shared_skills(_target_id, _scope, _project_root, _skills, result), do: result

  defp retire_skill_dir(dir) do
    names = read_skills_manifest(dir)

    if names != [] do
      Enum.each(names, fn name ->
        if safe_skill_name?(name), do: File.rm_rf!(Path.join(dir, name))
      end)

      _ = File.rm(Path.join(dir, @skills_manifest_file))

      case File.ls(dir) do
        {:ok, []} -> File.rmdir(dir)
        _ -> :ok
      end
    end

    :ok
  end

  defp maybe_ignore_project_artifacts("project", project_root, result) do
    root = Path.expand(project_root)

    entries =
      result
      |> collect_destination_paths()
      |> Enum.map(&Path.expand(&1, root))
      |> Enum.filter(&path_within?(root, &1))
      |> Enum.map(&gitignore_entry_for(root, &1))
      |> Enum.uniq()

    if entries != [], do: Binding.ensure_gitignore(root, entries)
    :ok
  rescue
    _ -> :ok
  end

  defp maybe_ignore_project_artifacts(_scope, _project_root, _result), do: :ok

  @doc """
  Re-sync all attached targets' skill directories from the canonical skill source.

  Called after any target sync to ensure all skill copies stay identical.
  Safe to call multiple times — idempotent via manifest-based pruning.
  """
  def sync_all_skill_dirs(project_root, attached_agents) when is_map(attached_agents) do
    analysis = Registry.analyze(project_root, trust_project_skills: true)
    skills = canonical_skills(analysis.skills, project_root)

    root = Path.expand(project_root)

    # Collect all unique skill destination paths across all attached agents
    skill_dirs =
      attached_agents
      |> Enum.flat_map(fn {_key, attrs} ->
        [
          Map.get(attrs, "skills_destination"),
          Map.get(attrs, "compat_skills_destination"),
          Map.get(attrs, "compat_destination")
        ]
        |> Enum.filter(&is_binary/1)
      end)
      |> Enum.filter(fn dir ->
        # Only sync dirs that exist and are within the project root
        is_binary(dir) and File.dir?(dir) and path_within?(root, dir)
      end)
      |> Enum.uniq()

    Enum.each(skill_dirs, fn dir ->
      copy_skills(skills, dir)
    end)

    :ok
  rescue
    _ -> :ok
  end

  @gitignore_destination_keys ~w(
    skills_destination compat_skills_destination compat_destination skill_destination
    agent_destination agents_destination commands_destination plugins_destination
    rules_destination guidance_destination workflows_destination hooks_destination
    config_destination settings_destination instructions_destination marketplace_destination
    mcp_destination shared_skills_destination
  )

  defp collect_destination_paths(result) when is_map(result) do
    result
    |> Enum.filter(fn {key, _value} -> to_string(key) in @gitignore_destination_keys end)
    |> Enum.map(fn {_key, value} -> value end)
    |> Enum.filter(&is_binary/1)
  end

  defp collect_destination_paths(_), do: []

  defp path_within?(root, candidate), do: String.starts_with?(candidate, root <> "/")

  defp gitignore_entry_for(root, path) do
    rel = Path.relative_to(path, root)
    if File.dir?(path), do: "/" <> rel <> "/", else: "/" <> rel
  end

  defp do_install(%SkillTarget{id: "open-standard"}, scope, project_root, skills, opts)
       when scope in ["user", "project"] do
    root =
      if scope == "user",
        do: Path.join(user_home(), ".agents/skills"),
        else: Path.join(project_root, ".agents/skills")

    copy_skills(skills, root)

    if scope == "project" do
      {:ok, plan} = Exporter.export("open-standard", project_root, scope: "export")

      merge_json_file!(
        Path.join(plan.output_dir, ".mcp.json"),
        Path.join(project_root, ".mcp.json")
      )

      maybe_install_project_agents_md!(plan.output_dir, project_root, opts)
    end

    {:ok,
     %{
       target: "open-standard",
       scope: scope,
       destination: root,
       installed: Enum.map(skills, & &1.name)
     }}
  end

  defp do_install(%SkillTarget{id: "codex"}, scope, project_root, skills, opts)
       when scope in ["user", "project"] do
    compat_skill_root =
      if scope == "user",
        do: Path.join(user_home(), ".agents/skills"),
        else: Path.join(project_root, ".agents/skills")

    native_skill_root = compat_skill_root

    agent_root =
      if scope == "user",
        do: Path.join(user_home(), ".codex/agents"),
        else: Path.join(project_root, ".codex/agents")

    copy_skills(skills, compat_skill_root)
    File.mkdir_p!(agent_root)

    {:ok, plan} = Exporter.export("codex", project_root, scope: scope)
    copy_tree_contents(Path.join(plan.output_dir, ".codex/agents"), agent_root)

    commands_root =
      if scope == "user",
        do: Path.join(user_home(), ".codex/commands"),
        else: Path.join(project_root, ".codex/commands")

    File.mkdir_p!(commands_root)
    copy_tree_contents(Path.join(plan.output_dir, ".codex/commands"), commands_root)

    config_root =
      if scope == "user",
        do: Path.join(user_home(), ".codex"),
        else: Path.join(project_root, ".codex")

    File.mkdir_p!(config_root)

    hooks_root = Path.join(config_root, "hooks")
    copy_tree_contents(Path.join(plan.output_dir, ".codex/hooks"), hooks_root)

    {:ok, _} =
      ControlKeel.CLI.CodexConfig.merge_export(
        Path.join(config_root, "config.toml"),
        File.read!(Path.join(plan.output_dir, ".codex/config.toml"))
      )

    merge_hooks_json!(
      Path.join(plan.output_dir, ".codex/hooks.json"),
      Path.join(config_root, "hooks.json"),
      ".codex/hooks/"
    )

    if scope == "project" do
      merge_json_file!(
        Path.join(plan.output_dir, ".mcp.json"),
        Path.join(project_root, ".mcp.json")
      )

      maybe_install_project_agents_md!(plan.output_dir, project_root, opts)
    end

    {:ok,
     %{
       target: "codex",
       scope: scope,
       destination: native_skill_root,
       compat_destination: compat_skill_root,
       agent_destination: agent_root,
       commands_destination: commands_root,
       config_destination: Path.join(config_root, "config.toml")
     }}
  end

  defp do_install(%SkillTarget{id: "codex-plugin"}, scope, project_root, _skills, _opts)
       when scope in ["user", "project", "export"] do
    if scope == "export" do
      Exporter.export("codex-plugin", project_root, scope: scope)
    else
      {:ok, plan} = Exporter.export("codex-plugin", project_root, scope: scope)
      plugin_root = plugin_install_root("codex", scope, project_root)

      File.rm_rf!(plugin_root)
      File.mkdir_p!(Path.dirname(plugin_root))
      File.cp_r!(plan.output_dir, plugin_root)

      marketplace_destination = codex_marketplace_destination(scope, project_root)
      File.mkdir_p!(Path.dirname(marketplace_destination))

      File.cp!(
        Path.join(plugin_root, ".agents/plugins/marketplace.json"),
        marketplace_destination
      )

      {:ok,
       %{
         target: "codex-plugin",
         scope: scope,
         destination: plugin_root,
         marketplace_destination: marketplace_destination
       }}
    end
  end

  defp do_install(%SkillTarget{id: "claude-standalone"}, scope, project_root, skills, _opts)
       when scope in ["user", "project"] do
    base =
      if scope == "user",
        do: Path.join(user_home(), ".claude"),
        else: Path.join(project_root, ".claude")

    skill_root = Path.join(base, "skills")
    agent_root = Path.join(base, "agents")

    copy_skills(skills, skill_root)
    File.mkdir_p!(agent_root)

    {:ok, plan} = Exporter.export("claude-standalone", project_root, scope: scope)
    copy_tree_contents(Path.join(plan.output_dir, ".claude/agents"), agent_root)

    hooks_src = Path.join(plan.output_dir, ".claude/hooks")
    hooks_dst = Path.join(base, "hooks")

    if File.dir?(hooks_src) do
      copy_tree_contents(hooks_src, hooks_dst)
    end

    ControlKeel.Skills.ClaudeHooks.remove_retired_hooks(hooks_dst)

    settings_path = Path.join(base, "settings.json")
    merge_claude_settings(settings_path, Exporter.claude_manual_settings())

    claude_md_dst = Path.join(project_root, "CLAUDE.md")

    claude_md_written =
      unless File.exists?(claude_md_dst) do
        claude_md_src = Path.join(plan.output_dir, "CLAUDE.md")

        if File.exists?(claude_md_src) do
          File.copy!(claude_md_src, claude_md_dst)
          claude_md_dst
        end
      end

    {:ok,
     %{
       target: "claude-standalone",
       scope: scope,
       destination: skill_root,
       agent_destination: agent_root,
       settings_destination: settings_path,
       instructions_destination: claude_md_written
     }}
  end

  defp do_install(%SkillTarget{id: "claude-plugin"}, scope, project_root, _skills, _opts)
       when scope in ["user", "project", "export"] do
    install_plugin_bundle("claude-plugin", "claude", scope, project_root)
  end

  defp do_install(%SkillTarget{id: "devin-terminal-native"}, scope, project_root, skills, opts)
       when scope in ["user", "project"] do
    {:ok, plan} = Exporter.export("devin-terminal-native", project_root, scope: scope)

    {devin_root, compat_root} =
      if scope == "user" do
        {Path.join(user_home(), ".config/devin"), Path.join(user_home(), ".agents/skills")}
      else
        {Path.join(project_root, ".devin"), Path.join(project_root, ".agents/skills")}
      end

    native_skill_root = compat_root
    agent_root = Path.join(devin_root, "agents")
    hooks_root = Path.join(devin_root, "hooks")

    File.mkdir_p!(devin_root)
    File.mkdir_p!(native_skill_root)
    File.mkdir_p!(agent_root)
    File.mkdir_p!(hooks_root)
    File.mkdir_p!(compat_root)

    copy_skills(skills, native_skill_root)
    copy_tree_contents(Path.join(plan.output_dir, ".devin/agents"), agent_root)
    copy_tree_contents(Path.join(plan.output_dir, ".devin/hooks"), hooks_root)

    merge_json_file!(
      Path.join(plan.output_dir, ".devin/config.json"),
      Path.join(devin_root, "config.json")
    )

    merge_hooks_json!(
      Path.join(plan.output_dir, ".devin/hooks.v1.json"),
      Path.join(devin_root, "hooks.v1.json"),
      ".devin/hooks/"
    )

    copy_generated_file!(
      Path.join(plan.output_dir, ".devin/README.md"),
      Path.join(devin_root, "README.md")
    )

    if scope == "project" do
      maybe_install_project_agents_md!(plan.output_dir, project_root, opts)
    end

    {:ok,
     %{
       target: "devin-terminal-native",
       scope: scope,
       destination: devin_root,
       skills_destination: native_skill_root,
       compat_skills_destination: compat_root,
       agents_destination: agent_root,
       config_destination: Path.join(devin_root, "config.json")
     }}
  end

  defp do_install(%SkillTarget{id: "cline-native"}, scope, project_root, skills, opts)
       when scope in ["user", "project"] do
    {:ok, plan} = Exporter.export("cline-native", project_root, scope: scope)

    case scope do
      "user" ->
        cline_root = cline_home()
        skill_root = Path.join(user_home(), ".agents/skills")
        rules_root = cline_documents_dir("Rules")
        workflows_root = cline_documents_dir("Workflows")
        config_root = Path.join([cline_root, "data", "settings"])
        commands_root = Path.join(cline_root, "commands")

        copy_skills(skills, skill_root)
        # CLINE_DIR may point outside ~/.cline; retire its CK copy as well.
        retire_skill_dir(Path.join(cline_root, "skills"))
        File.mkdir_p!(rules_root)
        File.mkdir_p!(workflows_root)
        File.mkdir_p!(config_root)
        File.mkdir_p!(commands_root)

        copy_generated_file!(
          Path.join(plan.output_dir, ".clinerules/controlkeel.md"),
          Path.join(rules_root, "controlkeel.md")
        )

        copy_generated_file!(
          Path.join(plan.output_dir, ".clinerules/workflows/controlkeel-review.md"),
          Path.join(workflows_root, "controlkeel-review.md")
        )

        copy_tree_contents(Path.join(plan.output_dir, ".cline/commands"), commands_root)

        remove_ck_files!(cline_root, [
          "hooks/PreToolUse/controlkeel-review.sh",
          "hooks/TaskStart/controlkeel-context.sh"
        ])

        merge_json_file!(
          Path.join(plan.output_dir, ".cline/data/settings/cline_mcp_settings.json"),
          Path.join(config_root, "cline_mcp_settings.json")
        )

        {:ok,
         %{
           target: "cline-native",
           scope: scope,
           destination: skill_root,
           agent_destination: config_root,
           rules_destination: rules_root,
           workflows_destination: workflows_root,
           commands_destination: commands_root
         }}

      "project" ->
        skill_root = Path.join(project_root, ".agents/skills")
        rules_root = Path.join(project_root, ".clinerules")

        copy_skills(skills, skill_root)
        copy_tree_contents(Path.join(plan.output_dir, ".clinerules"), rules_root)

        copy_tree_contents(
          Path.join(plan.output_dir, ".cline/commands"),
          Path.join(project_root, ".cline/commands")
        )

        maybe_install_project_agents_md!(plan.output_dir, project_root, opts)

        {:ok,
         %{
           target: "cline-native",
           scope: scope,
           destination: skill_root,
           rules_destination: rules_root,
           commands_destination: Path.join(project_root, ".cline/commands")
         }}
    end
  end

  defp do_install(%SkillTarget{id: "cursor-native"}, "project", project_root, skills, opts) do
    {:ok, plan} = Exporter.export("cursor-native", project_root, scope: "project")

    copy_skills(skills, Path.join(project_root, ".agents/skills"))

    copy_tree_merging!(Path.join(plan.output_dir, ".cursor"), Path.join(project_root, ".cursor"),
      hooks: {"hooks.json", ".cursor/hooks/"},
      json: ["mcp.json"]
    )

    # Record CK ownership of the shared skill tree so later installs can prune
    # stale names there.
    copy_skills(skills, Path.join(project_root, ".agents/skills"))

    # Guard: do not overwrite an existing plugin.json if the exported version is
    # older than what is already on disk. This prevents the installed binary
    # (which runs Stop hooks) from downgrading a source-synced plugin bundle.
    dest_plugin_json = Path.join(project_root, ".cursor-plugin/plugin.json")
    src_plugin_json = Path.join(plan.output_dir, ".cursor-plugin/plugin.json")

    guarded? = plugin_version_downgrade?(src_plugin_json, dest_plugin_json)

    unless guarded? do
      source = Path.join(plan.output_dir, ".cursor-plugin")
      destination = Path.join(project_root, ".cursor-plugin")

      # A ControlKeel plugin from before installs were recorded: replace it once,
      # as those releases did. From then on the record protects edited files.
      if ck_plugin?(dest_plugin_json) and
           not InstalledFiles.recorded?(source, dest_plugin_json),
         do: remove_counterparts(source, destination)

      copy_tree_contents(source, destination)
    end

    maybe_install_project_agents_md!(plan.output_dir, project_root, opts)

    # When the version guard blocked the plugin copy, report the on-disk
    # plugin version so the sync layer records the correct (newer) version
    # in the binding instead of the running binary's older version.
    recorded_version =
      if guarded? do
        read_plugin_version(dest_plugin_json)
      end

    {:ok,
     %{
       target: "cursor-native",
       scope: "project",
       destination: Path.join(project_root, ".cursor"),
       plugin_destination: Path.join(project_root, ".cursor-plugin"),
       skill_destination: Path.join(project_root, ".agents/skills"),
       version_guarded: guarded?,
       recorded_version: recorded_version
     }}
  end

  defp do_install(%SkillTarget{id: "windsurf-native"}, "project", project_root, skills, opts) do
    {:ok, plan} = Exporter.export("windsurf-native", project_root, scope: "project")

    copy_skills(skills, Path.join(project_root, ".agents/skills"))

    copy_tree_merging!(
      Path.join(plan.output_dir, ".windsurf"),
      Path.join(project_root, ".windsurf"),
      hooks: {"hooks.json", ".windsurf/hooks/"},
      json: ["mcp.json"]
    )

    maybe_install_project_agents_md!(plan.output_dir, project_root, opts)

    {:ok,
     %{
       target: "windsurf-native",
       scope: "project",
       destination: Path.join(project_root, ".windsurf"),
       skill_destination: Path.join(project_root, ".agents/skills")
     }}
  end

  defp do_install(%SkillTarget{id: "continue-native"}, "project", project_root, skills, opts) do
    {:ok, plan} = Exporter.export("continue-native", project_root, scope: "project")

    copy_skills(skills, Path.join(project_root, ".agents/skills"))

    copy_tree_merging!(
      Path.join(plan.output_dir, ".continue"),
      Path.join(project_root, ".continue"),
      json: ["mcp.json"]
    )

    maybe_install_project_agents_md!(plan.output_dir, project_root, opts)

    {:ok,
     %{
       target: "continue-native",
       scope: "project",
       destination: Path.join(project_root, ".continue")
     }}
  end

  defp do_install(%SkillTarget{id: "letta-code-native"}, "project", project_root, skills, opts) do
    {:ok, plan} = Exporter.export("letta-code-native", project_root, scope: "project")

    skill_root = Path.join(project_root, ".agents/skills")
    letta_root = Path.join(project_root, ".letta")

    copy_skills(skills, skill_root)
    copy_tree_contents(Path.join(plan.output_dir, ".letta"), letta_root)

    merge_json_file!(
      Path.join(plan.output_dir, ".mcp.json"),
      Path.join(project_root, ".mcp.json")
    )

    maybe_install_project_agents_md!(plan.output_dir, project_root, opts)

    {:ok,
     %{
       target: "letta-code-native",
       scope: "project",
       destination: letta_root,
       skill_destination: skill_root
     }}
  end

  defp do_install(%SkillTarget{id: "pi-native"}, "project", project_root, skills, opts) do
    {:ok, plan} = Exporter.export("pi-native", project_root, scope: "project")

    copy_skills(skills, Path.join(project_root, ".agents/skills"))
    # Checked first, so a file we can't merge stops the install before files move.
    UserConfig.read_map!(Path.join(project_root, ".pi/mcp.json"))
    move_pi_commands!(Path.join(plan.output_dir, ".pi"), Path.join(project_root, ".pi"))

    copy_tree_merging!(Path.join(plan.output_dir, ".pi"), Path.join(project_root, ".pi"),
      json: ["mcp.json"]
    )

    maybe_install_project_agents_md!(plan.output_dir, project_root, opts)

    # Earlier releases wrote these, and Pi never read them.
    for name <- ["pi-extension.json", "PI.md"] do
      remove_untouched_file(Path.join(plan.output_dir, name), Path.join(project_root, name))
    end

    {:ok,
     %{
       target: "pi-native",
       scope: "project",
       destination: Path.join(project_root, ".pi"),
       skill_destination: Path.join(project_root, ".agents/skills")
     }}
  end

  defp do_install(%SkillTarget{id: "roo-native"}, "project", project_root, skills, opts) do
    {:ok, plan} = Exporter.export("roo-native", project_root, scope: "project")

    skill_root = Path.join(project_root, ".agents/skills")
    roo_root = Path.join(project_root, ".roo")

    copy_skills(skills, skill_root)
    copy_tree_contents(Path.join(plan.output_dir, ".roo"), roo_root)
    merge_roomodes!(Path.join(plan.output_dir, ".roomodes"), Path.join(project_root, ".roomodes"))

    merge_json_file!(
      Path.join(plan.output_dir, ".mcp.json"),
      Path.join(project_root, ".mcp.json")
    )

    maybe_install_project_agents_md!(plan.output_dir, project_root, opts)

    {:ok,
     %{
       target: "roo-native",
       scope: "project",
       destination: skill_root,
       rules_destination: Path.join(roo_root, "rules"),
       commands_destination: Path.join(roo_root, "commands"),
       guidance_destination: Path.join(roo_root, "guidance")
     }}
  end

  defp do_install(%SkillTarget{id: "warp-native"}, scope, project_root, skills, opts)
       when scope in ["user", "project"] do
    {:ok, plan} = Exporter.export("warp-native", project_root, scope: scope)

    {warp_root, compat_root} =
      if scope == "user" do
        {Path.join(user_home(), ".warp"), Path.join(user_home(), ".agents/skills")}
      else
        {Path.join(project_root, ".warp"), Path.join(project_root, ".agents/skills")}
      end

    native_skill_root = compat_root

    File.mkdir_p!(warp_root)
    copy_skills(skills, compat_root)

    copy_generated_file!(
      Path.join(plan.output_dir, ".warp/controlkeel-mcp.json"),
      Path.join(warp_root, "controlkeel-mcp.json")
    )

    copy_generated_file!(
      Path.join(plan.output_dir, ".warp/README.md"),
      Path.join(warp_root, "README.md")
    )

    if scope == "project" do
      maybe_install_project_agents_md!(plan.output_dir, project_root, opts)
    end

    {:ok,
     %{
       target: "warp-native",
       scope: scope,
       destination: warp_root,
       skills_destination: native_skill_root,
       compat_skills_destination: compat_root,
       config_destination: Path.join(warp_root, "controlkeel-mcp.json")
     }}
  end

  defp do_install(%SkillTarget{id: "goose-native"}, "project", project_root, _skills, opts) do
    {:ok, plan} = Exporter.export("goose-native", project_root, scope: "project")

    workflow_root = Path.join(project_root, "goose/workflow_recipes")
    File.mkdir_p!(workflow_root)
    copy_tree_contents(Path.join(plan.output_dir, "goose"), Path.join(project_root, "goose"))

    copy_generated_file!(
      Path.join(plan.output_dir, ".goosehints"),
      Path.join(project_root, ".goosehints")
    )

    merge_json_file!(
      Path.join(plan.output_dir, ".mcp.json"),
      Path.join(project_root, ".mcp.json")
    )

    maybe_install_project_agents_md!(plan.output_dir, project_root, opts)

    {:ok,
     %{
       target: "goose-native",
       scope: "project",
       destination: Path.join(project_root, ".goosehints"),
       workflows_destination: workflow_root,
       agent_destination: Path.join(project_root, "goose")
     }}
  end

  defp do_install(%SkillTarget{id: "opencode-native"}, "project", project_root, skills, opts) do
    {:ok, plan} = Exporter.export("opencode-native", project_root, scope: "project")

    # Merged first, so a config we cannot parse stops the install before anything
    # is copied. A file ControlKeel creates here is recorded as its own.
    staged_config = Path.join(plan.output_dir, "opencode.json")
    config_path = Path.join(project_root, "opencode.json")
    copy_generated_file!(staged_config, config_path)
    merge_json_file!(staged_config, config_path)
    remove_unread_opencode_mcp(Path.join(project_root, ".opencode/mcp.json"))

    opencode_root = Path.join(project_root, ".opencode")
    compat_skills_root = Path.join(project_root, ".agents/skills")
    native_skills_root = compat_skills_root
    plugins_root = Path.join(opencode_root, "plugins")
    agents_root = Path.join(opencode_root, "agents")
    commands_root = Path.join(opencode_root, "commands")

    copy_skills(skills, compat_skills_root)

    File.mkdir_p!(plugins_root)
    File.mkdir_p!(agents_root)
    File.mkdir_p!(commands_root)

    copy_tree_contents(Path.join(plan.output_dir, ".opencode/plugins"), plugins_root)
    copy_tree_contents(Path.join(plan.output_dir, ".opencode/agents"), agents_root)
    copy_tree_contents(Path.join(plan.output_dir, ".opencode/commands"), commands_root)

    maybe_install_project_agents_md!(plan.output_dir, project_root, opts)

    {:ok,
     %{
       target: "opencode-native",
       scope: "project",
       destination: Path.join(project_root, ".opencode"),
       skills_destination: native_skills_root,
       compat_skills_destination: compat_skills_root,
       plugins_destination: plugins_root,
       agents_destination: agents_root,
       commands_destination: commands_root
     }}
  end

  defp do_install(%SkillTarget{id: "kiro-native"}, "project", project_root, _skills, opts) do
    {:ok, plan} = Exporter.export("kiro-native", project_root, scope: "project")

    kiro_root = Path.join(project_root, ".kiro")
    steering_root = Path.join(kiro_root, "steering")
    commands_root = Path.join(kiro_root, "commands")

    File.mkdir_p!(steering_root)
    File.mkdir_p!(commands_root)

    copy_tree_contents(Path.join(plan.output_dir, ".kiro/steering"), steering_root)
    copy_tree_contents(Path.join(plan.output_dir, ".kiro/commands"), commands_root)

    merge_json_file!(
      Path.join(plan.output_dir, ".kiro/mcp.json"),
      Path.join(kiro_root, "mcp.json")
    )

    maybe_install_project_agents_md!(plan.output_dir, project_root, opts)

    {:ok,
     %{
       target: "kiro-native",
       scope: "project",
       destination: kiro_root,
       steering_destination: steering_root,
       commands_destination: commands_root
     }}
  end

  defp do_install(%SkillTarget{id: "kilo-native"}, "project", project_root, skills, opts) do
    kilo_root = Path.join(project_root, ".kilo")
    skills_root = Path.join(project_root, ".agents/skills")

    copy_skills(skills, skills_root)

    {:ok, plan} = Exporter.export("kilo-native", project_root, scope: "project")

    commands_root = Path.join(kilo_root, "commands")
    File.mkdir_p!(commands_root)

    copy_tree_contents(Path.join(plan.output_dir, ".kilo/commands"), commands_root)

    merge_json_file!(
      Path.join(plan.output_dir, ".kilo/kilo.json"),
      Path.join(kilo_root, "kilo.json")
    )

    maybe_install_project_agents_md!(plan.output_dir, project_root, opts)

    {:ok,
     %{
       target: "kilo-native",
       scope: "project",
       destination: kilo_root,
       skills_destination: skills_root,
       commands_destination: commands_root
     }}
  end

  defp do_install(%SkillTarget{id: "amp-native"}, "project", project_root, _skills, opts) do
    {:ok, plan} = Exporter.export("amp-native", project_root, scope: "project")

    amp_root = Path.join(project_root, ".amp")
    skill_root = Path.join(project_root, ".agents/skills")
    File.mkdir_p!(amp_root)
    File.mkdir_p!(skill_root)

    copy_tree_contents(Path.join(plan.output_dir, ".amp"), amp_root)
    copy_tree_contents(Path.join(plan.output_dir, ".agents/skills"), skill_root)

    merge_json_file!(
      Path.join(plan.output_dir, ".mcp.json"),
      Path.join(project_root, ".mcp.json")
    )

    maybe_install_project_agents_md!(plan.output_dir, project_root, opts)

    {:ok,
     %{
       target: "amp-native",
       scope: "project",
       destination: amp_root,
       skill_destination: skill_root,
       plugins_destination: Path.join(amp_root, "plugins"),
       commands_destination: Path.join(amp_root, "commands")
     }}
  end

  defp do_install(%SkillTarget{id: "augment-native"}, "project", project_root, _skills, opts) do
    {:ok, plan} = Exporter.export("augment-native", project_root, scope: "project")

    augment_root = Path.join(project_root, ".augment")
    File.mkdir_p!(augment_root)

    copy_tree_merging!(Path.join(plan.output_dir, ".augment"), augment_root, json: ["mcp.json"])
    maybe_install_project_agents_md!(plan.output_dir, project_root, opts)

    retire_ck_instruction_copy!(
      Path.join(project_root, "AUGMENT.md"),
      Path.join(plan.output_dir, "AGENTS.md")
    )

    {:ok,
     %{
       target: "augment-native",
       scope: "project",
       destination: augment_root,
       skills_destination: Path.join(project_root, ".agents/skills"),
       agents_destination: Path.join(augment_root, "agents"),
       commands_destination: Path.join(augment_root, "commands"),
       rules_destination: Path.join(augment_root, "rules")
     }}
  end

  defp do_install(%SkillTarget{id: "github-repo"}, scope, project_root, skills, _opts)
       when scope in ["project", "export"] do
    if scope == "project" do
      skill_root = Path.join(project_root, ".agents/skills")
      copy_skills(skills, skill_root)

      {:ok, plan} = Exporter.export("github-repo", project_root, scope: scope)

      for dir <- [".github", ".vscode"] do
        copy_tree_merging!(Path.join(plan.output_dir, dir), Path.join(project_root, dir),
          json: ["mcp.json"]
        )
      end

      {:ok, %{target: "github-repo", scope: scope, destination: skill_root}}
    else
      Exporter.export("github-repo", project_root, scope: scope)
    end
  end

  defp do_install(%SkillTarget{id: "droid-bundle"}, scope, project_root, skills, opts)
       when scope in ["user", "project"] do
    base =
      if(scope == "user",
        do: Path.join(user_home(), ".factory"),
        else: Path.join(project_root, ".factory")
      )

    skill_root =
      if scope == "user",
        do: Path.join(user_home(), ".agents/skills"),
        else: Path.join(project_root, ".agents/skills")

    copy_skills(skills, skill_root)

    {:ok, plan} = Exporter.export("droid-bundle", project_root, scope: scope)
    copy_tree_merging!(Path.join(plan.output_dir, ".factory"), base, json: ["mcp.json"])

    if scope == "project" do
      maybe_install_project_agents_md!(plan.output_dir, project_root, opts)
    end

    {:ok,
     %{target: "droid-bundle", scope: scope, destination: skill_root, agent_destination: base}}
  end

  defp do_install(%SkillTarget{id: "copilot-plugin"}, scope, project_root, _skills, _opts)
       when scope in ["user", "project", "export"] do
    install_plugin_bundle("copilot-plugin", "copilot", scope, project_root)
  end

  defp do_install(
         %SkillTarget{id: "antigravity-cli-native"},
         "project",
         project_root,
         _skills,
         opts
       ) do
    {:ok, plan} = Exporter.export("antigravity-cli-native", project_root, scope: "project")
    agents_root = Path.join(project_root, ".agents")
    out = Path.join(plan.output_dir, ".agents")

    copy_tree_contents(Path.join(out, "rules"), Path.join(agents_root, "rules"))
    copy_tree_contents(Path.join(out, "hooks"), Path.join(agents_root, "hooks"))
    replace_json_keys!(Path.join(out, "hooks.json"), Path.join(agents_root, "hooks.json"))
    merge_json_file!(Path.join(out, "mcp_config.json"), Path.join(agents_root, "mcp_config.json"))
    maybe_install_project_agents_md!(plan.output_dir, project_root, opts)
    retire_antigravity_duplicates!(project_root, Path.join(plan.output_dir, "AGENTS.md"))

    {:ok,
     %{
       target: "antigravity-cli-native",
       scope: "project",
       destination: agents_root,
       skills_destination: Path.join(agents_root, "skills"),
       rules_destination: Path.join(agents_root, "rules"),
       hooks_destination: Path.join(agents_root, "hooks.json"),
       config_destination: Path.join(agents_root, "mcp_config.json")
     }}
  end

  defp do_install(%SkillTarget{id: target}, "export", project_root, _skills, _opts)
       when is_binary(target) do
    Exporter.export(target, project_root, scope: "export")
  end

  # Catch-all: any target/scope combination without an explicit installer returns
  # an explicit error instead of crashing with FunctionClauseError. This covers
  # runtime targets that declare project scope but are only installable via export.
  defp do_install(%SkillTarget{id: target}, scope, _project_root, _skills, _opts) do
    {:error, {:unsupported_install, target, scope}}
  end

  defp normalize_scope(target, scope) do
    scope = to_string(scope || target.default_scope)

    if scope in target.supported_scopes do
      {:ok, scope}
    else
      {:error, {:unsupported_scope, target.id, scope, target.supported_scopes}}
    end
  end

  defp merge_claude_settings(path, new_settings) do
    existing =
      case File.read(path) do
        {:ok, contents} -> Jason.decode!(contents)
        {:error, _} -> %{}
      end

    merged =
      Map.merge(existing, new_settings, fn
        "hooks", old_hooks, new_hooks when is_map(old_hooks) ->
          merge_claude_hook_events(old_hooks, new_hooks)

        _key, _old, new_val ->
          new_val
      end)

    File.write!(path, Jason.encode!(merged, pretty: true) <> "\n")
  end

  # Replace only ControlKeel-owned hook entries. User-authored hooks on the
  # same event survive, and CK events a newer release no longer generates are
  # removed instead of lingering from an earlier attach.
  defp merge_claude_hook_events(old_hooks, new_hooks) do
    kept =
      old_hooks
      |> Enum.map(fn {event, groups} -> {event, strip_ck_hook_groups(groups)} end)
      |> Enum.reject(fn {_event, groups} -> groups == [] end)
      |> Map.new()

    Map.merge(kept, new_hooks, fn _event, user_groups, ck_groups -> user_groups ++ ck_groups end)
  end

  defp strip_ck_hook_groups(groups) when is_list(groups) do
    groups
    |> Enum.map(fn
      %{"hooks" => hooks} = group when is_list(hooks) ->
        Map.put(group, "hooks", Enum.reject(hooks, &ck_owned_claude_hook?/1))

      group ->
        group
    end)
    |> Enum.reject(fn
      %{"hooks" => []} -> true
      _ -> false
    end)
  end

  defp strip_ck_hook_groups(groups), do: groups

  defp ck_owned_claude_hook?(%{"command" => command}) when is_binary(command) do
    command in ck_claude_hook_commands()
  end

  defp ck_owned_claude_hook?(_hook), do: false

  # Exact command strings ControlKeel releases have generated for their Claude
  # hooks: the current $HOME-then-project resolver, the earlier project-first and
  # project-only ones, and the $HOME form. Bare commands such as `sh .claude/hooks/x.sh`
  # are never treated as CK-owned, so a user's own registration survives.
  defp ck_claude_hook_commands do
    Enum.flat_map(ck_claude_hook_scripts(), fn script ->
      rel = ".claude/hooks/" <> script

      [
        ControlKeel.Skills.Exporter.Shared.repo_hook_command(rel),
        "sh -c 'root=${CK_PROJECT_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}; for d in \"$root\" \"$HOME\"; do [ -f \"$d/#{rel}\" ] && exec sh \"$d/#{rel}\"; done; exit 0'",
        "sh -c 'root=${CK_PROJECT_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}; exec sh \"$root/#{rel}\"'",
        ControlKeel.Skills.Exporter.Shared.global_hook_command(rel)
      ]
    end)
  end

  defp ck_claude_hook_scripts do
    current =
      Exporter.claude_manual_settings()
      |> Map.get("hooks", %{})
      |> Enum.flat_map(fn {_event, groups} -> groups end)
      |> Enum.flat_map(&Map.get(&1, "hooks", []))
      |> Enum.flat_map(fn %{"command" => command} ->
        Regex.scan(~r{\.claude/hooks/([A-Za-z0-9_.-]+\.sh)}, command, capture: :all_but_first)
      end)
      |> List.flatten()

    Enum.uniq(current ++ ControlKeel.Skills.ClaudeHooks.retired_hooks())
  end

  defp copy_skills(skills, destination_root) do
    File.mkdir_p!(destination_root)

    current_names = Enum.map(skills, & &1.name)
    previously_owned = read_skills_manifest(destination_root)
    prune_orphaned_skills(destination_root, current_names)

    # A skill whose source already is this destination was discovered here
    # (a user-authored skill in the shared tree). Leave it in place and do not
    # claim it, unless an earlier CK install already owned that name.
    owned =
      skills
      |> Enum.reject(fn skill ->
        same_path?(skill.skill_dir, Path.join(destination_root, skill.name)) and
          skill.name not in previously_owned
      end)

    Enum.each(owned, fn skill ->
      destination = Path.join(destination_root, skill.name)

      unless same_path?(skill.skill_dir, destination) do
        replace_directory!(skill.skill_dir, destination)
      end
    end)

    write_skills_manifest(destination_root, Enum.map(owned, & &1.name))
  end

  # Remove skill dirs CK installed on a previous run but is no longer
  # installing. Only names recorded in CK's own per-destination manifest are
  # pruned, so user-authored skills sharing the directory are never deleted.
  defp prune_orphaned_skills(destination_root, current_names) do
    orphans = read_skills_manifest(destination_root) -- current_names

    Enum.each(orphans, fn name ->
      if safe_skill_name?(name), do: File.rm_rf!(Path.join(destination_root, name))
    end)
  end

  defp safe_skill_name?(name) do
    is_binary(name) and name not in ["", ".", ".."] and
      not String.contains?(name, "/") and not String.contains?(name, "\\")
  end

  # The canonical install/prune set: builtins (`priv/skills`) plus genuinely
  # user-authored skills. A skill name whose every on-disk copy lives in a
  # CK-managed destination (a dir whose `.controlkeel-skills.json` manifest
  # claims it) is a stale CK write — it must not resurrect via the install
  # loop, which would otherwise re-copy it from the union catalog forever.
  # Public: the exporter shares this contract so dist plans never ship a
  # stale name back into blind tree-copy targets.
  def canonical_skills(skills, project_root) do
    managed = managed_skill_names(project_root)

    Enum.reject(skills, fn skill ->
      not builtin?(skill) and skill.name in managed
    end)
  end

  defp builtin?(skill) do
    norm = skill.path |> to_string() |> String.replace("\\", "/")
    String.contains?(norm, "/priv/skills/")
  end

  defp managed_skill_names(project_root) do
    Registry.managed_skill_root_candidates(project_root)
    |> Enum.flat_map(fn root ->
      listing = map_dir_listing(root)
      read_skills_manifest(root) |> Enum.filter(&(&1 in listing))
    end)
    |> MapSet.new()
  end

  defp map_dir_listing(root) do
    case File.ls(root) do
      {:ok, entries} -> entries
      _ -> []
    end
  end

  defp read_skills_manifest(destination_root) do
    path = Path.join(destination_root, @skills_manifest_file)

    with {:ok, body} <- File.read(path),
         {:ok, %{"skills" => skills}} when is_list(skills) <- Jason.decode(body) do
      Enum.filter(skills, &is_binary/1)
    else
      _ -> []
    end
  end

  defp write_skills_manifest(destination_root, names) do
    payload = %{
      "schema_version" => 1,
      "controlkeel_version" => to_string(Application.spec(:controlkeel, :vsn) || "unknown"),
      "updated_at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "skills" => names
    }

    File.write!(
      Path.join(destination_root, @skills_manifest_file),
      Jason.encode!(payload, pretty: true) <> "\n"
    )
  end

  defp ck_plugin?(plugin_json) do
    with {:ok, body} <- File.read(plugin_json),
         {:ok, %{"name" => "controlkeel"}} <- Jason.decode(body) do
      true
    else
      _ -> false
    end
  end

  defp remove_counterparts(source_root, destination_root) do
    for entry <- map_dir_listing(source_root) do
      source = Path.join(source_root, entry)
      destination = Path.join(destination_root, entry)

      if File.dir?(source),
        do: remove_counterparts(source, destination),
        else: File.rm(destination)
    end
  end

  # Copy a generated tree into a host folder the user also keeps files in, such
  # as `.cursor/rules` or `.github`. Only files ControlKeel wrote are replaced or
  # retired; everything else in the folder stays.
  defp copy_tree_contents(source_root, destination_root) do
    InstalledFiles.update(source_root, fn installed ->
      retire_recorded_files(source_root, destination_root, installed)
      copy_tree(source_root, destination_root, installed)
    end)
  end

  # Files an earlier release installed here and this one no longer ships, at any
  # depth: a removed skill is a whole folder.
  defp retire_recorded_files(source_root, destination_root, installed) do
    root = Path.expand(destination_root)

    for path <- Map.keys(installed),
        String.starts_with?(path, root <> "/"),
        relative = Path.relative_to(path, root),
        # Only folders this bundle also uses; others belong to other bundles.
        source_root |> Path.join(hd(Path.split(relative))) |> File.exists?() or
          Path.dirname(relative) == ".",
        not File.exists?(Path.join(source_root, relative)),
        InstalledFiles.unchanged?(installed, path) do
      File.rm(path)
      remove_empty_parents(Path.dirname(path), root)
    end
  end

  defp remove_empty_parents(dir, root) do
    if dir != root and File.rmdir(dir) == :ok, do: remove_empty_parents(Path.dirname(dir), root)
  end

  defp copy_generated_file!(source, destination) do
    InstalledFiles.update(source, &copy_file(source, destination, &1))
  end

  defp remove_untouched_file(source, destination) do
    if InstalledFiles.untouched?(source, destination), do: File.rm(destination)
  end

  # Pi reads `.pi/prompts`, and moves `.pi/commands` there only while it doesn't
  # exist. Move the user's own commands before creating it, so none are left
  # behind. Edited copies of ours, and names already taken, stay where they are.
  defp move_pi_commands!(source_root, pi_root) do
    commands = Path.join(pi_root, "commands")
    prompts = Path.join(pi_root, "prompts")

    if File.dir?(commands) do
      ours = File.ls!(Path.join(source_root, "prompts"))

      for name <- ours,
          do:
            remove_untouched_file(
              Path.join([source_root, "prompts", name]),
              Path.join(commands, name)
            )

      File.mkdir_p!(prompts)

      for name <- File.ls!(commands) -- ours, not File.exists?(Path.join(prompts, name)) do
        File.rename!(Path.join(commands, name), Path.join(prompts, name))
      end

      File.rmdir(commands)
    end
  end

  # Earlier releases put the MCP server in `.opencode/mcp.json`, which OpenCode
  # never reads. Take the entry out, and the file too when it held nothing else.
  defp remove_unread_opencode_mcp(path) do
    with {:ok, body} <- File.read(path),
         {:ok, %{"mcp" => %{"controlkeel" => _}} = config} <- Jason.decode(body) do
      case pop_in(config, ["mcp", "controlkeel"]) do
        {_entry, rest} when rest == %{"mcp" => %{}} -> File.rm!(path)
        {_entry, rest} -> File.write!(path, Jason.encode!(rest, pretty: true) <> "\n")
      end
    end
  end

  defp copy_tree(source_root, destination_root, installed) do
    File.mkdir_p!(destination_root)
    entries = File.ls!(source_root)

    Enum.reduce(entries, installed, fn entry, installed ->
      source = Path.join(source_root, entry)
      destination = Path.join(destination_root, entry)

      if File.dir?(source),
        do: copy_tree(source, destination, installed),
        else: copy_file(source, destination, installed)
    end)
  end

  defp copy_file(source, destination, installed) do
    if not File.exists?(destination) or InstalledFiles.unchanged?(installed, destination) or
         ck_named?(source) or old_hook?(source, destination, installed) do
      File.mkdir_p!(Path.dirname(destination))
      File.cp!(source, destination)
      InstalledFiles.record(installed, destination)
    else
      installed
    end
  end

  # A hook script from before files were recorded, or recorded by another project,
  # would otherwise never be updated. Only ControlKeel's define `ck_bin()`. The
  # user may have edited it, so a copy stays. Once recorded, an edited one is kept.
  defp old_hook?(source, destination, installed) do
    with ".sh" <- Path.extname(destination),
         false <- is_map_key(installed, Path.expand(destination)),
         {:ok, contents} <- File.read(destination),
         true <- contents =~ ~r/^ck_bin\(\) \{$/m do
      if contents != File.read!(source) do
        id = :sha256 |> :crypto.hash(contents) |> Base.encode16(case: :lower) |> binary_part(0, 8)
        File.cp!(destination, "#{destination}.old-#{id}")
      end

      true
    else
      _ -> false
    end
  end

  # Generated names nobody else would pick, and skills, which have a manifest.
  defp ck_named?(source) do
    String.starts_with?(Path.basename(source), ["controlkeel-", "controlkeel.", "ck-"]) or
      "skills" in (source |> InstalledFiles.path_in_bundle() |> Path.split())
  end

  defp replace_directory!(source_root, destination_root) do
    File.rm_rf!(destination_root)
    File.mkdir_p!(destination_root)

    source_root
    |> File.ls!()
    |> Enum.each(fn entry ->
      copy_path!(Path.join(source_root, entry), Path.join(destination_root, entry))
    end)
  end

  defp copy_path!(source, destination) do
    cond do
      File.dir?(source) ->
        File.mkdir_p!(destination)

        source
        |> File.ls!()
        |> Enum.each(fn entry ->
          copy_path!(Path.join(source, entry), Path.join(destination, entry))
        end)

      true ->
        File.mkdir_p!(Path.dirname(destination))
        File.cp!(source, destination)
    end
  end

  # Merge a generated `{"hooks": {event => entries}}` file into an existing
  # one, replacing only entries whose command runs a ControlKeel script under
  # `script_prefix` (for example `.codex/hooks/`). Entries may be Claude-style
  # groups (`%{"hooks" => [...]}`) or Cursor-style flat commands. User hooks
  # survive; pass `%{}` as the source to strip ControlKeel's entries only.
  # `ours` is that prefix, or a list of the exact commands to replace.
  defp merge_hooks_json!(source, destination_path, ours) do
    source =
      case source do
        %{} = map -> map
        path when is_binary(path) -> path |> File.read!() |> Jason.decode!()
      end

    existing = UserConfig.read_map!(destination_path)

    owned? = fn
      %{"command" => command} when is_binary(command) ->
        if is_list(ours),
          do: command in ours,
          else: String.contains?(command, [ours <> "ck-", ours <> "controlkeel-"])

      _ ->
        false
    end

    existing_hooks = Map.get(existing, "hooks", %{})
    source_hooks = Map.get(source, "hooks", %{})

    if is_list(existing_hooks) or is_list(source_hooks) do
      # List-shaped configs (Windsurf): keep user entries, append ControlKeel's.
      user = existing_hooks |> List.wrap() |> Enum.reject(owned?)

      write_merged_hooks!(
        destination_path,
        existing,
        source,
        user ++ List.wrap(source_hooks)
      )
    else
      merge_hook_maps!(destination_path, existing, source, existing_hooks, owned?)
    end
  end

  defp write_merged_hooks!(destination_path, existing, source, hooks) do
    if existing != %{} or source != %{} do
      File.mkdir_p!(Path.dirname(destination_path))

      File.write!(
        destination_path,
        Jason.encode!(Map.put(Map.merge(existing, Map.delete(source, "hooks")), "hooks", hooks),
          pretty: true
        ) <> "\n"
      )
    end
  end

  defp merge_hook_maps!(destination_path, existing, source, existing_hooks, owned?) do
    kept =
      existing_hooks
      |> then(fn hooks -> if is_map(hooks), do: hooks, else: %{} end)
      |> Enum.map(fn {event, entries} ->
        entries =
          entries
          |> List.wrap()
          |> Enum.map(fn
            %{"hooks" => hooks} = group when is_list(hooks) ->
              Map.put(group, "hooks", Enum.reject(hooks, owned?))

            entry ->
              entry
          end)
          |> Enum.reject(fn entry -> match?(%{"hooks" => []}, entry) or owned?.(entry) end)

        {event, entries}
      end)
      |> Enum.reject(fn {_event, entries} -> entries == [] end)
      |> Map.new()

    hooks =
      Map.merge(kept, Map.get(source, "hooks", %{}), fn _event, user, ck -> user ++ ck end)

    write_merged_hooks!(destination_path, existing, source, hooks)
  end

  # Earlier releases also wrote a `.agents/plugins/controlkeel` bundle (a
  # second registration of the same hooks and MCP server) and a whole-file
  # `GEMINI.md` copy of the AGENTS.md instructions. Remove both when they are
  # ControlKeel's own output.
  defp retire_antigravity_duplicates!(project_root, generated_agents_md) do
    plugin_root = Path.join(project_root, ".agents/plugins/controlkeel")

    with {:ok, body} <- File.read(Path.join(plugin_root, "plugin.json")),
         {:ok, %{"name" => "controlkeel"}} <- Jason.decode(body) do
      File.rm_rf!(plugin_root)
    end

    retire_ck_instruction_copy!(Path.join(project_root, "GEMINI.md"), generated_agents_md)
  end

  # Remove a host-specific instructions file only when it is still exactly the
  # copy ControlKeel would write (the same text now lands in AGENTS.md). A file
  # with any user edits is kept.
  defp retire_ck_instruction_copy!(path, generated_path) do
    with {:ok, contents} <- File.read(path),
         {:ok, generated} <- File.read(generated_path),
         true <- String.trim(contents) == String.trim(generated) do
      File.rm!(path)
    end

    :ok
  end

  # Replace each top-level key from source outright (ControlKeel owns those
  # keys) while keeping every other key the user has in the destination.
  defp replace_json_keys!(source_path, destination_path) do
    source = source_path |> File.read!() |> Jason.decode!()

    existing = UserConfig.read_map!(destination_path)

    File.mkdir_p!(Path.dirname(destination_path))

    File.write!(
      destination_path,
      Jason.encode!(Map.merge(existing, source), pretty: true) <> "\n"
    )
  end

  # Copy a generated tree, but merge shared config files the user may already
  # own instead of replacing them: `json:` files merge their maps and `hooks:`
  # replaces only ControlKeel's hook entries.
  defp copy_tree_merging!(source_root, destination_root, opts) do
    json_files = Keyword.get(opts, :json, [])
    hooks = Keyword.get(opts, :hooks)
    shared = json_files ++ if(hooks, do: [elem(hooks, 0)], else: [])

    originals =
      for name <- shared,
          {:ok, contents} <- [File.read(Path.join(destination_root, name))],
          into: %{},
          do: {name, contents}

    # Checked before anything is copied, so a file we cannot merge stops the
    # install without leaving it half done.
    for name <- shared, do: UserConfig.read_map!(Path.join(destination_root, name))

    copy_tree_contents(source_root, destination_root)

    for {name, contents} <- originals do
      destination = Path.join(destination_root, name)
      File.write!(destination, contents)

      case hooks do
        {^name, prefix} -> merge_hooks_json!(Path.join(source_root, name), destination, prefix)
        _ -> merge_json_file!(Path.join(source_root, name), destination)
      end
    end

    :ok
  end

  # `.roomodes` is the user's own list of custom Roo modes (YAML). Replace the
  # ControlKeel mode in place, append it when `customModes` is the only
  # top-level key, and otherwise leave the file alone rather than risk
  # rewriting YAML we cannot parse safely.
  defp merge_roomodes!(source_path, destination_path) do
    ck = File.read!(source_path)

    ck_entry =
      ck
      |> String.split("\n")
      |> Enum.drop_while(&(not ck_roo_slug_line?(&1)))
      |> Enum.join("\n")
      |> String.trim_trailing()

    case File.read(destination_path) do
      {:error, _} ->
        File.write!(destination_path, ck)

      {:ok, existing} ->
        lines = String.split(existing, "\n")

        top_level =
          Enum.filter(lines, fn line ->
            line != "" and not String.starts_with?(line, [" ", "#", "\t"])
          end)

        cond do
          Enum.any?(lines, &ck_roo_slug_line?/1) ->
            File.write!(destination_path, replace_roo_mode(lines, ck_entry))

          Regex.match?(~r/slug:\s*["']?controlkeel-operator["']?\s*$/m, existing) ->
            # An unfamiliar layout; leave the user's file untouched.
            :ok

          top_level == ["customModes:"] ->
            File.write!(
              destination_path,
              String.trim_trailing(existing) <> "\n" <> ck_entry <> "\n"
            )

          String.trim(existing) == "" ->
            File.write!(destination_path, ck)

          true ->
            :ok
        end
    end
  end

  defp ck_roo_slug_line?(line), do: String.trim_trailing(line) == "  - slug: controlkeel-operator"

  defp replace_roo_mode(lines, ck_entry) do
    {before, rest} =
      Enum.split_while(lines, &(not ck_roo_slug_line?(&1)))

    after_block =
      rest
      |> Enum.drop(1)
      |> Enum.drop_while(fn line -> line == "" or String.starts_with?(line, "    ") end)

    (before ++ [ck_entry] ++ after_block)
    |> Enum.join("\n")
    |> String.trim_trailing()
    |> Kernel.<>("\n")
  end

  defp merge_json_file!(source_path, destination_path) do
    source =
      source_path
      |> File.read!()
      |> Jason.decode!()

    existing = UserConfig.read_map!(destination_path)

    updated =
      Map.merge(existing, source, fn _key, left, right ->
        if is_map(left) and is_map(right) do
          Map.merge(left, right)
        else
          right
        end
      end)

    File.write!(destination_path, Jason.encode!(updated, pretty: true) <> "\n")
  end

  defp maybe_install_project_agents_md!(plan_output_dir, project_root, opts) do
    if Keyword.get(opts, :write_agents_md, true) != false do
      install_project_agents_md!(plan_output_dir, project_root)
    end
  end

  defp install_project_agents_md!(plan_output_dir, project_root) do
    generated_path = Path.join(plan_output_dir, "AGENTS.md")
    destination_path = Path.join(project_root, "AGENTS.md")
    generated = File.read!(generated_path) |> String.trim()

    destination =
      case File.read(destination_path) do
        {:ok, contents} -> sanitize_agents_md(contents)
        {:error, _reason} -> nil
      end

    updated =
      cond do
        generated == "" ->
          destination

        destination in [nil, ""] ->
          generated <> "\n"

        String.trim(destination) == generated ->
          destination

        true ->
          upsert_managed_block(destination, generated)
      end

    updated =
      case updated do
        nil -> nil
        contents -> sanitize_agents_md(contents)
      end

    if updated do
      File.write!(destination_path, updated)
    end
  end

  @doc """
  Removes ControlKeel's managed block from the project's instruction files,
  leaving the rest of each file. A file that held nothing else is deleted.
  """
  def remove_managed_instructions(project_root) do
    for name <- ["AGENTS.md", "CLAUDE.md"],
        path = Path.join(project_root, name),
        {:ok, existing} <- [File.read(path)],
        {prefix, _block, suffix} <- [split_managed_block(existing)] do
      case [prefix, suffix] |> Enum.reject(&(&1 == "")) |> Enum.join("\n\n") do
        "" -> File.rm(path)
        contents -> File.write(path, String.trim_trailing(contents) <> "\n")
      end
    end

    :ok
  end

  defp upsert_managed_block(existing, generated) do
    block = Enum.join([@managed_agents_start, generated, @managed_agents_end], "\n")

    case split_managed_block(existing) do
      {prefix, _existing_block, suffix} ->
        join_sections(prefix, block, suffix)

      nil ->
        [String.trim_trailing(existing), block]
        |> Enum.reject(&(&1 == ""))
        |> Enum.join("\n\n")
        |> Kernel.<>("\n")
    end
  end

  defp split_managed_block(existing) do
    with {start_index, _} <- :binary.match(existing, @managed_agents_start),
         {end_index, _} <- :binary.match(existing, @managed_agents_end) do
      # `:binary.match` returns byte offsets, so slice by bytes: slicing by
      # character corrupts files with any non-ASCII text above the block.
      suffix_start = end_index + byte_size(@managed_agents_end)
      prefix = existing |> binary_part(0, start_index) |> String.trim_trailing()
      block = binary_part(existing, start_index, suffix_start - start_index)

      suffix =
        existing
        |> binary_part(suffix_start, byte_size(existing) - suffix_start)
        |> String.trim_leading()

      {prefix, block, suffix}
    else
      _ -> nil
    end
  end

  defp join_sections(prefix, block, suffix) do
    [prefix, block, suffix]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
    |> Kernel.<>("\n")
  end

  defp sanitize_agents_md(nil), do: nil

  defp sanitize_agents_md(contents) do
    contents
    # Strip orphaned partial HTML comment prefixes left by earlier broken writes.
    |> String.replace(~r/(?:\n[ \t]*<![ \t]*)+(?=\n[ \t]*<!-- controlkeel:start -->)/m, "\n")
    # Strip a lone "<!" line before the managed block (do not use \s* here — it would eat newlines).
    |> String.replace(~r/\n<!\n+(?=<!-- controlkeel:start -->)/, "\n")
    # Strip broken ControlKeel comment lines WITHOUT closing --> (e.g. "<!-- controlkee" alone on a line).
    |> String.replace(~r/\n[ \t]*<!--\s*controlkee(?!l:(?:start|end))[^>\n]*\n/i, "\n")
    # Strip orphaned well-formed ControlKeel comment fragments (with closing -->, but not start/end markers).
    |> String.replace(~r/\n[ \t]*<!--\s*controlkee(?!l:(?:start|end))[^>]*-->\s*\n/i, "\n")
    |> String.replace(~r/\n[ \t]*<!--\s*controlkeel(?!:(?:start|end))\s*-->\s*\n/i, "\n")
    |> String.replace(~r/\n{3,}/, "\n\n")
  end

  defp same_path?(left, right) do
    Path.expand(left) == Path.expand(right)
  end

  defp user_home do
    System.get_env("CONTROLKEEL_HOME") || System.get_env("HOME") || System.user_home!()
  end

  defp plugin_install_root("codex", "user", _project_root),
    do: Path.join(user_home(), "plugins/controlkeel")

  defp plugin_install_root("codex", "project", project_root),
    do: Path.join(project_root, "plugins/controlkeel")

  defp plugin_install_root("claude", "user", _project_root),
    do: Path.join(user_home(), ".claude/plugins/controlkeel")

  defp plugin_install_root("claude", "project", project_root),
    do: Path.join(project_root, ".claude/plugins/controlkeel")

  defp plugin_install_root("copilot", "user", _project_root),
    do: Path.join(user_home(), ".copilot/plugins/controlkeel")

  defp plugin_install_root("copilot", "project", project_root),
    do: Path.join(project_root, ".copilot/plugins/controlkeel")

  defp codex_marketplace_destination("user", _project_root),
    do: Path.join(user_home(), ".agents/plugins/marketplace.json")

  defp codex_marketplace_destination("project", project_root),
    do: Path.join(project_root, ".agents/plugins/marketplace.json")

  defp install_plugin_bundle(target_id, _plugin_id, "export", project_root) do
    Exporter.export(target_id, project_root, scope: "export")
  end

  defp install_plugin_bundle(target_id, plugin_id, scope, project_root)
       when scope in ["user", "project"] do
    {:ok, plan} = Exporter.export(target_id, project_root, scope: scope)
    plugin_root = plugin_install_root(plugin_id, scope, project_root)

    File.rm_rf!(plugin_root)
    File.mkdir_p!(Path.dirname(plugin_root))
    File.cp_r!(plan.output_dir, plugin_root)

    result = %{
      target: target_id,
      scope: scope,
      destination: plugin_root
    }

    case plugin_id do
      "codex" ->
        marketplace_destination = codex_marketplace_destination(scope, project_root)
        File.mkdir_p!(Path.dirname(marketplace_destination))

        File.cp!(
          Path.join(plugin_root, ".agents/plugins/marketplace.json"),
          marketplace_destination
        )

        {:ok, Map.put(result, :marketplace_destination, marketplace_destination)}

      _ ->
        {:ok, result}
    end
  end

  # Returns true when the source plugin.json version is strictly older than the
  # version already recorded in the destination plugin.json on disk.
  defp plugin_version_downgrade?(src_path, dest_path) do
    with {:ok, src_raw} <- File.read(src_path),
         {:ok, src_data} <- Jason.decode(src_raw),
         src_vsn when is_binary(src_vsn) <- Map.get(src_data, "version"),
         {:ok, dest_raw} <- File.read(dest_path),
         {:ok, dest_data} <- Jason.decode(dest_raw),
         dest_vsn when is_binary(dest_vsn) <- Map.get(dest_data, "version") do
      parse_plugin_vsn(src_vsn) < parse_plugin_vsn(dest_vsn)
    else
      _ -> false
    end
  end

  defp parse_plugin_vsn(vsn) when is_binary(vsn) do
    vsn
    |> String.split(".")
    |> Enum.map(fn part ->
      case Integer.parse(part) do
        {n, _} -> n
        :error -> 0
      end
    end)
  end

  defp cline_home do
    System.get_env("CLINE_DIR") || Path.join(user_home(), ".cline")
  end

  defp cline_documents_dir(name) do
    Path.join([user_home(), "Documents", "Cline", name])
  end

  defp read_plugin_version(path) do
    with {:ok, raw} <- File.read(path),
         {:ok, data} <- Jason.decode(raw),
         vsn when is_binary(vsn) <- Map.get(data, "version") do
      vsn
    else
      _ -> nil
    end
  end
end
