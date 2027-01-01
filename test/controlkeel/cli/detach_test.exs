defmodule ControlKeel.CLI.DetachTest do
  use ControlKeel.DataCase

  import ExUnit.CaptureIO

  alias ControlKeel.CLI
  alias ControlKeel.CLI.CodexConfig
  alias ControlKeel.Project.Local
  alias ControlKeel.Project.Binding

  setup do
    tmp = Path.join(System.tmp_dir!(), "ck-detach-#{System.unique_integer([:positive])}")
    File.rm_rf!(tmp)
    File.mkdir_p!(tmp)

    # Attaching some hosts also writes their global config. Keep that away from
    # the home folder of whoever runs the tests.
    previous_home = System.get_env("CONTROLKEEL_HOME")
    System.put_env("CONTROLKEEL_HOME", Path.join(tmp, "home"))

    on_exit(fn ->
      if previous_home,
        do: System.put_env("CONTROLKEEL_HOME", previous_home),
        else: System.delete_env("CONTROLKEEL_HOME")

      File.rm_rf!(tmp)
    end)

    {:ok, binding, _session, _state} = Local.load_or_bootstrap(tmp)
    {:ok, tmp: tmp, binding: binding}
  end

  defp run_detach(tmp, agent, options \\ %{}) do
    capture_io(fn ->
      assert 0 ==
               CLI.execute(
                 %{
                   command: :detach,
                   args: [agent],
                   options: Map.put(options, :project_root, tmp)
                 },
                 project_root: tmp
               )
    end)
  end

  # Keep a second agent attached so the binding survives detach for assertions.
  defp attach_two(binding, tmp, agents) do
    updated =
      Enum.reduce(agents, binding, fn {key, attrs}, acc ->
        Binding.update_attached_agent(acc, key, attrs)
      end)

    {:ok, _} = Binding.write_effective(updated, tmp, mode: :project)
    :ok
  end

  test "detach works for agents attached under a now-aliased or removed id", %{
    tmp: tmp,
    binding: binding
  } do
    :ok =
      attach_two(binding, tmp, [
        {"gemini-cli", %{"ide" => "gemini-cli"}},
        {"aider", %{"ide" => "aider"}},
        {"cursor", %{"ide" => "cursor"}}
      ])

    {:ok, argv_detach} = ControlKeel.CLI.Parser.parse(["detach", "gemini-cli"])
    assert argv_detach.args == ["gemini-cli"]

    run_detach(tmp, "gemini-cli")
    run_detach(tmp, "aider")

    {:ok, reloaded, _session} = Local.load(tmp)
    assert Map.keys(reloaded["attached_agents"]) == ["cursor"]
  end

  test "detaching one host keeps the shared skill tree other hosts use", %{
    tmp: tmp,
    binding: binding
  } do
    shared = Path.join(tmp, ".agents/skills")
    File.mkdir_p!(Path.join(shared, "align"))
    File.write!(Path.join(shared, "align/SKILL.md"), "x\n")
    File.write!(Path.join(shared, ".controlkeel-skills.json"), ~s({"skills":["align"]}))

    :ok =
      attach_two(binding, tmp, [
        {"kilo", %{"ide" => "kilo", "scope" => "project", "skills_destination" => shared}},
        {"cursor", %{"ide" => "cursor", "scope" => "project", "skills_destination" => shared}}
      ])

    run_detach(tmp, "kilo")
    assert File.exists?(Path.join(shared, "align/SKILL.md"))
  end

  test "detaching the last host removes CK skills but keeps user skills", %{
    tmp: tmp,
    binding: binding
  } do
    shared = Path.join(tmp, ".agents/skills")
    File.mkdir_p!(Path.join(shared, "align"))
    File.mkdir_p!(Path.join(shared, "custom"))
    File.write!(Path.join(shared, "align/SKILL.md"), "ck\n")
    File.write!(Path.join(shared, "custom/SKILL.md"), "mine\n")
    File.write!(Path.join(shared, ".controlkeel-skills.json"), ~s({"skills":["align"]}))

    :ok =
      attach_two(binding, tmp, [
        {"kiro", %{"ide" => "kiro", "scope" => "project", "shared_skills_destination" => shared}}
      ])

    run_detach(tmp, "kiro")

    refute File.exists?(Path.join(shared, "align"))
    refute File.exists?(Path.join(shared, ".controlkeel-skills.json"))
    assert File.read!(Path.join(shared, "custom/SKILL.md")) == "mine\n"
  end

  test "detach removes only the controlkeel MCP entry, keeping other servers", %{
    tmp: tmp,
    binding: binding
  } do
    cursor = Path.join(tmp, ".cursor/mcp.json")
    File.mkdir_p!(Path.dirname(cursor))

    File.write!(
      cursor,
      Jason.encode!(%{
        "mcpServers" => %{
          "controlkeel" => %{"command" => "controlkeel"},
          "other" => %{"command" => "x"}
        }
      })
    )

    attach_two(binding, tmp, [
      {"cursor",
       %{
         "server_name" => "controlkeel",
         "ide" => "cursor",
         "config_path" => cursor,
         "scope" => "project"
       }},
      {"opencode", %{"server_name" => "controlkeel", "scope" => "user"}}
    ])

    run_detach(tmp, "cursor")

    config = Jason.decode!(File.read!(cursor))
    refute Map.has_key?(config["mcpServers"], "controlkeel")
    assert Map.has_key?(config["mcpServers"], "other")

    {:ok, reloaded, _mode} = Binding.read_effective(tmp)
    refute Map.has_key?(reloaded["attached_agents"] || %{}, "cursor")
    assert Map.has_key?(reloaded["attached_agents"] || %{}, "opencode")
  end

  test "detach resolves the stored key when attach used a dash/underscore variant", %{
    tmp: tmp,
    binding: binding
  } do
    # attach stores claude-code under "claude_code"; detaching "claude-code" must resolve it.
    attach_two(binding, tmp, [
      {"claude_code", %{"server_name" => "controlkeel", "scope" => "local"}},
      {"opencode", %{"server_name" => "controlkeel", "scope" => "user"}}
    ])

    # claude binary absent -> MCP removal degrades to a no-op, detach still succeeds.
    System.put_env("CONTROLKEEL_CLAUDE_BIN", "ck-no-such-claude-binary")
    on_exit(fn -> System.delete_env("CONTROLKEEL_CLAUDE_BIN") end)

    run_detach(tmp, "claude-code")

    {:ok, reloaded, _mode} = Binding.read_effective(tmp)
    refute Map.has_key?(reloaded["attached_agents"] || %{}, "claude_code")
    assert Map.has_key?(reloaded["attached_agents"] || %{}, "opencode")
  end

  test "detach --json returns structured payload instead of text", %{tmp: tmp, binding: binding} do
    attach_two(binding, tmp, [
      {"opencode", %{"server_name" => "controlkeel", "scope" => "project"}},
      {"cursor", %{"server_name" => "controlkeel", "scope" => "user"}}
    ])

    output = run_detach(tmp, "opencode", %{json: true})
    envelope = Jason.decode!(output)
    payload = envelope["data"]

    assert envelope["status"] == "ok"
    assert payload["agent"] == "opencode"
    assert payload["scope"] == "project"
    assert payload["remaining_attached_agents"] == 1
  end

  test "detach removes CK-owned non-skill opencode artifacts but preserves user files", %{
    tmp: tmp,
    binding: binding
  } do
    opencode = Path.join(tmp, ".opencode")
    skills = Path.join(opencode, "skills")
    agents = Path.join(opencode, "agents")
    commands = Path.join(opencode, "commands")
    plugins = Path.join(opencode, "plugins")
    mcp = Path.join(opencode, "mcp.json")

    Enum.each([skills, agents, commands, plugins], &File.mkdir_p!/1)
    File.write!(Path.join(skills, ".controlkeel-skills.json"), Jason.encode!(%{"skills" => []}))
    File.write!(Path.join(agents, "controlkeel-operator.md"), "ck agent")
    File.write!(Path.join(commands, "controlkeel-review.md"), "ck command")
    File.write!(Path.join(commands, "user-command.md"), "user command")
    File.write!(Path.join(plugins, "controlkeel-governance.ts"), "ck plugin")
    File.write!(mcp, Jason.encode!(%{"mcp" => %{"controlkeel" => %{}}}))

    attach_two(binding, tmp, [
      {"opencode",
       %{
         "server_name" => "controlkeel",
         "scope" => "project",
         "target" => "opencode-native",
         "destination" => opencode,
         "skills_destination" => skills,
         "agents_destination" => agents,
         "commands_destination" => commands,
         "plugins_destination" => plugins,
         "mcp_destination" => mcp
       }},
      {"cursor", %{"server_name" => "controlkeel", "scope" => "user"}}
    ])

    run_detach(tmp, "opencode")

    refute File.exists?(skills)
    refute File.exists?(Path.join(agents, "controlkeel-operator.md"))
    refute File.exists?(Path.join(commands, "controlkeel-review.md"))
    refute File.exists?(Path.join(plugins, "controlkeel-governance.ts"))
    refute File.exists?(mcp)
    assert File.exists?(Path.join(commands, "user-command.md"))
  end

  test "agents doctor and attach doctor honor --json", %{tmp: tmp} do
    agents_output =
      capture_io(fn ->
        assert 0 ==
                 CLI.execute(
                   %{
                     command: :agents_doctor,
                     args: [],
                     options: %{project_root: tmp, json: true}
                   },
                   project_root: tmp
                 )
      end)

    agents_payload = Jason.decode!(agents_output)
    assert agents_payload["status"] == "ok"
    assert is_list(agents_payload["data"]["agents"])

    attach_output =
      capture_io(fn ->
        assert 0 ==
                 CLI.execute(
                   %{
                     command: :attach_doctor,
                     args: [],
                     options: %{project_root: tmp, json: true}
                   },
                   project_root: tmp
                 )
      end)

    attach_payload = Jason.decode!(attach_output)
    assert attach_payload["status"] == "ok"
    assert is_list(attach_payload["data"]["attached_agents"])
  end

  test "attach then detach returns the project to its own files and keeps its history", %{
    tmp: tmp
  } do
    notes = "# Équipe 🚀\n\nKeep this.\n"
    File.write!(Path.join(tmp, "AGENTS.md"), notes)
    mcp = Path.join(tmp, ".mcp.json")
    File.write!(mcp, ~s({"mcpServers":{"mine":{"command":"true"}}}))
    database = Path.join(tmp, "controlkeel/controlkeel.db")
    File.write!(database, "history")

    capture_io(fn ->
      assert 0 ==
               CLI.execute(
                 %{command: :attach, args: ["roo-code"], options: %{project_root: tmp}},
                 project_root: tmp
               )
    end)

    assert File.exists?(Path.join(tmp, ".agents/skills/align/SKILL.md"))
    assert File.read!(Path.join(tmp, "AGENTS.md")) =~ "Équipe 🚀"
    assert Map.has_key?(Jason.decode!(File.read!(mcp))["mcpServers"], "controlkeel")

    edited =
      tmp |> Path.join(".roo/**/*.md") |> Path.wildcard(match_dot: true) |> List.first()

    File.write!(edited, "mine now")

    run_detach(tmp, "roo-code")

    refute File.exists?(Path.join(tmp, ".agents"))
    assert File.read!(Path.join(tmp, "AGENTS.md")) == notes

    assert Jason.decode!(File.read!(mcp)) == %{
             "mcpServers" => %{"mine" => %{"command" => "true"}}
           }

    assert tmp
           |> Path.join(".roo/**")
           |> Path.wildcard(match_dot: true)
           |> Enum.filter(&File.regular?/1) == [edited]

    assert File.read!(database) == "history"
    assert {:ok, %{"attached_agents" => agents}, _session} = Local.load(tmp)
    assert agents == %{}
  end

  test "detach keeps the user's own skill and entries in merged configs", %{tmp: tmp} do
    originals = %{
      ".agents/skills/team/SKILL.md" => "---\nname: team\ndescription: Ours\n---\n\nMine.\n",
      ".vscode/mcp.json" => ~s({"servers":{"mine":{"command":"x"}}}),
      ".github/mcp.json" => ~s({"mcpServers":{"mine":{"command":"x"}}}),
      ".cursor/hooks.json" => ~s({"version":1,"hooks":{"stop":[{"command":"./mine.sh"}]}}),
      ".agents/hooks.json" => ~s({"mine":{"Stop":[]}}),
      ".agents/mcp_config.json" => ~s({"mcpServers":{"mine":{"command":"x"}}})
    }

    for {path, body} <- originals do
      full = Path.join(tmp, path)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, body)
    end

    capture_io(fn ->
      for agent <- ["antigravity-cli", "cursor", "copilot"] do
        parsed = %{command: :attach, args: [agent], options: %{project_root: tmp}}
        assert 0 == CLI.execute(parsed, project_root: tmp)
      end
    end)

    for agent <- ["antigravity-cli", "cursor", "copilot"], do: run_detach(tmp, agent)

    refute File.exists?(Path.join(tmp, ".cursor-plugin"))

    for {path, body} <- originals do
      remaining = File.read!(Path.join(tmp, path))

      if String.ends_with?(path, ".json") do
        refute remaining =~ ~r/controlkeel|ck-/, path
        assert remaining =~ "mine", path
      else
        assert remaining == body
      end
    end
  end

  test "detach deletes opencode.json only when ControlKeel created it", %{tmp: tmp} do
    config = Path.join(tmp, "opencode.json")

    attach = fn agent ->
      parsed = %{command: :attach, args: [agent], options: %{project_root: tmp}}
      capture_io(fn -> assert 0 == CLI.execute(parsed, project_root: tmp) end)
    end

    attach.("opencode")
    created = File.read!(config)
    assert created =~ "controlkeel"
    run_detach(tmp, "opencode")
    refute File.exists?(config)

    # The user's own files, one of them the same as what ControlKeel writes.
    record = Path.join(tmp, "controlkeel/installed-files.json")

    for {body, left} <- [
          {created, %{}},
          {"{}", %{}},
          {~s({"model":"a/b"}), %{"model" => "a/b"}}
        ] do
      File.rm(record)
      File.write!(config, body)
      attach.("opencode")
      run_detach(tmp, "opencode")
      assert config |> File.read!() |> Jason.decode!() == left
    end
  end

  test "detach removes only the Pi prompts nobody edited", %{tmp: tmp} do
    parsed = %{command: :attach, args: ["pi"], options: %{project_root: tmp}}
    capture_io(fn -> assert 0 == CLI.execute(parsed, project_root: tmp) end)

    prompts = Path.join(tmp, ".pi/prompts")
    assert "controlkeel-review.md" in File.ls!(prompts)
    File.write!(Path.join(prompts, "controlkeel-last.md"), "edited by me")
    File.write!(Path.join(prompts, "controlkeel-notes.md"), "mine")
    File.write!(Path.join(prompts, "deploy.md"), "mine")

    run_detach(tmp, "pi")

    assert Enum.sort(File.ls!(prompts)) ==
             ["controlkeel-last.md", "controlkeel-notes.md", "deploy.md"]

    refute File.exists?(Path.join(tmp, ".pi/mcp.json"))
  end

  test "detach takes ControlKeel's hooks out of files that also hold the user's", %{tmp: tmp} do
    settings = Path.join(tmp, ".claude/settings.json")
    plugin = Path.join(tmp, ".cursor-plugin/hooks/hooks.json")
    mine = %{"command" => "./mine.sh", "type" => "command"}

    File.mkdir_p!(Path.dirname(settings))

    File.write!(
      settings,
      Jason.encode!(%{"model" => "opus", "hooks" => %{"Stop" => [%{"hooks" => [mine]}]}})
    )

    root = Path.join(tmp, "controlkeel/dist")

    for {target, relative, file} <- [
          {"claude-standalone", ".claude/settings.json", settings},
          {"cursor-native", ".cursor-plugin/hooks/hooks.json", plugin}
        ] do
      {:ok, _} = ControlKeel.Skills.Installer.install(target, tmp, scope: "project")
      staged = Path.join([root, target, relative])
      installed = file |> File.read!() |> Jason.decode!()

      File.write!(
        file,
        Jason.encode!(update_in(installed, ["hooks"], &Map.put(&1, "mineOnly", [mine])))
      )

      assert File.read!(file) =~ "/hooks/"
      ControlKeel.Skills.Installer.remove_managed_hooks(file, staged)

      left = File.read!(file)
      refute left =~ "CK_PROJECT_ROOT", relative
      assert Jason.decode!(left)["hooks"]["mineOnly"] == [mine]
    end

    left = Jason.decode!(File.read!(settings))
    assert left["model"] == "opus"
    assert left["hooks"]["Stop"] == [%{"hooks" => [mine]}]
  end

  test "attach fails when a project config cannot be merged", %{tmp: tmp} do
    path = Path.join(tmp, ".cursor/hooks.json")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "{ // mine\n}")
    parsed = %{command: :attach, args: ["cursor"], options: %{project_root: tmp}}

    output =
      capture_io(:stderr, fn ->
        capture_io(fn -> assert 1 == CLI.execute(parsed, project_root: tmp) end)
      end)

    assert output =~ "left unchanged"
    assert File.read!(path) == "{ // mine\n}"
  end

  test "detaching an agent that was never attached reports a clear error", %{tmp: tmp} do
    output =
      capture_io(:stderr, fn ->
        refute 0 ==
                 CLI.execute(
                   %{command: :detach, args: ["cursor"], options: %{project_root: tmp}},
                   project_root: tmp
                 )
      end)

    assert output =~ "not attached"
  end

  test "CodexConfig.remove strips the managed block but preserves user content", %{tmp: tmp} do
    path = Path.join(tmp, "config.toml")
    {:ok, _} = CodexConfig.write(path, %{command: "controlkeel", args: ["mcp"]})
    File.write!(path, "model = \"gpt-x\"\n" <> File.read!(path))

    assert File.read!(path) =~ "mcp_servers.controlkeel"

    assert :ok = CodexConfig.remove(path)
    remaining = File.read!(path)
    refute remaining =~ "mcp_servers.controlkeel"
    refute remaining =~ "controlkeel:start"
    assert remaining =~ "model = \"gpt-x\""
  end
end
