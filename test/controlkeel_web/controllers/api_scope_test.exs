defmodule ControlKeelWeb.ApiScopeTest do
  @moduledoc """
  Workspace-boundary regression tests for the /api/v1 endpoints.

  These verify that a service account belonging to workspace A cannot enumerate
  workspace B's sessions, findings, or proofs — even when both workspaces exist
  on the same database node.

  Closes finding CK-CLOUD-TENANT-001 (partial — covers the three list endpoints).
  """

  use ControlKeelWeb.ConnCase

  alias ControlKeel.Mission
  alias ControlKeel.Memory
  alias ControlKeel.Platform

  defp workspace!(seed) do
    {:ok, ws} =
      Mission.create_workspace(%{
        name: "Scope-#{seed}",
        slug: "scope-#{seed}-#{System.unique_integer([:positive])}",
        industry: "software",
        agent: "claude-code",
        budget_cents: 5_000,
        compliance_profile: "baseline",
        status: "active"
      })

    ws
  end

  defp service_account!(ws) do
    {:ok, %{service_account: _sa, token: token}} =
      Platform.create_service_account(ws.id, %{
        "name" => "test-sa-#{ws.id}",
        "scopes" =>
          "sessions:read sessions:write tasks:execute findings:read findings:write proofs:read reviews:read reviews:write budget:read memory:read memory:write",
        "kind" => "api"
      })

    token
  end

  defp memory!(session, title) do
    {:ok, record} =
      Memory.record(%{
        workspace_id: session.workspace_id,
        session_id: session.id,
        record_type: "decision",
        title: title,
        summary: title,
        source_type: "scope-test",
        source_id: "#{title}-#{System.unique_integer([:positive])}"
      })

    record
  end

  defp session!(ws, title) do
    {:ok, s} =
      Mission.create_session(%{
        title: title,
        objective: "scope test",
        risk_tier: "low",
        budget_cents: 1_000,
        daily_budget_cents: 500,
        workspace_id: ws.id
      })

    s
  end

  defp finding!(session) do
    {:ok, f} =
      Mission.create_finding(%{
        session_id: session.id,
        title: "scope finding",
        severity: "low",
        category: "completeness",
        rule_id: "CK-SCOPE-TEST-001",
        plain_message: "test",
        status: "open",
        metadata: %{}
      })

    f
  end

  defp task!(session, title \\ "scope task") do
    {:ok, task} =
      Mission.create_task(%{
        session_id: session.id,
        title: title,
        validation_gate: "test gate",
        status: "queued",
        position: 1,
        estimated_cost_cents: 1
      })

    task
  end

  defp review!(session, task) do
    {:ok, review} =
      Mission.submit_review(%{
        "session_id" => session.id,
        "task_id" => task.id,
        "review_type" => "plan",
        "title" => "Scoped review",
        "submission_body" => "Review me"
      })

    review
  end

  defp auth_header(token), do: {"authorization", "Bearer #{token}"}

  describe "decisions reserved for people" do
    setup do
      ws = workspace!("human-only")
      session = session!(ws, "Human only")
      {:ok, session: session, token: service_account!(ws)}
    end

    defp as_agent(token), do: put_req_header(build_conn(), "authorization", "Bearer #{token}")

    test "a service account cannot approve a review", %{session: session, token: token} do
      review = review!(session, task!(session))

      assert token
             |> as_agent()
             |> post("/api/v1/reviews/#{review.id}/respond", %{
               decision: "approved",
               reviewed_by: "alice"
             })
             |> json_response(403)

      assert Mission.get_review(review.id).status == "pending"
    end

    test "a service account cannot approve or reject a finding, but can escalate it", %{
      session: session,
      token: token
    } do
      finding = finding!(session)

      for action <- ~w(approve reject) do
        assert token
               |> as_agent()
               |> post("/api/v1/findings/#{finding.id}/action", %{action: action})
               |> json_response(403)
      end

      assert Mission.get_finding(finding.id).status == finding.status

      assert token
             |> as_agent()
             |> post("/api/v1/findings/#{finding.id}/action", %{action: "escalate"})
             |> json_response(200)
    end

    test "updating a task cannot skip completion checks or open the review gate", %{
      session: session,
      token: token
    } do
      task = task!(session)
      finding!(session)

      assert token
             |> as_agent()
             |> patch("/api/v1/tasks/#{task.id}", %{status: "done"})
             |> json_response(409)

      refute Mission.get_task(task.id).status == "done"

      assert token
             |> as_agent()
             |> patch("/api/v1/tasks/#{task.id}", %{
               metadata: %{note: "kept", review_gate: %{execution_ready: true}}
             })
             |> json_response(200)

      metadata = Mission.get_task(task.id).metadata
      assert metadata["note"] == "kept"
      assert metadata["review_gate"] == (task.metadata || %{})["review_gate"]
    end
  end

  test "a webhook can only be replayed from its own workspace" do
    owner = workspace!("hook-owner")
    other = workspace!("hook-other")

    {:ok, webhook} =
      Platform.create_webhook(owner.id, %{
        "name" => "hook",
        "url" => "https://example.com/hook",
        "subscribed_events" => ["finding.created"]
      })

    assert {:error, :not_found} = Platform.replay_webhook(webhook.id, other.id)
  end

  test "an oversized body is refused instead of buffered" do
    body = ~s({"a":") <> String.duplicate("x", 33_000_000) <> ~s("})

    assert_raise Plug.Parsers.RequestTooLargeError, fn ->
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> post("/oauth/token", body)
    end
  end

  describe "task lifecycle authorization" do
    for action <- ~w(complete pause resume) do
      test "#{action} rejects another workspace and malformed IDs" do
        ws_a = workspace!("task-a")
        ws_b = workspace!("task-b")
        task = task!(session!(ws_b, "Other workspace"))
        token = service_account!(ws_a)

        conn = build_conn() |> put_req_header("authorization", "Bearer #{token}")
        assert conn |> post("/api/v1/tasks/#{task.id}/#{unquote(action)}") |> json_response(404)
        assert Mission.get_task(task.id).status == task.status

        conn = build_conn() |> put_req_header("authorization", "Bearer #{token}")
        assert conn |> post("/api/v1/tasks/not-an-id/#{unquote(action)}") |> json_response(404)
      end
    end
  end

  test "context is restricted to the service account workspace and requires a session" do
    ws_a = workspace!("context-a")
    ws_b = workspace!("context-b")
    session_a = session!(ws_a, "Allowed context")
    session_b = session!(ws_b, "Other context")
    token = service_account!(ws_a)

    conn = build_conn() |> put_req_header("authorization", "Bearer #{token}")
    assert conn |> get("/api/v1/context", %{session_id: session_b.id}) |> json_response(404)

    conn = build_conn() |> put_req_header("authorization", "Bearer #{token}")
    assert conn |> get("/api/v1/context") |> json_response(403)

    conn = build_conn() |> put_req_header("authorization", "Bearer #{token}")

    assert conn
           |> get("/api/v1/context", %{session_id: "999999999999999999999999999999"})
           |> json_response(404)

    conn = build_conn() |> put_req_header("authorization", "Bearer #{token}")
    assert conn |> get("/api/v1/context", %{session_id: session_a.id}) |> json_response(200)
  end

  test "review creation cannot infer another workspace from runtime metadata" do
    ws_a = workspace!("review-a")
    ws_b = workspace!("review-b")
    session_a = session!(ws_a, "Allowed review")
    task_b = task!(session!(ws_b, "Other review"))
    token = service_account!(ws_a)

    attrs = %{
      title: "Review",
      submission_body: "Review this",
      metadata: %{runtime_context: %{task_id: task_b.id}}
    }

    conn = build_conn() |> put_req_header("authorization", "Bearer #{token}")
    assert conn |> post("/api/v1/reviews", attrs) |> json_response(403)

    conn = build_conn() |> put_req_header("authorization", "Bearer #{token}")

    response =
      conn
      |> post("/api/v1/reviews", Map.put(attrs, :session_id, session_a.id))
      |> json_response(201)

    assert response["review"]["session_id"] == session_a.id
    assert response["review"]["task_id"] == nil
  end

  test "malformed finding IDs return not found" do
    ws = workspace!("finding-invalid")
    token = service_account!(ws)
    conn = build_conn() |> put_req_header("authorization", "Bearer #{token}")

    assert conn
           |> post("/api/v1/findings/not-an-id/action", %{action: "approve"})
           |> json_response(404)
  end

  test "malformed numeric path IDs return not found" do
    ws = workspace!("invalid-ids")
    token = service_account!(ws)

    for {method, path} <- [
          {:get, "/api/v1/sessions/not-an-id"},
          {:get, "/api/v1/sessions/99999999999999999999999999999999999"},
          {:get, "/api/v1/workspaces/not-an-id/service-accounts"},
          {:post, "/api/v1/sessions/not-an-id/tasks"},
          {:post, "/api/v1/workspaces/1/policy-sets/not-an-id/apply"}
        ] do
      conn = build_conn() |> put_req_header("authorization", "Bearer #{token}")
      assert conn |> dispatch(@endpoint, method, path, %{}) |> json_response(404)
    end
  end

  test "hosted service accounts cannot access server filesystem operations" do
    ws = workspace!("local-actions")
    token = service_account!(ws)
    previous_mode = System.get_env("CONTROLKEEL_RUNTIME_MODE")
    System.put_env("CONTROLKEEL_RUNTIME_MODE", "cloud")

    on_exit(fn ->
      if previous_mode,
        do: System.put_env("CONTROLKEEL_RUNTIME_MODE", previous_mode),
        else: System.delete_env("CONTROLKEEL_RUNTIME_MODE")
    end)

    for mode <- ["cloud", "self_hosted"] do
      System.put_env("CONTROLKEEL_RUNTIME_MODE", mode)
      conn = build_conn() |> put_req_header("authorization", "Bearer #{token}")
      assert conn |> get("/api/v1/sessions") |> json_response(200)
    end

    System.put_env("CONTROLKEEL_RUNTIME_MODE", "cloud")

    for {method, path} <- [
          {:post, "/api/v1/bootstrap"},
          {:post, "/api/v1/providers/default"},
          {:post, "/api/v1/review/diff"},
          {:post, "/api/v1/review/pr"},
          {:post, "/api/v1/governance/install/github"},
          {:post, "/api/v1/tasks/1/run"},
          {:post, "/api/v1/sessions/1/run"},
          {:post, "/api/v1/skills/export"},
          {:post, "/api/v1/skills/install"},
          {:post, "/api/v1/skills/prune-duplicates"},
          {:get, "/api/v1/skills"},
          {:get, "/api/v1/providers/status"}
        ] do
      conn = build_conn() |> put_req_header("authorization", "Bearer #{token}")

      assert conn
             |> dispatch(@endpoint, method, path, %{project_root: "/tmp"})
             |> json_response(403)
    end
  end

  describe "GET /api/v1/sessions (list_sessions)" do
    test "service account for workspace A does not see workspace B sessions", %{conn: conn} do
      ws_a = workspace!("a")
      ws_b = workspace!("b")

      _session_b = session!(ws_b, "Workspace B Session")
      token_a = service_account!(ws_a)

      resp =
        conn
        |> put_req_header(elem(auth_header(token_a), 0), elem(auth_header(token_a), 1))
        |> get("/api/v1/sessions")
        |> json_response(200)

      session_titles = Enum.map(resp["sessions"], & &1["title"])
      refute "Workspace B Session" in session_titles
    end

    test "service account for workspace A sees only workspace A sessions", %{conn: conn} do
      ws_a = workspace!("a2")
      ws_b = workspace!("b2")

      _session_a = session!(ws_a, "Workspace A Session")
      _session_b = session!(ws_b, "Workspace B Session")
      token_a = service_account!(ws_a)

      resp =
        conn
        |> put_req_header(elem(auth_header(token_a), 0), elem(auth_header(token_a), 1))
        |> get("/api/v1/sessions")
        |> json_response(200)

      session_titles = Enum.map(resp["sessions"], & &1["title"])
      assert "Workspace A Session" in session_titles
      refute "Workspace B Session" in session_titles
    end
  end

  describe "GET /api/v1/findings (list_findings)" do
    test "service account for workspace A does not see workspace B findings", %{conn: conn} do
      ws_a = workspace!("fa")
      ws_b = workspace!("fb")

      sess_b = session!(ws_b, "B session for findings")
      _finding_b = finding!(sess_b)

      token_a = service_account!(ws_a)

      resp =
        conn
        |> put_req_header(elem(auth_header(token_a), 0), elem(auth_header(token_a), 1))
        |> get("/api/v1/findings")
        |> json_response(200)

      finding_rule_ids = Enum.map(resp["findings"], & &1["rule_id"])
      refute "CK-SCOPE-TEST-001" in finding_rule_ids
    end

    test "service account for workspace A sees workspace A findings but not workspace B", %{
      conn: conn
    } do
      ws_a = workspace!("fa2")
      ws_b = workspace!("fb2")

      sess_a = session!(ws_a, "A session for findings")
      sess_b = session!(ws_b, "B session for findings")

      {:ok, _fa} =
        Mission.create_finding(%{
          session_id: sess_a.id,
          title: "ws-a finding",
          severity: "low",
          category: "completeness",
          rule_id: "CK-SCOPE-TEST-A-ONLY",
          plain_message: "workspace A",
          status: "open",
          metadata: %{}
        })

      {:ok, _fb} =
        Mission.create_finding(%{
          session_id: sess_b.id,
          title: "ws-b finding",
          severity: "low",
          category: "completeness",
          rule_id: "CK-SCOPE-TEST-B-ONLY",
          plain_message: "workspace B",
          status: "open",
          metadata: %{}
        })

      token_a = service_account!(ws_a)

      resp =
        conn
        |> put_req_header(elem(auth_header(token_a), 0), elem(auth_header(token_a), 1))
        |> get("/api/v1/findings")
        |> json_response(200)

      rule_ids = Enum.map(resp["findings"], & &1["rule_id"])
      assert "CK-SCOPE-TEST-A-ONLY" in rule_ids
      refute "CK-SCOPE-TEST-B-ONLY" in rule_ids
    end
  end

  describe "GET /api/v1/proofs (list_proofs)" do
    test "unscoped call with no auth returns all proofs (local mode passthrough)", %{conn: conn} do
      # Without a service account Bearer token, current_workspace_id/1 returns nil,
      # which is the nil-passthrough for local/single-user mode.
      # This test verifies that the passthrough works and returns 200.
      resp =
        conn
        |> get("/api/v1/proofs")
        |> json_response(200)

      assert is_list(resp["proofs"])
    end
  end

  describe "memory API workspace scoping" do
    test "service account search is limited to its workspace when session_id is omitted", %{
      conn: conn
    } do
      ws_a = workspace!("ma")
      ws_b = workspace!("mb")
      session_a = session!(ws_a, "A memory session")
      session_b = session!(ws_b, "B memory session")
      _record_a = memory!(session_a, "workspace-a-reusable-memory")
      _record_b = memory!(session_b, "workspace-b-reusable-memory")
      token_a = service_account!(ws_a)

      resp =
        conn
        |> put_req_header(elem(auth_header(token_a), 0), elem(auth_header(token_a), 1))
        |> get("/api/v1/memory/search?q=reusable")
        |> json_response(200)

      titles = Enum.map(resp["records"], & &1["title"])
      assert "workspace-a-reusable-memory" in titles
      refute "workspace-b-reusable-memory" in titles
    end

    test "service account cannot search, create, or archive another workspace's memory", %{
      conn: conn
    } do
      ws_a = workspace!("ma2")
      ws_b = workspace!("mb2")
      session_b = session!(ws_b, "B memory session")
      record_b = memory!(session_b, "workspace-b-private-memory")
      token_a = service_account!(ws_a)

      conn = put_req_header(conn, elem(auth_header(token_a), 0), elem(auth_header(token_a), 1))

      resp =
        conn
        |> get("/api/v1/memory/search?q=private&session_id=#{session_b.id}")
        |> json_response(404)

      assert resp["error"] =~ "not found"

      resp =
        recycle(conn)
        |> put_req_header(elem(auth_header(token_a), 0), elem(auth_header(token_a), 1))
        |> post("/api/v1/memory", %{session_id: session_b.id, memory: "should not write"})
        |> json_response(404)

      assert resp["error"] =~ "not found"

      resp =
        recycle(conn)
        |> put_req_header(elem(auth_header(token_a), 0), elem(auth_header(token_a), 1))
        |> delete("/api/v1/memory/#{record_b.id}")
        |> json_response(404)

      assert resp["error"] =~ "not found"
    end
  end

  describe "object and action endpoint workspace scoping" do
    test "service account cannot read or mutate workspace B objects by id", %{conn: conn} do
      ws_a = workspace!("oa")
      ws_b = workspace!("ob")
      session_b = session!(ws_b, "B object session")
      task_b = task!(session_b)
      finding_b = finding!(session_b)
      review_b = review!(session_b, task_b)
      {:ok, proof_b} = Mission.generate_proof_bundle(task_b.id)

      {:ok, %{service_account: other_account}} =
        ControlKeel.Platform.create_service_account(ws_b.id, %{"name" => "b", "scopes" => "admin"})

      token_a = service_account!(ws_a)

      authed = put_req_header(conn, elem(auth_header(token_a), 0), elem(auth_header(token_a), 1))

      # Each is sent for workspace B's record and for one that does not exist.
      requests = [
        {:get, session_b.id, &"/api/v1/sessions/#{&1}", nil},
        {:post, session_b.id, &"/api/v1/sessions/#{&1}/tasks", fn _ -> %{title: "nope"} end},
        {:patch, task_b.id, &"/api/v1/tasks/#{&1}", fn _ -> %{status: "done"} end},
        {:post, task_b.id, &"/api/v1/tasks/#{&1}/run", nil},
        {:post, session_b.id, &"/api/v1/sessions/#{&1}/run", nil},
        {:post, session_b.id, fn _ -> "/api/v1/findings" end,
         &%{session_id: &1, plain_message: "nope"}},
        {:post, finding_b.id, &"/api/v1/findings/#{&1}/action", fn _ -> %{action: "approve"} end},
        {:get, session_b.id, &"/api/v1/budget?session_id=#{&1}", nil},
        {:get, task_b.id, &"/api/v1/proof/#{&1}", nil},
        {:get, proof_b.id, &"/api/v1/proofs/#{&1}", nil},
        {:get, session_b.id, &"/api/v1/memory/search?q=x&session_id=#{&1}", nil},
        {:get, session_b.id, &"/api/v1/context?session_id=#{&1}", nil},
        {:post, session_b.id, fn _ -> "/api/v1/reviews" end,
         &%{session_id: &1, submission_body: "nope"}},
        {:get, review_b.id, &"/api/v1/reviews/#{&1}", nil},
        {:post, other_account.id, &"/api/v1/service-accounts/#{&1}/rotate", nil},
        {:get, other_account.id, &"/api/v1/service-accounts/#{&1}/events", nil},
        {:delete, other_account.id, &"/api/v1/service-accounts/#{&1}", nil},
        {:post, review_b.id, &"/api/v1/reviews/#{&1}/respond",
         fn _ -> %{decision: "approved"} end}
      ]

      for {method, id, path, body} <- requests do
        [foreign, missing] =
          for id <- [id, 987_654_321] do
            authed
            |> recycle()
            |> put_req_header(elem(auth_header(token_a), 0), elem(auth_header(token_a), 1))
            |> dispatch(@endpoint, method, path.(id), body && body.(id))
            |> json_response(404)
          end

        assert foreign == missing, path.(id)
      end
    end
  end
end
