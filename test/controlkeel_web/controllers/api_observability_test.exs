defmodule ControlKeelWeb.ApiObservabilityTest do
  use ControlKeelWeb.ConnCase, async: false

  import ControlKeel.MissionFixtures
  import ControlKeel.PlatformFixtures

  alias ControlKeel.Mission
  alias ControlKeel.Mission.SessionEvent
  alias ControlKeel.Observability
  alias ControlKeel.Observability.{ImportedEnvelope, Telemetry}
  alias ControlKeel.Repo

  @base "/api/v1/observability"
  @scopes ~w(sessions:read findings:read cost:read proofs:read memory:read)
  @secret "sk-ant-" <> String.duplicate("a1B2", 8)

  @overview ~w(sessions:read findings:read cost:read)

  @reports %{
    "status" => @overview,
    "loop" => @overview,
    "trends" => @overview,
    "recommendations" => @overview,
    "imports" => "sessions:read",
    "problems" => "findings:read",
    "evals" => "findings:read",
    "evals/saved" => "findings:read",
    "costs" => "cost:read",
    "compare" => "cost:read",
    "regressions" => "proofs:read",
    "benchmarks/drafts" => "proofs:read",
    "benchmarks/scenarios" => "proofs:read",
    "benchmarks/history" => "proofs:read",
    "promotions" => "proofs:read",
    "memory-quality" => "memory:read"
  }
  @session_reports %{
    "" => @overview,
    "/timeline" => "sessions:read",
    "/export" => @overview,
    "/memory" => "memory:read"
  }

  setup do
    {:ok, own: seed("ownmark"), other: seed("othermark")}
  end

  # One workspace with data behind every report. `mark` is in all its text.
  defp seed(mark) do
    workspace = workspace_fixture(%{name: "#{mark} workspace"})
    session = session_fixture(%{workspace: workspace, title: "#{mark} session"})

    finding_fixture(%{
      session: session,
      title: "#{mark} finding",
      plain_message: "#{mark} message",
      rule_id: "security.#{mark}",
      severity: "critical",
      status: "blocked"
    })

    memory_record_fixture(%{session: session, title: "#{mark} memory", summary: @secret})
    memory_record_fixture(%{session: session, title: "#{mark} memory", summary: @secret})

    {:ok, _} =
      Mission.create_invocation(%{
        session_id: session.id,
        source: "test",
        tool: "ck_validate",
        provider: "test",
        model: "#{mark}-model",
        estimated_cost_cents: 5,
        decision: "allow",
        metadata: %{}
      })

    %SessionEvent{}
    |> SessionEvent.changeset(%{
      session_id: session.id,
      event_type: "note",
      actor: "agent",
      summary: "#{mark} event",
      body: "token #{@secret}",
      payload: %{},
      metadata: %{}
    })
    |> Repo.insert!()

    %ImportedEnvelope{}
    |> ImportedEnvelope.changeset(%{
      schema_version: "controlkeel.observability.v1",
      source: %{"product" => mark},
      original_session_title: "#{mark} import",
      integrity_status: "verified",
      payload_sha256: Observability.fingerprint(%{mark: mark}),
      import_mode: "local_persist",
      imported_at: DateTime.utc_now(),
      envelope: %{},
      workspace_id: workspace.id,
      session_id: session.id
    })
    |> Repo.insert!()

    scope = [workspace_id: workspace.id]
    Observability.save_eval_candidates(scope)
    %{drafts: [draft | _]} = Observability.generate_benchmark_drafts(scope)
    {:ok, _} = Observability.update_benchmark_draft_status(draft.id, "approved", scope)
    %{materialized: 1} = Observability.materialize_benchmark_drafts(scope)

    {:ok, _} =
      Observability.run_observability_benchmark(
        [subjects: "controlkeel_validate", execute: true] ++ scope
      )

    %{workspace: workspace, session: session, mark: mark}
  end

  defp token(workspace, scopes \\ @scopes),
    do:
      service_account_fixture(%{workspace_id: workspace.id, scopes: Enum.join(scopes, " ")}).token

  defp fetch(token, path) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{token}")
    |> get(@base <> "/" <> path)
  end

  defp use_mode(mode) do
    previous = Application.get_env(:controlkeel, :runtime_mode, :local)
    Application.put_env(:controlkeel, :runtime_mode, mode)
    on_exit(fn -> Application.put_env(:controlkeel, :runtime_mode, previous) end)
  end

  for mode <- [:local, :cloud] do
    test "every report covers only the caller's workspace (#{mode})", %{own: own, other: other} do
      use_mode(unquote(mode))
      token = token(own.workspace)

      bodies =
        for path <- Map.keys(@reports) do
          body = token |> fetch(path) |> response(200)
          refute body =~ other.mark, "#{path} shows another workspace"
          refute body =~ @secret, "#{path} shows a secret"
          body
        end

      assert Enum.count(bodies, &(&1 =~ own.mark)) > 10
    end

    test "an empty workspace does not fall back to everyone's data (#{mode})", context do
      use_mode(unquote(mode))
      token = token(workspace_fixture())

      for path <- Map.keys(@reports) do
        body = token |> fetch(path) |> response(200)
        refute body =~ context.own.mark, "#{path} shows another workspace"
        refute body =~ context.other.mark, "#{path} shows another workspace"
      end
    end
  end

  test "session reports answer another workspace like a missing session", context do
    token = token(context.own.workspace)

    for suffix <- Map.keys(@session_reports) do
      body =
        token |> fetch("sessions/#{context.own.session.id}#{suffix}") |> response(200)

      assert body =~ context.own.mark
      refute body =~ context.other.mark
      refute body =~ @secret

      foreign = fetch(token, "sessions/#{context.other.session.id}#{suffix}")

      for id <- ["999999999", "nope", "0"] do
        missing = fetch(token, "sessions/#{id}#{suffix}")
        assert {foreign.status, foreign.resp_body} == {missing.status, missing.resp_body}
      end

      assert json_response(foreign, 404) == %{"error" => "session not found"}
    end
  end

  test "each endpoint needs the scopes of what it contains", %{own: own} do
    session_paths =
      Map.new(@session_reports, fn {suffix, scope} ->
        {"sessions/#{own.session.id}#{suffix}", scope}
      end)

    others = Map.new(@scopes, &{&1, token(own.workspace, @scopes -- [&1])})

    for {path, scopes} <- Map.merge(@reports, session_paths), scopes = List.wrap(scopes) do
      assert own.workspace |> token(scopes) |> fetch(path) |> response(200)

      for scope <- scopes do
        assert others[scope] |> fetch(path) |> json_response(403) == %{"error" => "forbidden"}
      end
    end
  end

  test "has no write endpoints" do
    verbs =
      for route <- ControlKeelWeb.Router.__routes__(),
          String.starts_with?(route.path, @base),
          do: route.verb

    assert length(verbs) == map_size(@reports) + map_size(@session_reports)
    assert Enum.uniq(verbs) == [:get]
  end

  test "limits are bounded and bad values use the default", %{own: own} do
    for name <- ~w(a b c), do: finding_fixture(%{session: own.session, rule_id: "extra.#{name}"})
    token = token(own.workspace)

    assert %{"problems" => [_], "count" => 4} =
             token |> fetch("problems?limit=1") |> json_response(200)

    assert %{"problems" => problems} = token |> fetch("problems?limit=x") |> json_response(200)
    assert length(problems) == 4

    assert %{"limit" => 100} = token |> fetch("imports?limit=100000") |> json_response(200)
    assert %{"limit" => 1} = token |> fetch("imports?limit=-5") |> json_response(200)
    assert %{"days" => 90} = token |> fetch("trends?days=100000") |> json_response(200)
    assert %{"by" => "tool"} = token |> fetch("costs?by=tool") |> json_response(200)
  end

  test "the recommendations say nothing about files on the server", %{own: own} do
    token = token(own.workspace)

    for {path, key} <- [{"recommendations", "actions"}, {"loop", "next_actions"}] do
      actions = token |> fetch(path <> "?project_root=/tmp") |> json_response(200) |> Map.get(key)
      assert actions != []
      refute Enum.any?(actions, &(&1["source"] == "token_audit"))
    end
  end

  test "a redacted export still passes the import check", %{own: own} do
    envelope =
      own.workspace |> token() |> fetch("sessions/#{own.session.id}/export") |> response(200)

    path = Path.join(System.tmp_dir!(), "ck-export-#{System.unique_integer([:positive])}.json")
    on_exit(fn -> File.rm(path) end)
    File.write!(path, envelope)

    assert {:ok, %{integrity_status: "verified"}} = Telemetry.import_preview(path, dry_run: true)
  end
end
