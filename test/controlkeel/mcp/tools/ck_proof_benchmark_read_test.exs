defmodule ControlKeel.MCP.Tools.CkProofBenchmarkReadTest do
  use ControlKeel.DataCase, async: false

  import ControlKeel.BenchmarkFixtures
  import ControlKeel.MissionFixtures
  import ControlKeel.PlatformFixtures

  alias ControlKeel.Benchmark.{Result, Suite}
  alias ControlKeel.Mcp.ProtocolInterop
  alias ControlKeel.MCP.OutputSchemas

  alias ControlKeel.MCP.Tools.{CkBenchmarkList, CkBenchmarkResultRead, CkProofRead}
  alias ControlKeel.Mission.ProofBundle
  alias ControlKeel.Repo

  @secret "sk-ant-" <> String.duplicate("a1B2", 8)
  @missing 999_999_999

  setup do
    own = workspace_fixture()
    other = workspace_fixture()
    {:ok, own: own, other: other, auth: auth(own, ~w(mcp:access proofs:read))}
  end

  defp auth(workspace, scopes) do
    %{service_account: account} =
      service_account_fixture(%{workspace_id: workspace.id, scopes: Enum.join(scopes, " ")})

    %{service_account: account, scopes: scopes}
  end

  defp hosted(auth, tool, arguments) do
    ProtocolInterop.handle_mcp_request(
      %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => tool, "arguments" => arguments}
      },
      auth
    )
  end

  defp proof(workspace) do
    session = session_fixture(%{workspace: workspace})
    task = task_fixture(%{session: session, status: "done"})
    proof_bundle_fixture(%{task: task})
  end

  defp run(workspace), do: benchmark_run_fixture(%{workspace_id: workspace.id})

  defp assert_declared(tool, payload) do
    declared = OutputSchemas.schema_for(tool)["properties"] |> Map.keys()
    assert Map.keys(payload) -- declared == []
  end

  describe "ck_proof_read" do
    test "reads by proof, by task and as a list", %{own: own, auth: auth} do
      proof = proof(own)
      session = %{"session_id" => proof.session_id}

      for arguments <- [%{"proof_id" => proof.id}, %{"task_id" => proof.task_id}] do
        assert %{"result" => %{"structuredContent" => payload}} =
                 hosted(auth, "ck_proof_read", Map.merge(session, arguments))

        assert payload["proof"]["id"] == proof.id
        assert payload["proof"]["bundle"]["task_id"] == proof.task_id
        assert_declared("ck_proof_read", payload)
      end

      assert {:ok, %{"total" => 1, "proofs" => [listed]} = payload} = CkProofRead.call(session)
      assert listed["id"] == proof.id
      refute Map.has_key?(listed, "bundle")
      assert_declared("ck_proof_read", payload)
    end

    test "redacts secrets in the bundle", %{own: own} do
      proof = proof(own)
      bundle = Map.put(proof.bundle, "log", "used #{@secret}")
      proof |> ProofBundle.changeset(%{bundle: bundle}) |> Repo.update!()

      assert {:ok, %{"proof" => %{"bundle" => %{"log" => log}}}} =
               CkProofRead.call(%{"session_id" => proof.session_id, "proof_id" => proof.id})

      assert log == "used [REDACTED:sk-ant]"
    end

    test "answers another workspace like a missing one", %{own: own, other: other, auth: auth} do
      mine = proof(own)
      foreign = proof(other)

      for {foreign_args, missing_args} <- [
            {%{"session_id" => foreign.session_id}, %{"session_id" => @missing}},
            {%{"session_id" => foreign.session_id, "task_id" => foreign.task_id},
             %{"session_id" => @missing, "task_id" => @missing}},
            {%{"session_id" => mine.session_id, "proof_id" => foreign.id},
             %{"session_id" => mine.session_id, "proof_id" => @missing}},
            {%{"session_id" => mine.session_id, "task_id" => foreign.task_id},
             %{"session_id" => mine.session_id, "task_id" => @missing}}
          ] do
        assert %{"error" => _} = answer = hosted(auth, "ck_proof_read", foreign_args)
        assert answer == hosted(auth, "ck_proof_read", missing_args)
      end
    end

    test "a caller cannot choose another workspace", %{other: other, auth: auth} do
      foreign = proof(other)

      assert %{"error" => %{"message" => "Session not found"}} =
               hosted(auth, "ck_proof_read", %{
                 "session_id" => foreign.session_id,
                 "workspace_id" => other.id
               })
    end
  end

  describe "benchmark tools" do
    test "list own runs and built-in suites only", %{own: own, other: other, auth: auth} do
      mine = run(own)
      foreign = run(other)

      for workspace <- [own, other] do
        %Suite{}
        |> Suite.changeset(%{
          slug: "private-#{workspace.id}",
          name: "Private",
          description: "Private suite",
          metadata: %{},
          workspace_id: workspace.id
        })
        |> Repo.insert!()
      end

      for arguments <- [%{}, %{"workspace_id" => other.id}] do
        assert %{"result" => %{"structuredContent" => payload}} =
                 hosted(auth, "ck_benchmark_list", arguments)

        assert Enum.map(payload["runs"], & &1["id"]) == [mine.id]
        slugs = Enum.map(payload["suites"], & &1["slug"])
        assert "vibe_failures_v1" in slugs
        assert "private-#{own.id}" in slugs
        refute "private-#{other.id}" in slugs
        assert_declared("ck_benchmark_list", payload)
      end

      assert {:ok, %{"runs" => runs}} = CkBenchmarkList.call(%{})
      assert Enum.sort(Enum.map(runs, & &1["id"])) == Enum.sort([mine.id, foreign.id])
      assert {:ok, %{"runs" => [_]}} = CkBenchmarkList.call(%{"limit" => 1})
    end

    test "read one run without the answers, with secrets redacted", %{own: own, auth: auth} do
      run = run(own)
      [result | _] = run.results

      result
      |> Result.changeset(%{payload: Map.put(result.payload, "summary", "saw #{@secret}")})
      |> Repo.update!()

      assert %{"result" => %{"structuredContent" => payload}} =
               hosted(auth, "ck_benchmark_result_read", %{"run_id" => run.id})

      assert payload["run"]["id"] == run.id
      assert payload["total"] == length(run.results)
      assert [read | _] = payload["results"]
      assert read["summary"] == "saw [REDACTED:sk-ant]"
      assert read["rule_ids"] != []
      refute Map.has_key?(read, "expected_rules")
      assert_declared("ck_benchmark_result_read", payload)

      assert {:ok, %{"results" => []}} =
               CkBenchmarkResultRead.call(%{"run_id" => run.id, "offset" => 500})
    end

    test "answer another workspace's run like a missing one", %{other: other, auth: auth} do
      foreign = run(other)

      for extra <- [%{}, %{"workspace_id" => other.id}] do
        answer =
          hosted(auth, "ck_benchmark_result_read", Map.put(extra, "run_id", foreign.id))

        assert %{"error" => %{"message" => "Benchmark run not found"}} = answer

        assert answer ==
                 hosted(auth, "ck_benchmark_result_read", Map.put(extra, "run_id", @missing))
      end
    end
  end

  test "all three need proofs:read and refuse server paths", %{own: own, auth: auth} do
    weak = auth(own, ~w(mcp:access context:read))

    for tool <- ~w(ck_proof_read ck_benchmark_list ck_benchmark_result_read) do
      assert %{"error" => %{"code" => -32001, "message" => message}} = hosted(weak, tool, %{})
      assert message =~ "required scopes"

      assert %{"error" => %{"code" => -32001}} = hosted(auth, tool, %{"project_root" => "/tmp"})
    end
  end
end
