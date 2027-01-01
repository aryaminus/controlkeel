defmodule ControlKeel.CLI.JsonFlagParityTest do
  use ControlKeel.DataCase

  alias ControlKeel.CLI
  alias ControlKeel.CLI.Catalog

  import ControlKeel.MissionFixtures

  # Every command whose parser accepts --json must honor it: with json: true
  # the dispatch must produce JSON-parseable output (not human text).
  # Commands pinned here previously parsed --json and silently ignored it.

  defp json_output!(parsed, project_root) do
    output =
      ExUnit.CaptureIO.capture_io(fn ->
        send(self(), {:exit_code, CLI.execute(parsed, project_root: project_root)})
      end)

    assert_received {:exit_code, code}
    assert code == 0, output

    assert {:ok, _} = Jason.decode(output),
           "expected JSON output, got: #{inspect(String.slice(output, 0, 200))}"

    output
  end

  describe "outcome commands honor --json" do
    test "outcome leaderboard --json" do
      {:ok, parsed} = CLI.parse(["outcome", "leaderboard", "--json"])
      assert Keyword.get(parsed.options, :json) == true
      json_output!(parsed, File.cwd!())
    end

    test "outcome score --json" do
      {:ok, parsed} = CLI.parse(["outcome", "score", "nobody", "--json"])
      json_output!(parsed, File.cwd!())
    end

    test "outcome record --json" do
      session = session_fixture()

      {:ok, parsed} =
        CLI.parse(["outcome", "record", to_string(session.id), "test_pass", "--json"])

      output = json_output!(parsed, File.cwd!())
      assert output =~ "test_pass"
    end
  end

  test "an audit log asked for as CSV stays CSV with --json" do
    session = session_fixture()

    print = fn flags ->
      {:ok, parsed} = CLI.parse(["audit-log", to_string(session.id), "--format", "csv" | flags])
      ExUnit.CaptureIO.capture_io(fn -> CLI.execute(parsed, project_root: File.cwd!()) end)
    end

    header = fn output -> output |> String.split("\n") |> hd() end

    assert header.(print.(["--json"])) == header.(print.([]))
    refute print.(["--json"]) =~ ~s("status")
  end

  describe "session/sandbox commands honor --json" do
    test "session list --json" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "ck-json-parity-#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      {:ok, _binding, :created} = ControlKeel.Project.Local.init(%{}, tmp_dir)
      {:ok, parsed} = CLI.parse(["session", "list", "--json"])
      output = json_output!(parsed, tmp_dir)
      assert output =~ "sessions"
    end

    test "sandbox status --json" do
      {:ok, parsed} = CLI.parse(["sandbox", "status", "--json"])
      output = json_output!(parsed, File.cwd!())
      assert output =~ "sandbox"
    end
  end

  describe "every command" do
    setup do
      tmp_dir = Path.join(System.tmp_dir!(), "ck-json-all-#{System.unique_integer([:positive])}")
      project = Path.join(tmp_dir, "project")
      File.mkdir_p!(project)

      previous = System.get_env("CONTROLKEEL_HOME")
      System.put_env("CONTROLKEEL_HOME", Path.join(tmp_dir, "home"))

      on_exit(fn ->
        if previous,
          do: System.put_env("CONTROLKEEL_HOME", previous),
          else: System.delete_env("CONTROLKEEL_HOME")

        File.rm_rf!(tmp_dir)
      end)

      {:ok, project: project}
    end

    test "the catalog lists json exactly when the parser accepts --json" do
      mismatched =
        for entry <- Catalog.all(),
            accepts? = accepts_json?(entry),
            accepts? != :json in entry.outputs,
            do: entry.path

      assert mismatched == []
    end

    # Left out because they write outside the temporary project, use the network, or
    # start another program.
    @not_run ~w(attach detach init setup bootstrap update logout skills_install plugin_install
                registry_sync_acp review_plan_open cloud_sync_push cloud_sync_pull
                run_task run_session)a

    test "--json prints one JSON document with a status", %{project: project} do
      {:ok, _binding, :created} = ControlKeel.Project.Local.init(%{}, project)

      for entry <- Catalog.all(), :json in entry.outputs, entry.command not in @not_run do
        {:ok, parsed} = parse_json(entry)

        output =
          ExUnit.CaptureIO.capture_io(fn -> CLI.execute(parsed, project_root: project) end)

        assert {:ok, %{} = decoded} = Jason.decode(output),
               "#{entry.path} --json printed: #{String.slice(output, 0, 300)}"

        # An exported session is a file format, so it is printed without an envelope.
        if entry.command != :obs_export do
          assert decoded["status"] == "error" or Map.has_key?(decoded, "data"), entry.path
        end
      end
    end

    test "text from a command without structured data is wrapped" do
      parsed = %{command: :attach, options: [json: true], args: ["cursor"]}

      assert [line] = CLI.maybe_wrap_success_envelope(parsed, ["Attached.", "Restart\nnow."])

      assert %{"status" => "ok", "data" => %{"lines" => ["Attached.", "Restart", "now."]}} =
               Jason.decode!(line)

      assert ["Attached."] =
               CLI.maybe_wrap_success_envelope(%{parsed | options: []}, ["Attached."])
    end

    test "a failed check keeps its exit code and adds its details", %{project: project} do
      {:ok, parsed} = CLI.parse(["cloud", "doctor", "--json"])
      previous = Application.get_env(:controlkeel, :runtime_mode)
      Application.put_env(:controlkeel, :runtime_mode, :cloud)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:controlkeel, :runtime_mode, previous),
          else: Application.delete_env(:controlkeel, :runtime_mode)
      end)

      output =
        ExUnit.CaptureIO.capture_io(fn ->
          assert 1 == CLI.execute(parsed, project_root: project)
        end)

      assert %{"status" => "error", "details" => %{"ok" => false, "checks" => [_ | _]}} =
               Jason.decode!(output)
    end

    test "webhook output never includes the secret", %{project: project} do
      workspace = workspace_fixture()

      for argv <- [
            ~w(webhook create --name ops --url https://example.com/hook --secret hush-hush),
            ~w(webhook list)
          ] do
        {:ok, parsed} = CLI.parse(argv ++ ["--workspace-id", "#{workspace.id}", "--json"])
        output = json_output!(parsed, project)
        assert output =~ "https://example.com/hook"
        refute output =~ "hush-hush"
      end
    end
  end

  describe "commands that create or list records" do
    setup do
      previous = Application.get_env(:controlkeel, :runtime_mode)
      Application.put_env(:controlkeel, :runtime_mode, :cloud)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:controlkeel, :runtime_mode, previous),
          else: Application.delete_env(:controlkeel, :runtime_mode)
      end)
    end

    test "org and workspace administration returns fields" do
      # No --default-workspace flag: JSON mode must not stop to ask.
      org = data!(~w(org create --name Acme --slug acme))
      assert %{"slug" => "acme", "default_workspace" => %{"id" => workspace_id}} = org

      assert %{"org" => "acme", "slug" => "ops"} =
               data!(~w(workspace create --org acme --name Ops --slug ops))

      assert %{"budget_cents" => 500} = data!(~w(org budget set acme --cents 500))
      assert %{"budget_cents" => 500, "over_cap" => false} = data!(~w(org budget show acme))

      assert %{"invitation_token" => token} = data!(~w(org invite acme --email a@example.com))
      members = data!(~w(org members acme))
      assert %{"members" => [%{"email" => "a@example.com", "role" => "member"}]} = members
      refute inspect(members) =~ token

      assert %{"id" => policy_set_id, "rule_count" => 0} =
               data!(["policy-set", "create", "--org-id", "#{org["id"]}", "--name", "base"])

      assert %{"policy_set_id" => ^policy_set_id} =
               data!(["policy-set", "apply", "#{workspace_id}", "#{policy_set_id}"])

      assert %{"policy_sets" => [_], "assignments" => [%{"precedence" => 100}]} =
               data!(["policy-set", "list", "--workspace-id", "#{workspace_id}"])
    end

    test "a service account token is shown only when it is created or rotated" do
      workspace = workspace_fixture()
      at = ["--workspace-id", "#{workspace.id}"]

      assert %{"id" => id, "token" => token} =
               data!(
                 ["service-account", "create", "--name", "ci", "--scopes", "tasks:read"] ++ at
               )

      listed = data!(["service-account", "list"] ++ at)
      assert %{"service_accounts" => [%{"id" => ^id, "scopes" => ["tasks:read"]}]} = listed
      refute inspect(listed) =~ token

      assert %{"token" => rotated} = data!(["service-account", "rotate", "#{id}"])
      assert rotated != token
      revoked = data!(["service-account", "revoke", "#{id}"])
      assert %{"status" => "revoked"} = revoked
      refute Map.has_key?(revoked, "token")
    end

    test "github bindings return fields" do
      repo = ["--workspace-id", "#{workspace_fixture().id}", "--owner", "acme", "--repo", "app"]
      assert %{"owner" => "acme", "repo" => "app"} = data!(["govern", "bind", "github"] ++ repo)

      assert %{"repos" => [%{"repo" => "app"}]} =
               data!(["govern", "list", "github"] ++ Enum.take(repo, 2))

      assert %{"repo" => "app"} = data!(["govern", "unbind", "github"] ++ repo)
    end

    test "task runs return ids and statuses" do
      Application.put_env(:controlkeel, :runtime_mode, :local)
      project = Path.join(System.tmp_dir!(), "ck-json-run-#{System.unique_integer([:positive])}")
      File.mkdir_p!(project)
      on_exit(fn -> File.rm_rf!(project) end)
      {:ok, binding, :created} = ControlKeel.Project.Local.init(%{}, project)

      session = ControlKeel.Mission.get_session(binding["session_id"])
      task = task_fixture(%{session: session, status: "ready"})

      assert %{"run_id" => run_id, "status" => "in_progress"} =
               data!(["task", "claim", "#{task.id}"], project)

      assert %{"run_id" => ^run_id} =
               data!(["task", "heartbeat", "#{task.id}", "--progress", "50"], project)

      assert %{"run_id" => ^run_id, "status" => "failed"} =
               data!(["task", "report", "#{task.id}", "--status", "failed"], project)
    end
  end

  defp data!(argv, project_root \\ File.cwd!()) do
    {:ok, parsed} = CLI.parse(argv ++ ["--json"])
    parsed |> json_output!(project_root) |> Jason.decode!() |> Map.fetch!("data")
  end

  defp accepts_json?(entry) do
    case parse_json(entry) do
      {:ok, parsed} -> parsed.options[:json] == true
      {:error, _message} -> false
    end
  end

  defp parse_json(entry) do
    argv =
      entry.path
      |> String.split(" ")
      |> Enum.flat_map(fn
        "<agent>" -> ["claude-code"]
        "<host>" -> ["claude"]
        "<stack>" -> ["phoenix"]
        "<" <> _ -> ["1"]
        "[" <> _ -> []
        token -> [token]
      end)

    argv = if argv == ["provider", "default"], do: argv ++ ["openai"], else: argv

    CLI.parse(argv ++ ["--json"])
  end
end
