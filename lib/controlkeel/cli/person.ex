defmodule ControlKeel.CLI.Person do
  @moduledoc """
  Whether a person, rather than an agent, is running this command.
  """

  # Agents run commands without a terminal, and most set one of these variables.
  @agent_variables ~w(CLAUDECODE AI_AGENT CODEX_SANDBOX CURSOR_AGENT GEMINI_CLI OPENCODE)

  def present? do
    terminal? =
      case :io.getopts(:standard_io) do
        options when is_list(options) -> Keyword.get(options, :stdin, false) == true
        _ -> false
      end

    terminal? and not Enum.any?(@agent_variables, &System.get_env/1)
  end

  @doc """
  What to record as the source of a decision. Agents may pass on a decision the
  person made in chat, so without a terminal the record says so.
  """
  def source, do: if(present?(), do: "terminal", else: "relayed")
end
