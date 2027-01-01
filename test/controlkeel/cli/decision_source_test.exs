defmodule ControlKeel.CLI.DecisionSourceTest do
  use ControlKeel.DataCase, async: false

  import ControlKeel.MissionFixtures

  alias ControlKeel.Accounts.ReviewAuditEvent
  alias ControlKeel.CLI
  alias ControlKeel.Mission.FindingAuditEvent

  # Outside the repository: from inside it, the CLI would pick the repository.
  setup do
    root = Path.join(System.tmp_dir!(), "ck-decision-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  # Tests have no terminal, like an agent.
  test "a review decided without a terminal is recorded as relayed, whoever it names",
       %{root: root} do
    review = review_fixture()

    {:ok, parsed} =
      CLI.parse(
        ["review", "plan", "respond", "#{review.id}", "--decision", "approved"] ++
          ["--reviewed-by", "human"]
      )

    ExUnit.CaptureIO.capture_io(fn -> assert CLI.execute(parsed, project_root: root) == 0 end)

    assert [%{actor_source: "relayed", actor_identifier: "human"}] =
             Repo.all(from e in ReviewAuditEvent, where: e.event_type == "approved")
  end

  test "so is an approved finding", %{root: root} do
    {:ok, _binding, :created} = ControlKeel.Project.Local.init(%{}, root)
    {:ok, _binding, session} = ControlKeel.Project.Local.load(root)
    finding = finding_fixture(%{session: session})
    {:ok, parsed} = CLI.parse(["approve", "#{finding.id}"])

    ExUnit.CaptureIO.capture_io(fn -> assert CLI.execute(parsed, project_root: root) == 0 end)

    assert [%{actor_source: "relayed"}] =
             Repo.all(from e in FindingAuditEvent, where: e.finding_id == ^finding.id)
  end
end
