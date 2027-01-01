defmodule ControlKeel.MCP.Tools.CkBenchmarkList do
  @moduledoc false

  alias ControlKeel.Benchmark
  alias ControlKeel.Cloud.Redactor
  alias ControlKeel.MCP.Arguments
  alias ControlKeel.MCP.Tools.BenchmarkHelpers

  def call(arguments) when is_map(arguments) do
    with {:ok, limit} <- BenchmarkHelpers.limit(arguments, 10, 50),
         {:ok, domain_pack} <- Arguments.optional_string(arguments, "domain_pack"),
         {:ok, scope} <- BenchmarkHelpers.workspace_scope(arguments) do
      opts = [domain_pack: domain_pack, limit: limit] ++ scope

      {:ok,
       Redactor.redact_value(%{
         "suites" => opts |> Benchmark.list_suites() |> Enum.map(&suite_summary/1),
         "runs" =>
           opts |> Benchmark.list_recent_runs() |> Enum.map(&BenchmarkHelpers.run_summary/1)
       })}
    end
  end

  def call(_arguments), do: {:error, {:invalid_arguments, "Tool arguments must be an object"}}

  defp suite_summary(suite) do
    %{
      "slug" => suite.slug,
      "name" => suite.name,
      "description" => suite.description,
      "version" => suite.version,
      "built_in" => is_nil(suite.workspace_id),
      "scenario_count" => length(suite.scenarios),
      "domain_packs" => Benchmark.domain_packs_for_suite(suite)
    }
  end
end
