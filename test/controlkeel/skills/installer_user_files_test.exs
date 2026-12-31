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
