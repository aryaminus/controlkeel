defmodule ControlKeel.Project.LocalTest do
  use ControlKeel.DataCase

  alias ControlKeel.Accounts
  alias ControlKeel.Project.Local
  alias ControlKeel.Project.Binding
  alias ControlKeel.Repo
  alias ControlKeel.Mission.Workspace

  setup do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "controlkeel-local-project-#{System.unique_integer([:positive])}"
      )

    File.rm_rf!(tmp_dir)
    File.mkdir_p!(tmp_dir)

    home_dir = Path.join(tmp_dir, "home")
    File.mkdir_p!(home_dir)

    previous_home = System.get_env("HOME")
    previous_ck_home = System.get_env("CONTROLKEEL_HOME")

    System.put_env("HOME", home_dir)
    System.put_env("CONTROLKEEL_HOME", home_dir)

    on_exit(fn ->
      restore_env("HOME", previous_home)
      restore_env("CONTROLKEEL_HOME", previous_ck_home)
      File.rm_rf!(tmp_dir)
    end)

    %{tmp_dir: tmp_dir, home_dir: home_dir}
  end

  test "load_or_bootstrap creates a project binding in writable repos", %{tmp_dir: tmp_dir} do
    project_root = Path.join(tmp_dir, "project")
    File.mkdir_p!(project_root)

    assert {:ok, binding, session, :bootstrapped_project} =
             Local.load_or_bootstrap(project_root, %{"agent" => "codex"}, ephemeral_ok: true)

    assert binding["project_root"] ==
             Binding.bootstrap_summary(project_root)["project_root"]

    assert session.id == binding["session_id"]
    assert binding["bootstrap"]["mode"] == "project"
    assert File.exists?(Path.join(project_root, "controlkeel/project.json"))
    assert File.exists?(Path.join(project_root, "controlkeel/bin/controlkeel-mcp"))
    assert {:ok, _effective, :project} = Binding.read_effective(project_root)
  end

  test "load_or_bootstrap creates a default org and workspace for local projects", %{
    tmp_dir: tmp_dir
  } do
    project_root = Path.join(tmp_dir, "project-defaults")
    File.mkdir_p!(project_root)

    assert {:ok, binding, session, :bootstrapped_project} =
             Local.load_or_bootstrap(project_root, %{"agent" => "codex"}, ephemeral_ok: true)

    org = Accounts.get_org_by_slug("default-organization")
    workspace = Repo.get_by(Workspace, slug: "default-workspace")

    assert org
    assert workspace
    assert workspace.org_id == org.id
    assert session.workspace_id == workspace.id
    assert binding["org_id"] == org.id
    assert binding["workspace_id"] == workspace.id
  end

  test "a second project reuses the same default org and workspace", %{tmp_dir: tmp_dir} do
    project_a = Path.join(tmp_dir, "project-a")
    project_b = Path.join(tmp_dir, "project-b")
    File.mkdir_p!(project_a)
    File.mkdir_p!(project_b)

    assert {:ok, _binding_a, session_a, :bootstrapped_project} =
             Local.load_or_bootstrap(project_a, %{"agent" => "codex"}, ephemeral_ok: true)

    assert {:ok, _binding_b, session_b, :bootstrapped_project} =
             Local.load_or_bootstrap(project_b, %{"agent" => "codex"}, ephemeral_ok: true)

    org = Accounts.get_org_by_slug("default-organization")
    workspace = Repo.get_by(Workspace, slug: "default-workspace")

    assert workspace.org_id == org.id
    assert session_a.workspace_id == workspace.id
    assert session_b.workspace_id == workspace.id
    assert session_a.id != session_b.id
  end

  test "load_or_bootstrap falls back to an ephemeral binding when the repo is not writable", %{
    tmp_dir: tmp_dir
  } do
    project_root = Path.join(tmp_dir, "readonly-project")
    File.mkdir_p!(project_root)
    File.chmod!(project_root, 0o555)

    on_exit(fn ->
      File.chmod(project_root, 0o755)
    end)

    assert {:ok, binding, session, :bootstrapped_ephemeral} =
             Local.load_or_bootstrap(project_root, %{"agent" => "claude"}, ephemeral_ok: true)

    assert binding["project_root"] ==
             Binding.bootstrap_summary(project_root)["project_root"]

    assert session.id == binding["session_id"]
    assert binding["bootstrap"]["mode"] == "ephemeral"
    refute File.exists?(Path.join(project_root, "controlkeel/project.json"))
    assert {:ok, _effective, :ephemeral} = Binding.read_effective(project_root)
    assert File.exists?(Binding.ephemeral_path(project_root))
  end

  test "init and load_or_bootstrap refuse the home directory", %{home_dir: home_dir} do
    assert {:error, :home_directory_not_allowed} = Local.init(%{}, home_dir)
    assert {:error, :home_directory_not_allowed} = Local.load_or_bootstrap(home_dir)
    refute File.exists?(Path.join(home_dir, "controlkeel/project.json"))
  end

  test "subfolders of an initialized marker-less folder resolve back to the project root", %{
    tmp_dir: tmp_dir
  } do
    project_root = Path.join(tmp_dir, "markerless-init")
    subfolder = Path.join(project_root, "src/nested")
    File.mkdir_p!(subfolder)
    assert ControlKeel.Runtime.Defaults.project_database_path(project_root) == nil

    assert {:ok, _binding, :created} = Local.init(%{}, project_root)

    expected_root = ControlKeel.Project.Root.resolve(project_root)
    assert ControlKeel.Project.Root.resolve(subfolder) == expected_root
    assert {:ok, _binding, _session} = Local.load(subfolder)
    # Does not strand a marker-less init session in a new empty project DB
    assert ControlKeel.Runtime.Defaults.project_database_path(project_root) == nil

    # If a project DB file already exists, it is honored from subfolders too
    project_db = Path.join([expected_root, "controlkeel", "controlkeel.db"])
    File.write!(project_db, "")
    assert ControlKeel.Runtime.Defaults.project_database_path(subfolder) == project_db
  end

  test "a moved project keeps its session, and a copy starts its own", %{tmp_dir: tmp_dir} do
    original = Path.join(tmp_dir, "original")
    moved = Path.join(tmp_dir, "moved")
    copy = Path.join(tmp_dir, "copy")
    File.mkdir_p!(original)

    assert {:ok, binding, :created} = Local.init(%{}, original)

    binding
    |> Binding.update_attached_agent("codex_cli", %{"scope" => "project"})
    |> Binding.update_attached_agent("claude_code", %{"scope" => "local"})
    |> Binding.write(original)

    File.rename!(original, moved)
    # Something else may use the old path again; it is not this project.
    File.mkdir_p!(original)

    # JSON commands run by other tests turn logging down for the whole VM.
    level = Logger.level()
    Logger.configure(level: :warning)
    on_exit(fn -> Logger.configure(level: level) end)

    {{:ok, after_move, session}, log} =
      ExUnit.CaptureLog.with_log(fn -> Local.load(moved) end)

    assert log =~ "controlkeel attach codex-cli --scope project"
    assert log =~ ~r/controlkeel attach claude-code$/m
    root = ControlKeel.Project.Root.resolve(moved)
    assert session.id == binding["session_id"]
    assert after_move["project_root"] == root
    assert session.metadata["runtime_context"]["project_root"] == root
    assert Jason.decode!(File.read!(Binding.path(moved)))["project_root"] == root
    assert File.read!(Binding.mcp_wrapper_path(moved)) =~ root

    File.cp_r!(moved, copy)

    assert {:ok, copied, :created} = Local.init(%{}, copy)
    assert copied["session_id"] != session.id
    assert {:ok, _binding, still} = Local.load(moved)
    assert still.id == session.id
  end

  test "a new project has spent nothing", %{tmp_dir: tmp_dir} do
    root = Path.join(tmp_dir, "fresh")
    File.mkdir_p!(root)

    assert {:ok, _binding, session, _mode} = Local.load_or_bootstrap(root)
    assert session.spent_cents == 0
    assert session.budget_cents > 0
  end

  defp restore_env(key, nil), do: System.delete_env(key)
  defp restore_env(key, value), do: System.put_env(key, value)
end
