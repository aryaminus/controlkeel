defmodule ControlKeel.MCP.Tools.CkOutcomeTracker do
  @moduledoc false

  alias ControlKeel.Learning.OutcomeTracker
  alias ControlKeel.MCP.Arguments

  @allowed_modes ~w(record get_session get_leaderboard)

  def call(arguments) when is_map(arguments) do
    with {:ok, normalized} <- normalize(arguments) do
      case normalized["mode"] do
        "record" ->
          {:ok, outcome} = parse_outcome(normalized["outcome"])

          opts = [
            agent_id: normalized["agent_id"],
            task_type: normalized["task_type"],
            metadata: normalized["metadata"] || %{}
          ]

          OutcomeTracker.record(normalized["session_id"], outcome, opts)

        "get_session" ->
          case OutcomeTracker.get_session_outcomes(normalized["session_id"]) do
            {:ok, outcomes} when is_list(outcomes) ->
              {:ok,
               %{
                 "mode" => "get_session",
                 "session_id" => normalized["session_id"],
                 "outcomes" => outcomes
               }}

            other ->
              other
          end

        "get_leaderboard" ->
          opts = [
            limit: normalized["limit"],
            window: normalized["window"],
            workspace_id: normalized["workspace_id"]
          ]

          case OutcomeTracker.get_leaderboard(opts) do
            {:ok, entries} when is_list(entries) ->
              {:ok, %{"mode" => "get_leaderboard", "entries" => entries}}

            other ->
              other
          end
      end
    end
  end

  def call(_arguments), do: {:error, {:invalid_arguments, "Tool arguments must be an object"}}

  defp normalize(arguments) do
    with {:ok, mode} <- mode(arguments),
         {:ok, session_id} <- normalize_session_id(arguments, mode) do
      cond do
        mode == "record" and is_nil(Map.get(arguments, "outcome")) ->
          {:error, {:invalid_arguments, "`outcome` is required for record mode"}}

        mode == "get_leaderboard" and not is_integer(Map.get(arguments, "workspace_id")) ->
          {:error,
           {:invalid_arguments,
            "`workspace_id` (an integer) is required for get_leaderboard mode"}}

        mode == "record" and parse_outcome(Map.get(arguments, "outcome")) == :error ->
          {:error,
           {:invalid_arguments,
            "`outcome` must be one of #{Enum.join(Enum.map(OutcomeTracker.valid_outcomes(), &to_string/1), ", ")}"}}

        true ->
          {:ok,
           %{
             "mode" => mode,
             "session_id" => session_id,
             "outcome" => Map.get(arguments, "outcome"),
             "agent_id" => Map.get(arguments, "agent_id"),
             "task_type" => Map.get(arguments, "task_type"),
             "workspace_id" => Map.get(arguments, "workspace_id"),
             "metadata" => Map.get(arguments, "metadata", %{}),
             "limit" => Map.get(arguments, "limit", 20),
             "window" => Map.get(arguments, "window", 30)
           }}
      end
    end
  end

  # record/get_session operate on a real session: normalize the id and
  # verify it exists instead of passing raw input straight through.
  defp normalize_session_id(arguments, mode) when mode in ["record", "get_session"] do
    case Arguments.resolve_session_id(arguments) do
      {:ok, session_id} ->
        case ControlKeel.Mission.get_session(session_id) do
          nil -> {:error, {:invalid_arguments, "Session not found"}}
          _session -> {:ok, session_id}
        end

      {:error, _} ->
        {:error, {:invalid_arguments, "`session_id` is required for #{mode} mode"}}
    end
  end

  defp normalize_session_id(arguments, _mode) do
    {:ok, Map.get(arguments, "session_id")}
  end

  defp mode(arguments) do
    case Map.get(arguments, "mode", "record") do
      value when value in @allowed_modes ->
        {:ok, value}

      _ ->
        {:error,
         {:invalid_arguments, "`mode` must be `record`, `get_session`, or `get_leaderboard`"}}
    end
  end

  defp parse_outcome(value) when is_binary(value) do
    case Enum.find(OutcomeTracker.valid_outcomes(), &(to_string(&1) == value)) do
      nil -> :error
      outcome -> {:ok, outcome}
    end
  end

  defp parse_outcome(_value), do: :error
end
