defmodule ControlKeel.MCP.Tools.CkExperienceIndex do
  @moduledoc false

  alias ControlKeel.MCP.Arguments
  alias ControlKeel.Mission

  def call(arguments) when is_map(arguments) do
    with {:ok, session_id} <- Arguments.resolve_session_id(arguments),
         {:ok, session_limit} <- Arguments.optional_integer(arguments, "session_limit", 10),
         {:ok, same_domain_only} <-
           Arguments.optional_boolean(arguments, "same_domain_only", true),
         {:ok, query} <- Arguments.optional_string(arguments, "query") do
      Mission.experience_history_index(session_id,
        session_limit: session_limit,
        same_domain_only: same_domain_only,
        query: query
      )
    end
  end

  def call(_arguments), do: {:error, {:invalid_arguments, "Tool arguments must be an object"}}
end
