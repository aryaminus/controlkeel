defmodule ControlKeel.MCP.Tools.CkExperienceSearch do
  @moduledoc false

  alias ControlKeel.MCP.Arguments
  alias ControlKeel.Mission
  alias ControlKeel.Utils

  @max_limit 20

  def call(arguments) when is_map(arguments) do
    with {:ok, session_id} <- Arguments.resolve_session_id(arguments),
         {:ok, session} <- Utils.fetch_session(session_id),
         {:ok, query} <- Arguments.required_string(arguments, "query"),
         {:ok, limit} <- Arguments.optional_integer(arguments, "limit", 10),
         :ok <- validate_limit(limit) do
      Mission.experience_search(session.workspace_id, query, limit: limit)
    end
  end

  def call(_arguments), do: {:error, {:invalid_arguments, "Tool arguments must be an object"}}

  defp validate_limit(limit) when limit > 0 and limit <= @max_limit, do: :ok

  defp validate_limit(_),
    do: {:error, {:invalid_arguments, "`limit` must be between 1 and #{@max_limit}"}}
end
