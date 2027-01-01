defmodule ControlKeel.Skills.InstallerUserFilesTest do
  use ExUnit.Case, async: true

  alias ControlKeel.Skills
  alias ControlKeel.UserConfig

  setup do
    root = Path.join(System.tmp_dir!(), "ck-user-files-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, root: root}
  end

  defp write!(root, path, body) do
    full = Path.join(root, path)
    File.mkdir_p!(Path.dirname(full))
    File.write!(full, body)
    full
  end

  test "installing twice keeps the user's own files in shared host folders", %{root: root} do
    mine =
      for {target, path} <- [
            {"cursor-native", ".cursor/rules/team.mdc"},
            {"cursor-native", ".cursor/commands/deploy.md"},
            {"github-repo", ".github/agents/reviewer.md"},
            {"github-repo", ".github/copilot-instructions.md"}
          ] do
        {target, write!(root, path, "mine\n")}
      end

    for path <- [".cursor/rules/ck-team.mdc", ".warp/README.md"], do: write!(root, path, "mine\n")
    vscode = write!(root, ".vscode/mcp.json", ~s({"servers":{"mine":{"command":"x"}}}))
    write!(root, ".vscode/settings.json", "{}")

    for _ <- 1..2, target <- ~w(cursor-native github-repo warp-native) do
      assert {:ok, _} = Skills.install(target, root, scope: "project")
    end

    for {_target, path} <- mine, do: assert(File.read!(path) == "mine\n", path)
    assert File.read!(Path.join(root, ".cursor/rules/ck-team.mdc")) == "mine\n"
    assert File.read!(Path.join(root, ".warp/README.md")) == "mine\n"
    assert File.exists?(Path.join(root, ".cursor/rules/controlkeel.mdc"))
    assert File.read!(Path.join(root, ".vscode/settings.json")) == "{}"

    merged = vscode |> File.read!() |> Jason.decode!()
    assert get_in(merged, ["servers", "mine", "command"]) == "x"
    assert vscode |> File.read!() =~ "controlkeel"
  end

  test "hooks from before files were recorded are updated, and a copy stays", %{root: root} do
    old = "#!/usr/bin/env sh\nck_bin() {\n  echo old\n}\n"
    own = "#!/usr/bin/env sh\n# Works with ControlKeel\nck_validate_wrapper\n"
    gate = write!(root, ".claude/hooks/pre-tool-use-bash.sh", old)
    mine = write!(root, ".claude/hooks/stop.sh", own)
    File.mkdir_p!(Path.join(root, ".claude/hooks/pre-tool-use-write.sh"))
    copies = fn -> root |> Path.join(".claude/hooks/*.old-*") |> Path.wildcard() end

    assert {:ok, _} = Skills.install("claude-standalone", root, scope: "project")
    assert File.read!(gate) =~ "permissionDecision"
    assert [copy] = copies.()
    assert File.read!(copy) == old
    assert File.read!(mine) == own

    # Now that it is recorded, an edit counts as the user's.
    edited = File.read!(gate) <> "# edited\n"
    File.write!(gate, edited)
    assert {:ok, _} = Skills.install("claude-standalone", root, scope: "project")
    assert File.read!(gate) == edited
    assert copies.() == [copy]
  end

  test "a skill dropped from a release leaves, unless it was edited", %{root: root} do
    assert {:ok, _} = Skills.install("cursor-native", root, scope: "project")
    dropped = write!(root, ".cursor-plugin/skills/dropped/SKILL.md", "old\n")
    edited = write!(root, ".cursor-plugin/skills/edited/SKILL.md", "old\n")

    record = Path.join(root, "controlkeel/installed-files.json")
    installed = record |> File.read!() |> Jason.decode!()
    hash = :sha256 |> :crypto.hash("old\n") |> Base.encode16(case: :lower)

    File.write!(
      record,
      Jason.encode!(Map.merge(installed, Map.new([dropped, edited], &{Path.expand(&1), hash})))
    )

    File.write!(edited, "mine\n")
    assert {:ok, _} = Skills.install("cursor-native", root, scope: "project")
    refute File.exists?(Path.dirname(dropped))
    assert File.read!(edited) == "mine\n"
  end

  test "an edited plugin file survives once its install is recorded", %{root: root} do
    assert {:ok, _} = Skills.install("cursor-native", root, scope: "project")
    hooks = write!(root, ".cursor-plugin/hooks/hooks.json", ~s({"hooks":{}}))
    assert {:ok, _} = Skills.install("cursor-native", root, scope: "project")
    assert File.read!(hooks) == ~s({"hooks":{}})
  end

  test "a generated file is refreshed only while it is unedited", %{root: root} do
    assert {:ok, _} = Skills.install("warp-native", root, scope: "project")
    readme = Path.join(root, ".warp/README.md")
    generated = File.read!(readme)
    record = Path.join(root, "controlkeel/installed-files.json")

    # What an older release would have left behind.
    File.write!(readme, "older text\n")
    installed = record |> File.read!() |> Jason.decode!()
    key = Enum.find(Map.keys(installed), &String.ends_with?(&1, ".warp/README.md"))
    hash = :sha256 |> :crypto.hash("older text\n") |> Base.encode16(case: :lower)
    File.write!(record, Jason.encode!(Map.put(installed, key, hash)))

    assert {:ok, _} = Skills.install("warp-native", root, scope: "project")
    assert File.read!(readme) == generated

    edited = generated <> "ControlKeel notes from the team\n"
    File.write!(readme, edited)
    assert {:ok, _} = Skills.install("warp-native", root, scope: "project")
    assert File.read!(readme) == edited
  end

  test "OpenCode's server goes into the user's opencode.json and out of the unread file",
       %{root: root} do
    mine = ~s({"mcp":{"mine":{"type":"local","command":["x"]}},"model":"a/b"})
    config = write!(root, "opencode.json", mine)
    unread = write!(root, ".opencode/mcp.json", ~s({"mcp":{"controlkeel":{"type":"local"}}}))

    for _ <- 1..2,
        do: assert({:ok, _} = Skills.install("opencode-native", root, scope: "project"))

    merged = config |> File.read!() |> Jason.decode!()
    assert merged["model"] == "a/b"
    assert merged["mcp"]["mine"]["command"] == ["x"]
    assert ["controlkeel", "mcp" | _] = merged["mcp"]["controlkeel"]["command"]
    refute File.exists?(unread)

    # Someone else's entries in the unread file stay.
    write!(root, ".opencode/mcp.json", ~s({"mcp":{"controlkeel":{},"mine":{}}}))
    assert {:ok, _} = Skills.install("opencode-native", root, scope: "project")
    assert unread |> File.read!() |> Jason.decode!() == %{"mcp" => %{"mine" => %{}}}
  end

  test "an opencode.json with comments stops the install before anything is copied",
       %{root: root} do
    body = ~s({\n  // my model\n  "model": "a/b"\n})
    config = write!(root, "opencode.json", body)

    assert {:error, message} = Skills.install("opencode-native", root, scope: "project")
    assert message =~ "left unchanged"
    assert File.read!(config) == body
    refute File.exists?(Path.join(root, ".opencode"))
  end

  test "Pi prompts go where Pi reads them and files it never read are retired", %{root: root} do
    assert {:ok, _} = Skills.install("pi-native", root, scope: "project")
    assert File.exists?(Path.join(root, ".pi/prompts/controlkeel-review.md"))
    refute File.exists?(Path.join(root, ".pi/commands"))
    assert File.read!(Path.join(root, "AGENTS.md")) =~ "ControlKeel"

    # What an earlier release left behind: one file as installed, one edited.
    record = Path.join(root, "controlkeel/installed-files.json")
    installed = record |> File.read!() |> Jason.decode!()
    hash = :sha256 |> :crypto.hash("old\n") |> Base.encode16(case: :lower)
    untouched = write!(root, "pi-extension.json", "old\n")
    edited = write!(root, "PI.md", "mine\n")
    command = write!(root, ".pi/commands/controlkeel-review.md", "old\n")
    write!(root, ".pi/commands/controlkeel-last.md", "edited\n")
    write!(root, ".pi/commands/deploy.md", "mine\n")
    write!(root, ".pi/commands/taken.md", "mine\n")
    old = Map.new([untouched, edited, command], &{Path.expand(&1), hash})
    File.write!(record, Jason.encode!(Map.merge(installed, old)))
    File.rm_rf!(Path.join(root, ".pi/prompts"))
    write!(root, ".pi/prompts/taken.md", "other\n")

    # A config we can't merge stops the install before anything moves.
    write!(root, ".pi/mcp.json", "{ // mine\n}")
    assert {:error, _} = Skills.install("pi-native", root, scope: "project")
    assert File.exists?(command)
    File.rm!(Path.join(root, ".pi/mcp.json"))

    assert {:ok, _} = Skills.install("pi-native", root, scope: "project")
    refute File.exists?(untouched)
    assert File.read!(edited) == "mine\n"
    # Edited copies of ours and names already taken stay; the rest moves.
    left = root |> Path.join(".pi/commands") |> File.ls!() |> Enum.sort()
    assert left == ["controlkeel-last.md", "taken.md"]
    assert File.read!(Path.join(root, ".pi/prompts/taken.md")) == "other\n"
    assert File.read!(Path.join(root, ".pi/prompts/deploy.md")) == "mine\n"
    refute File.read!(Path.join(root, ".pi/prompts/controlkeel-review.md")) == "old\n"
  end

  test "a config that cannot be parsed stops the install untouched", %{root: root} do
    body = ~s({\n  // my servers\n  "servers": {}\n})
    path = write!(root, ".vscode/mcp.json", body)

    assert {:error, message} = Skills.install("github-repo", root, scope: "project")
    assert message =~ "left unchanged"

    assert File.read!(path) == body
  end

  test "global host configs are merged when readable and never replaced when not", %{root: root} do
    spec = %{command: "controlkeel", args: ["mcp"]}

    writers = [
      &ControlKeel.CLI.write_ide_mcp_config(&1, "controlkeel", spec, "cursor"),
      &ControlKeel.CLI.write_continue_mcp_config(&1, "controlkeel", spec)
    ]

    for {write, index} <- Enum.with_index(writers) do
      good = write!(root, "good#{index}.json", ~s({"theme":"mine"}))
      assert {:ok, _} = write.(good)
      assert %{"theme" => "mine", "mcpServers" => servers} = Jason.decode!(File.read!(good))
      assert inspect(servers) =~ "controlkeel"

      broken = write!(root, "broken#{index}.json", "{ // note\n}")
      assert_raise UserConfig.Error, ~r/left unchanged/, fn -> write.(broken) end
      assert File.read!(broken) == "{ // note\n}"
    end
  end

  test "read_map!/2 tells a missing or blank file from a broken one", %{root: root} do
    assert UserConfig.read_map!(Path.join(root, "none.json")) == %{}
    assert UserConfig.read_map!(write!(root, "blank.json", "\n")) == %{}
    assert UserConfig.read_map!(write!(root, "c.yaml", "# only a comment\n"), :yaml) == %{}
    assert UserConfig.read_map!(write!(root, "a.yaml", "a: 1\n"), :yaml) == %{"a" => 1}

    for {name, format} <- [{"bad.json", :json}, {"bad.yaml", :yaml}] do
      path = write!(root, name, "{oops: [")

      assert_raise UserConfig.Error, ~r/left unchanged/, fn ->
        UserConfig.read_map!(path, format)
      end
    end
  end
end
