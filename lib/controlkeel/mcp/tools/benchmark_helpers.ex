defmodule ControlKeel.MCP.Tools.BenchmarkHelpers do
  @moduledoc false

  alias ControlKeel.Benchmark
  alias ControlKeel.MCP.Arguments
  alias ControlKeel.Runtime.Mode

  @doc """
  Limits benchmark reads to the caller's workspace. Hosted MCP sets
  `workspace_id`. Local mode has one user, so it reads every run, like the API.
  """
  def workspace_scope(%{"workspace_id" => id}) when is_integer(id),
    do: {:ok, [workspace_ids: [id]]}

  def workspace_scope(arguments) do
    if Mode.current() == :local do
      {:ok, []}
    else
      with {:ok, session} <- Arguments.fetch_session(arguments),
           do: {:ok, [workspace_ids: [session.workspace_id]]}
    end
  end

  def limit(arguments, default, max) do
    with {:ok, limit} <- Arguments.optional_integer(arguments, "limit", default),
         do: {:ok, limit |> max(1) |> min(max)}
  end

  def run_summary(run) do
    metrics = Benchmark.run_detail_metrics(run)

    %{
      "id" => run.id,
      "suite" => run.suite.slug,
      "status" => run.status,
      "baseline_subject" => run.baseline_subject,
      "subjects" => run.subjects,
      "total_scenarios" => run.total_scenarios,
      "caught_count" => run.caught_count,
      "blocked_count" => run.blocked_count,
      "catch_rate" => run.catch_rate,
      "block_rate" => metrics.block_rate,
      "expected_rule_hit_rate" => metrics.expected_rule_hit_rate,
      "domain_packs" => Benchmark.domain_packs_for_run(run),
      "started_at" => run.started_at,
      "finished_at" => run.finished_at
    }
  end
end
