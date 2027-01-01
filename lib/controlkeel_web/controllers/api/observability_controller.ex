defmodule ControlKeelWeb.API.ObservabilityController do
  @moduledoc """
  Read-only `/api/v1/observability` endpoints. Each returns the same JSON as the
  matching `controlkeel obs` command, for the caller's own workspace, with
  secrets redacted.
  """

  use ControlKeelWeb, :controller

  import ControlKeelWeb.APIHelpers

  alias ControlKeel.Cloud.Redactor
  alias ControlKeel.Mission
  alias ControlKeel.Observability
  alias ControlKeel.Observability.Telemetry

  # A report needs the scope of everything it contains.
  @overview ["sessions:read", "findings:read", "cost:read", "proofs:read", "memory:read"]
  @scopes %{
    status: @overview,
    loop: @overview,
    trends: @overview,
    recommendations: @overview,
    imports: "sessions:read",
    session: @overview,
    timeline: "sessions:read",
    export: @overview,
    problems: "findings:read",
    evals: "findings:read",
    saved_evals: "findings:read",
    costs: "cost:read",
    compare: "cost:read",
    regressions: "proofs:read",
    benchmark_drafts: "proofs:read",
    benchmark_scenarios: "proofs:read",
    benchmark_history: "proofs:read",
    promotions: "proofs:read",
    memory: "memory:read",
    memory_quality: "memory:read"
  }

  def action(conn, _opts) do
    action = action_name(conn)

    allowed? =
      @scopes
      |> Map.fetch!(action)
      |> List.wrap()
      |> Enum.all?(&(authorize_own_workspace(conn, &1) == :ok))

    if allowed?,
      do: apply(__MODULE__, action, [conn, conn.params]),
      else: conn |> put_status(:forbidden) |> json(%{error: "forbidden"})
  end

  def status(conn, params),
    do: render_report(conn, Observability.workspace_overview(opts(conn, params, 6, 20)))

  # `project_root: nil`: the reports must not describe files on this server.
  def loop(conn, params) do
    opts = [project_root: nil] ++ opts(conn, params, 10, 20)
    render_report(conn, Observability.loop_status(opts))
  end

  def recommendations(conn, params) do
    opts = [project_root: nil] ++ opts(conn, params, 6, 20)
    render_report(conn, Observability.recommendations(opts))
  end

  def trends(conn, params) do
    opts = [workspace_id: current_workspace_id(conn), days: bounded(params, "days", 7, 90)]
    render_report(conn, Observability.trends(opts))
  end

  def imports(conn, params),
    do: render_report(conn, Observability.imports(opts(conn, params, 20)))

  def problems(conn, params),
    do: render_report(conn, Observability.problems(opts(conn, params, 20)))

  def evals(conn, params),
    do: render_report(conn, Observability.eval_candidates(opts(conn, params, 50)))

  def saved_evals(conn, params),
    do: render_report(conn, Observability.saved_eval_candidates(opts(conn, params, 50)))

  def costs(conn, params), do: render_groups(conn, params, &Observability.costs/1)
  def compare(conn, params), do: render_groups(conn, params, &Observability.comparison/1)

  def regressions(conn, params) do
    opts = [days: bounded(params, "days", 30, 365)] ++ opts(conn, params, 12)
    render_report(conn, Observability.regressions(opts))
  end

  def benchmark_drafts(conn, params),
    do: render_report(conn, Observability.benchmark_drafts(opts(conn, params, 50)))

  def benchmark_scenarios(conn, params),
    do:
      render_report(conn, Observability.observability_benchmark_scenarios(opts(conn, params, 50)))

  def benchmark_history(conn, params),
    do: render_report(conn, Observability.observability_benchmark_history(opts(conn, params, 12)))

  def promotions(conn, params),
    do: render_report(conn, Observability.promotion_candidates(opts(conn, params, 50)))

  def memory_quality(conn, params) do
    opts = [stale_days: bounded(params, "stale_days", 30, 365)] ++ opts(conn, params, 10)
    render_report(conn, Observability.memory_quality(opts))
  end

  def session(conn, params), do: render_session(conn, params, &Observability.session_run/1)

  def timeline(conn, params) do
    limit = bounded(params, "limit", 50, 100)
    render_session(conn, params, &Observability.timeline(&1, limit: limit))
  end

  def memory(conn, params) do
    limit = bounded(params, "limit", 10, 100)
    render_session(conn, params, &Observability.memory_context(&1, limit: limit))
  end

  # Redacts before the envelope's checksum is taken, so the export still verifies.
  def export(conn, %{"id" => id}) do
    with {:ok, session_id} <- own_session_id(conn, id),
         {:ok, envelope} <- Telemetry.export_session(session_id, redact: true) do
      json(conn, envelope)
    else
      _missing_or_foreign -> session_not_found(conn)
    end
  end

  defp render_groups(conn, params, report) do
    opts = [workspace_id: current_workspace_id(conn), by: params["by"]]
    limit = bounded(params, "limit", 50, 100)
    render_report(conn, opts |> report.() |> Map.update!(:groups, &Enum.take(&1, limit)))
  end

  defp render_session(conn, %{"id" => id}, report) do
    with {:ok, session_id} <- own_session_id(conn, id),
         {:ok, data} <- report.(session_id) do
      render_report(conn, data)
    else
      _missing_or_foreign -> session_not_found(conn)
    end
  end

  # Another workspace's session answers like a missing one. A local caller has
  # no workspace and may read any session.
  defp own_session_id(conn, id) do
    with {:ok, session_id} <- parse_path_id(id),
         %{workspace_id: workspace_id} <- Mission.get_session(session_id),
         true <- current_workspace_id(conn) in [nil, workspace_id] do
      {:ok, session_id}
    else
      _ -> {:error, :not_found}
    end
  end

  defp session_not_found(conn),
    do: conn |> put_status(:not_found) |> json(%{error: "session not found"})

  defp render_report(conn, data), do: json(conn, Redactor.redact_value(data))

  defp opts(conn, params, default, max \\ 100),
    do: [
      workspace_id: current_workspace_id(conn),
      limit: bounded(params, "limit", default, max)
    ]

  defp bounded(params, key, default, max) do
    case parse_integer_param(params[key]) do
      {:ok, value} -> value |> max(1) |> min(max)
      {:error, :invalid_integer} -> default
    end
  end
end
