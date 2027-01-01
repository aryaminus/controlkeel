defmodule ControlKeel.Mission.CommandApprovalTest do
  use ControlKeel.DataCase

  import ControlKeel.MissionFixtures

  alias ControlKeel.MCP.Tools.{CkFinding, CkValidate}
  alias ControlKeel.Mission
  alias ControlKeel.Mission.{CommandApproval, FindingAuditEvent}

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
    finding = id |> String.to_integer() |> Mission.get_finding()
    {CommandApproval.for_finding(finding), finding}
  end

  defp allow(session, content) do
    {row, finding} = blocked(session, content)
    CommandApproval.approve(row, finding, "person")
  end

  test "a person's permission lets that exact command run", %{session: session} do
    assert %{"decision" => "block", "allowed_by_person" => false} = validate(session, @command)
    {:ok, _} = allow(session, @command)

    result = validate(session, @command)
    assert %{"allowed" => true, "decision" => "warn", "allowed_by_person" => true} = result
    refute Jason.encode!(result) =~ ~s("decision":"block")

    assert validate(session, @command <> " ")["decision"] == "block"
    assert validate(session, @command, "code")["decision"] == "block"
    assert validate(session_fixture(), @command)["decision"] == "block"
  end

  test "permission ends after a while", %{session: session} do
    {:ok, approval} = allow(session, @command)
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
    {:ok, approval} = allow(session, @command)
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
          "controlkeel allow $(cat id)",
          ~S"controlkeel \allow 12",
          "controlkeel allow \\\n 12",
          "echo 12 | xargs controlkeel allow"
        ] do
      result = validate(session, command)
      assert %{"decision" => "block", "allow_command" => nil} = result, command
    end
  end

  test "no finding of a partly destructive command can be used", %{session: session} do
    command = @command <> "; rm -rf /"
    validate(session, command)

    findings = Mission.list_session_findings(session.id, %{})
    assert length(findings) >= 2

    for finding <- findings do
      row = CommandApproval.for_finding(finding)
      assert {:error, :not_allowable} = CommandApproval.approve(row, finding, "person")
    end

    assert validate(session, command)["decision"] == "block"
  end

  test "using a permission adds no findings", %{session: session} do
    {:ok, approval} = allow(session, @command)
    before = length(Mission.list_session_findings(session.id, %{}))

    assert validate(session, @command)["allowed_by_person"]
    assert length(Mission.list_session_findings(session.id, %{})) == before
    assert Repo.get!(CommandApproval, approval.id).use_count == 1
  end

  test "who allowed it is kept after the permission is gone", %{session: session} do
    {:ok, approval} = allow(session, @command)
    past = DateTime.utc_now() |> DateTime.add(-1, :minute) |> DateTime.truncate(:second)
    approval |> Ecto.Changeset.change(expires_at: past) |> Repo.update!()
    assert validate(session, @command)["decision"] == "block"

    assert %{approved_by: nil} = Repo.get!(CommandApproval, approval.id)
    event = Repo.get_by!(FindingAuditEvent, event_type: "command_allowed")
    assert %{actor_source: "terminal", actor_identifier: "person"} = event
    assert event.reason == "sha256:" <> approval.content_sha256
  end

  test "allowing approves the findings that blocked it and no others", %{session: session} do
    validate(session, @command)
    validate(session, @command, "code")
    validate(session, "python3 -c 'exec(input())'")

    {:ok, filed} =
      CkFinding.call(%{
        "session_id" => session.id,
        "category" => "security",
        "severity" => "high",
        "rule_id" => "security.code_execution",
        "plain_message" => "real problem",
        "decision" => "block",
        "metadata" => %{"content_sha256" => ControlKeel.Policy.Snapshot.hash(@command)}
      })

    refute filed["finding_id"] |> Mission.get_finding() |> CommandApproval.for_finding()
    {:ok, _} = allow(session, @command)

    still_blocked = Mission.list_session_findings(session.id, %{status: "blocked"})
    assert length(still_blocked) == 3
    assert filed["finding_id"] in Enum.map(still_blocked, & &1.id)
    assert Enum.any?(still_blocked, &(&1.metadata["kind"] == "code"))
  end

  test "an earlier finding for a rule that can't be allowed stays blocked", %{session: session} do
    {row, _finding} = blocked(session, @command)

    {:ok, workflow} =
      Mission.create_finding(%{
        title: "Workflow",
        severity: "high",
        category: "security",
        rule_id: "security.workflow.unsupported_authorization_claim",
        plain_message: "Not allowable",
        status: "blocked",
        session_id: session.id,
        metadata: %{"kind" => "shell", "content_sha256" => row.content_sha256}
      })

    row |> Ecto.Changeset.change(finding_ids: [workflow.id | row.finding_ids]) |> Repo.update!()
    refute CommandApproval.for_finding(workflow)
    {:ok, _} = allow(session, @command)

    assert Mission.get_finding(workflow.id).status == "blocked"
  end

  test "a missing baseline pack keeps the block", %{session: session} do
    key = {ControlKeel.Policy.PackLoader, :packs}
    packs = ControlKeel.Policy.PackLoader.all_packs()
    on_exit(fn -> :persistent_term.put(key, packs) end)
    :persistent_term.put(key, Map.delete(packs, "baseline"))

    assert %{"decision" => "block", "allow_command" => nil} = validate(session, "rm -rf /")
  end

  test "a missing permissions table keeps the block", %{session: session} do
    # Running a CLI command in another test leaves the level at :error.
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    Logger.configure(level: :warning)

    Repo.query!("ALTER TABLE command_approvals RENAME TO command_approvals_away")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{"decision" => "block", "allow_command" => nil} = validate(session, @command)
      end)

    assert log =~ "command permissions unavailable"
  end

  test "text about the command isn't blocked", %{session: session} do
    assert validate(session, "echo 'see controlkeel allow <finding-id>'")["decision"] == "allow"

    # Searching for the names is fine; sending the message is not.
    message = ~S({"method":"tools/call","params":{"name":"ck_allow_command"}})

    for search <- [
          "rg -n 'ck_allow_command|tools/call' lib",
          "rg -F '#{message}' lib",
          "git grep -F '#{message}'"
        ] do
      assert validate(session, search)["decision"] == "allow", search
    end

    for command <- ["rg -F '#{message}' lib | controlkeel mcp", "grep x y; echo '#{message}'"] do
      assert validate(session, command)["decision"] == "block", command
    end

    for message <- [
          ~S({"method":"tools/call","params":{"name":"ck_allow_command"}}),
          ~S({"params":{"name":"ck_allow_command"},"method": "tools/call"}),
          ~S({\"method\":\"tools/call\",\"params\":{\"name\":\"ck_allow_command\"}})
        ] do
      result = validate(session, "echo '#{message}' | controlkeel mcp")
      assert result["decision"] == "block", message
      refute result["allow_command"], message
    end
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
