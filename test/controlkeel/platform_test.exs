defmodule ControlKeel.PlatformTest do
  use ControlKeel.DataCase

  import ControlKeel.MissionFixtures
  import ControlKeel.PlatformFixtures

  alias ControlKeel.Mission
  alias ControlKeel.Mission.SessionEvent
  alias ControlKeel.Platform
  alias ControlKeel.Repo
  alias ControlKeel.Scanner.FastPath

  setup do
    previous_renderer = Application.get_env(:controlkeel, :pdf_renderer)
    Application.put_env(:controlkeel, :pdf_renderer, ControlKeel.TestSupport.FakePdfRenderer)

    on_exit(fn ->
      if previous_renderer do
        Application.put_env(:controlkeel, :pdf_renderer, previous_renderer)
      else
        Application.delete_env(:controlkeel, :pdf_renderer)
      end
    end)

    :ok
  end

  test "creates, authenticates, and rotates service accounts" do
    workspace = workspace_fixture()

    %{service_account: account, token: token} =
      service_account_fixture(%{workspace_id: workspace.id})

    assert {:ok, authed} = Platform.authenticate_service_account(token)
    assert authed.id == account.id
    assert Platform.service_account_has_scope?(authed, "admin")

    assert {:ok, %{service_account: rotated, token: rotated_token}} =
             Platform.rotate_service_account(account.id)

    assert rotated.id == account.id
    assert {:error, :unauthorized} = Platform.authenticate_service_account(token)
    assert {:ok, _authed} = Platform.authenticate_service_account(rotated_token)
  end

  test "assignment listings split display from evaluation on disabled rows" do
    org = ControlKeel.AccountsFixtures.org_fixture()
    session = session_fixture(workspace: workspace_fixture(org_id: org.id))

    set_a = policy_set_fixture(%{name: "Enabled Set", org_id: org.id})
    set_b = policy_set_fixture(%{name: "Disabled Set", org_id: org.id})

    {:ok, _} = Platform.apply_policy_set(session.workspace_id, set_a.id, %{"precedence" => 10})
    {:ok, _} = Platform.apply_policy_set(session.workspace_id, set_b.id, %{"enabled" => false})

    evaluation_ids =
      session.workspace_id
      |> Platform.list_workspace_policy_sets()
      |> Enum.map(& &1.policy_set_id)

    assert evaluation_ids == [set_a.id]

    display_ids =
      session.workspace_id
      |> Platform.list_workspace_policy_assignments()
      |> Enum.map(&{&1.policy_set_id, &1.enabled})

    assert display_ids == [{set_a.id, true}, {set_b.id, false}]

    # Nil (all-workspace) listings follow the same split.
    assert Enum.any?(Platform.list_workspace_policy_sets(), &(&1.policy_set_id == set_b.id)) ==
             false

    assert Enum.any?(
             Platform.list_workspace_policy_assignments(),
             &(&1.policy_set_id == set_b.id)
           )
  end

  test "applied workspace policy sets participate in fast path scanning" do
    org = ControlKeel.AccountsFixtures.org_fixture()
    session = session_fixture(workspace: workspace_fixture(org_id: org.id))
    policy_set = policy_set_fixture(%{org_id: org.id})

    assert {:ok, _assignment} =
             Platform.apply_policy_set(session.workspace_id, policy_set.id, %{"precedence" => 10})

    result =
      FastPath.scan(%{
        "session_id" => session.id,
        "content" => "PAYROLL_EXPORT = true",
        "path" => "lib/payroll/export.ex",
        "kind" => "code"
      })

    assert result.decision == "block"
    assert Enum.any?(result.findings, &(&1.rule_id == "workspace.no_payroll_exports"))
  end

  test "policy sets are org-owned: listings are org-scoped and cross-org apply is rejected" do
    org = ControlKeel.AccountsFixtures.org_fixture()
    other_org = ControlKeel.AccountsFixtures.org_fixture()

    set = policy_set_fixture(%{org_id: org.id, name: "Org Search"})
    _foreign = policy_set_fixture(%{org_id: other_org.id, name: "Foreign Search"})

    assert Enum.map(Platform.list_policy_sets(org.id), & &1.id) == [set.id]
    # Legacy org-less rows are invisible until the deferred data backfill.
    assert Platform.list_policy_sets(nil) == []

    foreign_workspace = workspace_fixture(org_id: other_org.id)

    assert {:error, %Ecto.Changeset{} = changeset} =
             Platform.apply_policy_set(foreign_workspace.id, set.id, %{})

    assert {"must belong to the workspace's organization", _} = changeset.errors[:policy_set_id]

    assert Platform.list_org_policy_assignments(other_org.id) == []

    # Same-org workspaces share the org's sets.
    org_workspace = workspace_fixture(org_id: org.id)
    {:ok, _} = Platform.apply_policy_set(org_workspace.id, set.id, %{"precedence" => 3})

    assignments = Platform.list_org_policy_assignments(org.id)
    assert [%{policy_set_id: set_id, workspace: workspace}] = assignments
    assert set_id == set.id
    assert workspace.org_id == org.id
  end

  test "materializes task graph and supports claim/check/report flows" do
    session = session_fixture()

    _arch =
      task_fixture(%{
        session: session,
        status: "done",
        position: 1,
        metadata: %{"track" => "architecture"}
      })

    feature =
      task_fixture(%{
        session: session,
        status: "queued",
        position: 2,
        metadata: %{"track" => "feature"}
      })

    release =
      task_fixture(%{
        session: session,
        status: "queued",
        position: 3,
        metadata: %{"track" => "release"}
      })

    assert %{edges: edges} = Platform.ensure_session_graph(session.id)
    assert length(edges) == 3

    assert get_in(Platform.ensure_session_graph(session.id), [:decomposition, "strategy"]) ==
             "bounded_recursive_delivery_v1"

    assert {:ok, graph} = Platform.execute_session(session.id)
    assert feature.id in graph.ready_task_ids
    refute release.id in graph.ready_task_ids
    assert graph.decomposition["node_types"]["implement"] >= 1

    feature_summary = Enum.find(graph.tasks, &(&1.id == feature.id))
    release_edge = Enum.find(graph.edges, &(&1.to_task_id == release.id))

    assert feature_summary.decomposition["node_type"] == "implement"
    assert is_integer(feature_summary.decomposition["depth"])
    assert release_edge.decomposition["relation"] in ["sequence", "review_gate"]

    %{service_account: account} =
      service_account_fixture(%{
        workspace_id: session.workspace_id,
        scopes: "tasks:claim,tasks:report"
      })

    assert {:ok, task_run} =
             Platform.claim_task(feature.id, account, %{"external_ref" => "ci-123"})

    assert task_run.status == "in_progress"

    assert {:ok, checks} =
             Platform.record_task_checks(feature.id, account, [
               %{"check_type" => "tests", "status" => "passed", "summary" => "All green"}
             ])

    assert length(checks) == 1

    # Non-low risk_tier sessions require an approved, execution-ready plan
    # before completion (deploy_ready gate: planning continuity must align).
    plan_review =
      review_fixture(%{task: feature, session: session, plan_phase: "implementation_plan"})

    {:ok, _approved} =
      Mission.respond_review(plan_review.id, %{
        "decision" => "approved",
        "reviewed_by" => "test-operator"
      })

    assert {:ok, _task_run} =
             Platform.report_task(feature.id, account, %{
               "status" => "done",
               "output" => %{"artifact" => "build.tar.gz"}
             })

    assert Mission.get_task!(feature.id).status == "verified"

    assert {:ok, graph} = Platform.execute_session(session.id)
    assert release.id in graph.ready_task_ids
  end

  test "delivers signed webhook events and records deliveries" do
    workspace = workspace_fixture()
    bypass = Bypass.open()
    test_pid = self()

    _webhook =
      webhook_fixture(%{
        workspace_id: workspace.id,
        url: "http://localhost:#{bypass.port}/hooks",
        subscribed_events: "task.completed"
      })

    Bypass.expect_once(bypass, "POST", "/hooks", fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      send(
        test_pid,
        {:webhook_payload, Jason.decode!(body),
         Plug.Conn.get_req_header(conn, "x-controlkeel-signature")}
      )

      Plug.Conn.send_resp(conn, 200, "ok")
    end)

    assert :ok =
             Platform.emit_event(
               "task.completed",
               %{"workspace_id" => workspace.id, "session_id" => 1, "task_id" => 2},
               async: false
             )

    assert_receive {:webhook_payload, %{"task_id" => 2}, [signature]}, 1_000
    assert is_binary(signature)

    deliveries = Platform.list_deliveries(workspace.id)
    assert Enum.any?(deliveries, &(&1.event == "task.completed"))
  end

  test "a JSON reply is recorded and an error reply is retried, then marked failed" do
    reply = Jason.encode!(%{"received" => String.duplicate("e\u0301", 500)})

    for {status, expected, attempts} <- [{200, "delivered", 1}, {500, "failed", 3}] do
      workspace = workspace_fixture()
      bypass = Bypass.open()

      webhook_fixture(%{
        workspace_id: workspace.id,
        url: "http://localhost:#{bypass.port}/hooks",
        subscribed_events: "task.completed"
      })

      Bypass.expect(bypass, "POST", "/hooks", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(status, reply)
      end)

      Platform.emit_event("task.completed", %{"workspace_id" => workspace.id}, async: false)

      assert [delivery] = Platform.list_deliveries(workspace.id)
      assert delivery.status == expected
      assert delivery.response_code == status
      assert String.starts_with?(reply, delivery.response_body)
      assert length(String.codepoints(delivery.response_body)) == 255
      assert delivery.attempts == attempts
    end
  end

  test "exports audit logs and persists pdf export metadata" do
    session = session_fixture()
    _finding = finding_fixture(%{session: session})

    assert {:ok, %{export: json_export, payload: json_payload}} =
             Platform.export_audit_log(session.id, "json")

    assert json_export.format == "json"
    assert json_payload =~ "\"audit_log\""

    assert {:ok, %{export: csv_export, payload: csv_payload}} =
             Platform.export_audit_log(session.id, "csv")

    assert csv_export.format == "csv"
    assert csv_payload =~ "session_id,session_title"

    assert {:ok, %{export: pdf_export, payload: pdf_payload}} =
             Platform.export_audit_log(session.id, "pdf")

    assert pdf_export.format == "pdf"
    assert pdf_export.artifact_path_or_ref
    assert pdf_payload =~ "%PDF-FAKE"
  end

  test "export records an audit.exported timeline event and lists exports newest first" do
    session = session_fixture()
    _finding = finding_fixture(%{session: session})

    assert {:ok, %{export: json_export}} =
             Platform.export_audit_log(session.id, "json", actor: "cli")

    assert {:ok, %{export: csv_export}} = Platform.export_audit_log(session.id, "csv")

    event =
      Repo.one(
        from e in SessionEvent,
          where:
            e.session_id == ^session.id and e.event_type == "audit.exported" and
              e.payload["audit_export_id"] == ^json_export.id
      )

    assert event.actor == "cli"
    assert event.payload["format"] == "json"
    assert event.payload["checksum"] == json_export.checksum
    assert event.payload["audit_export_id"] == json_export.id

    exports = Platform.list_audit_exports(session.id)
    assert Enum.map(exports, & &1.id) == [csv_export.id, json_export.id]
    assert Enum.map(Platform.list_audit_exports(session.id, 1), & &1.id) == [csv_export.id]
  end
end
