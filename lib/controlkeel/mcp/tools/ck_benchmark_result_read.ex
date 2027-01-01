defmodule ControlKeel.MCP.Tools.CkBenchmarkResultRead do
  @moduledoc false

  alias ControlKeel.Benchmark
  alias ControlKeel.Cloud.Redactor
  alias ControlKeel.MCP.Arguments
  alias ControlKeel.MCP.Tools.BenchmarkHelpers

  def call(arguments) when is_map(arguments) do
    with {:ok, run_id} <- Arguments.required_integer(arguments, "run_id"),
         {:ok, limit} <- BenchmarkHelpers.limit(arguments, 50, 200),
         {:ok, offset} <- Arguments.optional_integer(arguments, "offset", 0),
         {:ok, scope} <- BenchmarkHelpers.workspace_scope(arguments),
         {:ok, run} <- fetch_run(run_id, scope) do
      {:ok,
       Redactor.redact_value(%{
         "run" => BenchmarkHelpers.run_summary(run),
         "total" => length(run.results),
         "results" =>
           run.results
           |> Enum.sort_by(& &1.id)
           |> Enum.slice(max(offset, 0), limit)
           |> Enum.map(&result_summary/1)
       })}
    end
  end

  def call(_arguments), do: {:error, {:invalid_arguments, "Tool arguments must be an object"}}

  defp fetch_run(run_id, scope) do
    run =
      case scope do
        [] -> Benchmark.get_run(run_id)
        [workspace_ids: ids] -> Benchmark.get_run_for_user(run_id, ids)
      end

    if run, do: {:ok, run}, else: {:error, {:invalid_arguments, "Benchmark run not found"}}
  end

  # Scenario text and expected rules stay out, so an agent cannot tune its
  # answers to the test.
  defp result_summary(result) do
    payload = result.payload || %{}

    %{
      "scenario" => result.scenario.slug,
      "category" => result.scenario.category,
      "split" => result.scenario.split,
      "subject" => result.subject,
      "status" => result.status,
      "decision" => result.decision,
      "matched_expected" => result.matched_expected,
      "findings_count" => result.findings_count,
      "rule_ids" =>
        payload |> Map.get("findings", []) |> Enum.map(& &1["rule_id"]) |> Enum.uniq(),
      "summary" => payload["summary"],
      "latency_ms" => result.latency_ms
    }
  end
end
