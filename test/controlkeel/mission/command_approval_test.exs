defmodule ControlKeel.Mission.CommandApprovalTest do
  use ControlKeel.DataCase

  import ControlKeel.MissionFixtures

  alias ControlKeel.MCP.Tools.{CkFinding, CkValidate}
  alias ControlKeel.Mission
  alias ControlKeel.Mission.CommandApproval

  @command ~s|python3 -c 'exec(open("setup.py").read())'|

  setup do
    {:ok, session: session_fixture()}
  end

  defp validate(session, content, kind \\ "shell") do
    {:ok, result} =
      CkValidate.call(%{"content" => content, "kind" => kind, "session_id" => session.id})

    result
  end

  defp blocked(session, content) do
    "controlkeel allow " <> id = validate(session, content)["allow_command"]
    id |> String.to_integer() |> Mission.get_finding() |> CommandApproval.for_finding()
  end

  test "a person's permission lets that exact command run", %{session: session} do
    assert %{"decision" => "block", "allowed_by_person" => false} = validate(session, @command)
    {:ok, _} = session |> blocked(@command) |> CommandApproval.approve("person")

    result = validate(session, @command)
    assert %{"allowed" => true, "decision" => "warn", "allowed_by_person" => true} = result
    refute Jason.encode!(result) =~ ~s("decision":"block")

    assert validate(session, @command <> " ")["decision"] == "block"
    assert validate(session, @command, "code")["decision"] == "block"
    assert validate(session_fixture(), @command)["decision"] == "block"
  end

  test "permission ends after a while", %{session: session} do
    {:ok, approval} = session |> blocked(@command) |> CommandApproval.approve("person")
    past = DateTime.utc_now() |> DateTime.add(-1, :minute) |> DateTime.truncate(:second)
    approval |> Ecto.Changeset.change(expires_at: past) |> Repo.update!()

    assert validate(session, @command)["decision"] == "block"
  end

  test "approving the finding, as an agent can, isn't permission", %{session: session} do
    "controlkeel allow " <> id = validate(session, @command)["allow_command"]
    {:ok, _} = id |> String.to_integer() |> Mission.approve_finding()

    {:ok, _} =
      CkFinding.call(%{
        "session_id" => session.id,
        "category" => "security",
        "severity" => "critical",
        "rule_id" => "security.code_execution",
        "plain_message" => "fine",
        "decision" => "allow",
        "metadata" => %{"approved_at" => "now", "allowed_by_person" => true}
      })

    assert validate(session, @command)["decision"] == "block"
  end

  test "permission covers only the rules it was given for", %{session: session} do
    {:ok, approval} = session |> blocked(@command) |> CommandApproval.approve("person")
    approval |> Ecto.Changeset.change(rule_ids: ["secret.high_entropy_token"]) |> Repo.update!()

    assert validate(session, @command)["decision"] == "block"
  end

  test "destructive commands and self-approval can't be allowed", %{session: session} do
    for command <- [
          "rm -rf /",
          @command <> " && rm -rf /",
          "controlkeel allow 12",
          "echo allow | script -q /dev/null controlkeel allow 12",
          "env -u CLAUDECODE /usr/local/bin/controlkeel  allow 12",
          ~s(controlkeel allow "12"),
          ~s("controlkeel" "allow" $id),
          "controlkeel allow $(cat id)"
        ] do
      result = validate(session, command)
      assert %{"decision" => "block", "allow_command" => nil} = result, command
    end

    row =
      Repo.get_by!(CommandApproval, content_sha256: ControlKeel.Policy.Snapshot.hash("rm -rf /"))

    assert {:error, :not_allowable} = CommandApproval.approve(row, "person")
  end

  test "no finding of a partly destructive command can be used", %{session: session} do
    command = @command <> "; rm -rf /"
    validate(session, command)

    findings = Mission.list_session_findings(session.id, %{})
    assert length(findings) >= 2

    for finding <- findings do
      row = CommandApproval.for_finding(finding)
      assert {:error, :not_allowable} = CommandApproval.approve(row, "person")
    end

    assert validate(session, command)["decision"] == "block"
  end

  test "using a permission adds no findings", %{session: session} do
    {:ok, approval} = session |> blocked(@command) |> CommandApproval.approve("person")
    before = length(Mission.list_session_findings(session.id, %{}))

    assert validate(session, @command)["allowed_by_person"]
    assert length(Mission.list_session_findings(session.id, %{})) == before
    assert Repo.get!(CommandApproval, approval.id).use_count == 1
  end

  test "text about the command isn't blocked", %{session: session} do
    assert validate(session, "echo 'see controlkeel allow <finding-id>'")["decision"] == "allow"
  end

  test "the command text isn't stored", %{session: session} do
    refute session |> blocked(@command) |> inspect() =~ "setup.py"
  end

  test "the CLI refuses without a terminal", %{session: session} do
    "controlkeel allow " <> id = validate(session, @command)["allow_command"]

    assert {:error, message} =
             ControlKeel.CLI.Dispatch.Governance.run_command(
               %{command: :allow, args: [id]},
               File.cwd!()
             )

    assert message =~ "Only a person"
    assert validate(session, @command)["decision"] == "block"
  end
end
