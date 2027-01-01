defmodule ControlKeelWeb.ApiServiceAccountLimitsTest do
  @moduledoc "What a service account may not do inside its own workspace."
  use ControlKeelWeb.ConnCase

  import ControlKeel.MissionFixtures
  import ControlKeel.PlatformFixtures

  alias ControlKeel.Benchmark
  alias ControlKeel.Platform

  defp as_account(token), do: put_req_header(build_conn(), "authorization", "Bearer #{token}")

  defp account(workspace_id, scopes),
    do: service_account_fixture(%{workspace_id: workspace_id, scopes: scopes})

  describe "granting scopes" do
    setup do
      workspace = workspace_fixture()
      %{token: token} = account(workspace.id, "service_accounts:write tasks:read")
      {:ok, workspace: workspace, token: token}
    end

    test "cannot create an account with scopes it lacks", %{workspace: workspace, token: token} do
      path = "/api/v1/workspaces/#{workspace.id}/service-accounts"

      for scopes <- [["admin"], ["*"], ["tasks:read", "tasks:execute"], "tasks:read,admin"] do
        assert token
               |> as_account()
               |> post(path, %{name: "wider", scopes: scopes})
               |> json_response(403)
      end

      assert %{"service_account" => %{"scopes" => ["tasks:read"]}} =
               token
               |> as_account()
               |> post(path, %{name: "same", scopes: ["tasks:read"]})
               |> json_response(201)

      # A local caller is not limited.
      assert build_conn() |> post(path, %{name: "any", scopes: ["admin"]}) |> json_response(201)
    end

    test "cannot take over a wider account by rotating it", %{workspace: workspace, token: token} do
      %{service_account: admin, token: admin_token} = account(workspace.id, "admin")
      %{service_account: narrow} = account(workspace.id, "tasks:read")

      assert token
             |> as_account()
             |> post("/api/v1/service-accounts/#{admin.id}/rotate")
             |> json_response(403)

      assert {:ok, _} = Platform.authenticate_service_account(admin_token)

      assert %{"token" => _} =
               token
               |> as_account()
               |> post("/api/v1/service-accounts/#{narrow.id}/rotate")
               |> json_response(200)
    end
  end

  test "cannot skip or talk down the budget when claiming a task" do
    session = session_fixture(budget_cents: 100, daily_budget_cents: 100, spent_cents: 100)
    task = task_fixture(%{session: session, status: "ready", estimated_cost_cents: 50})
    %{token: token} = account(session.workspace_id, "tasks:claim")
    path = "/api/v1/tasks/#{task.id}/claim"

    for params <- [
          %{},
          %{skip_budget_check: true},
          %{allow_budget_exhausted: true},
          %{force: true},
          %{estimated_cost_cents: 0},
          %{provider: "ollama"}
        ] do
      assert %{"error" => "budget_exhausted"} =
               token |> as_account() |> post(path, params) |> json_response(422)
    end

    # A local caller still can.
    assert build_conn() |> post(path, %{force: true}) |> json_response(200)
  end

  test "every workspace-wide read needs its scope" do
    workspace = workspace_fixture()
    %{token: none} = account(workspace.id, "tasks:claim")

    for {path, scope} <- [
          {"/api/v1/sessions", "sessions:read"},
          {"/api/v1/improvement", "sessions:read"},
          {"/api/v1/findings", "findings:read"},
          {"/api/v1/proofs", "proofs:read"},
          {"/api/v1/benchmarks", "proofs:read"},
          {"/api/v1/budget", "budget:read"},
          {"/api/v1/memory/search?q=x", "memory:read"}
        ] do
      assert none |> as_account() |> get(path) |> json_response(403)

      %{token: reader} = account(workspace.id, scope)
      assert reader |> as_account() |> get(path) |> json_response(200)
    end

    for path <- ["/api/v1/benchmarks/runs", "/api/v1/benchmarks/runs/1/import"] do
      assert none |> as_account() |> post(path, %{subject: "x"}) |> json_response(403)
    end
  end

  test "benchmark results of another workspace are never returned" do
    {:ok, run} =
      Benchmark.run_suite(%{
        "suite" => "vibe_failures_v1",
        "subjects" => "controlkeel_validate",
        "baseline_subject" => "controlkeel_validate",
        "workspace_id" => workspace_fixture().id
      })

    %{token: token} = account(workspace_fixture().id, "sessions:read proofs:read")

    improvement = token |> as_account() |> get("/api/v1/improvement") |> json_response(200)
    assert %{"total_runs" => 0, "latest_run" => nil} = improvement["benchmark_summary"]

    assert %{"runs" => []} =
             token |> as_account() |> get("/api/v1/benchmarks") |> json_response(200)

    assert token |> as_account() |> get("/api/v1/benchmarks/runs/#{run.id}") |> json_response(404)

    # The local user sees everything.
    assert build_conn() |> get("/api/v1/benchmarks/runs/#{run.id}") |> json_response(200)
  end

  test "validating against a session needs access to that session" do
    session = session_fixture()
    foreign = session_fixture()
    %{token: token} = account(session.workspace_id, "validate:run")
    body = &%{content: "x = 1", kind: "code", session_id: &1}

    assert token
           |> as_account()
           |> post("/api/v1/validate", body.(session.id))
           |> json_response(200)

    assert token
           |> as_account()
           |> post("/api/v1/validate", body.(foreign.id))
           |> json_response(404)
  end

  test "a service account can't raise a session's budget past its workspace's" do
    create = fn limit, asked ->
      workspace = workspace_fixture(%{budget_cents: limit})
      %{token: token} = account(workspace.id, "sessions:write")

      attrs = %{
        workspace_id: workspace.id,
        title: "t",
        objective: "o",
        risk_tier: "high",
        status: "in_progress",
        execution_brief: %{}
      }

      %{"session" => %{"id" => id}} =
        token
        |> as_account()
        |> post("/api/v1/sessions", Map.merge(attrs, asked))
        |> json_response(201)

      session = ControlKeel.Mission.get_session(id)
      {session.budget_cents, session.daily_budget_cents, session.spent_cents}
    end

    # 0 means no limit, so it counts as asking for more.
    for asked <- [9_999_999, 0, -5, "x"] do
      assert create.(500, %{budget_cents: asked, daily_budget_cents: asked, spent_cents: -900}) ==
               {500, 500, 0}
    end

    assert create.(500, %{budget_cents: 200, daily_budget_cents: 100}) == {200, 100, 0}
    assert create.(0, %{budget_cents: 700, daily_budget_cents: 700}) == {700, 700, 0}
  end
end
