defmodule ControlKeel.MCP.AskPerson do
  @moduledoc """
  Lets a person allow a blocked shell command from inside their agent.

  `ck_allow_command` makes the host show ControlKeel's own question (MCP
  elicitation). The agent can request the question, but the host sends the answer.
  The command is checked against the one that was blocked, so what the person reads
  is what will run.

  Offered only on stdio, and only to hosts known to put the question to a person.
  Copilot is left out because its autopilot mode answers these itself, and OpenCode
  because its agent can.
  """

  alias ControlKeel.Mission
  alias ControlKeel.Mission.CommandApproval
  alias ControlKeel.Mission.Finding
  alias ControlKeel.Policy.Snapshot
  alias ControlKeel.Project.Binding

  @tool "ck_allow_command"
  @hosts ["claude", "codex", "cursor", "visual studio code"]
  @shown_characters 6_000

  def tool_name, do: @tool

  @doc """
  Whether the host that sent these `initialize` params can ask a person, given the
  protocol version both sides agreed on.
  """
  def supported?(%{"capabilities" => %{"elicitation" => modes}} = params, agreed_version)
      when is_map(modes) do
    host = params |> get_in(["clientInfo", "name"]) |> to_string() |> String.downcase()

    # Dates compare as text. Earlier protocol versions have no way to ask.
    to_string(agreed_version) >= "2025-06-18" and
      (modes == %{} or is_map_key(modes, "form")) and
      not String.contains?(host, "copilot") and
      Enum.any?(@hosts, &String.contains?(host, &1))
  end

  def supported?(_params, _agreed_version), do: false

  def tool do
    %{
      "name" => @tool,
      "description" =>
        "Ask the user, inside this app, to allow one shell command that ControlKeel blocked. " <>
          "Use it only for a false positive the task needs. The user sees the command and decides. " <>
          "If they allow it, retry exactly the same command within #{CommandApproval.minutes()} minutes. " <>
          "If they decline, don't ask again or reword the command.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "finding_id" => %{
            "type" => "integer",
            "description" => "The number in ControlKeel's block message."
          },
          "command" => %{
            "type" => "string",
            "description" => "The blocked command, character for character."
          }
        },
        "required" => ["finding_id", "command"]
      }
    }
  end

  @doc """
  Asks through `ask`, which takes elicitation params and returns the host's result.
  """
  def call(%{"finding_id" => id, "command" => command}, project_root, ask)
      when is_integer(id) and is_binary(command) do
    with {:ok, %{"session_id" => session_id}, _mode} <- Binding.read_effective(project_root),
         %Finding{session_id: ^session_id} = finding <- Mission.get_finding(id),
         %CommandApproval{} = blocked <- CommandApproval.for_finding(finding),
         {:rule, true} <- {:rule, CommandApproval.allowable?(blocked.rule_ids)},
         {:same, true} <- {:same, Snapshot.hash(command) == blocked.content_sha256},
         {:ok, %{"action" => "accept", "content" => %{"decision" => "allow"}}} <-
           ask.(question(blocked, command)),
         {:saved, {:ok, _approval}} <-
           {:saved, CommandApproval.approve(blocked, finding, "user", "mcp_prompt")} do
      {:ok, "The user allowed it. Retry exactly the same command now."}
    else
      {:rule, false} ->
        {:error, "This rule can't be allowed. If the command is needed, the user can run it."}

      {:same, false} ->
        {:error, "That isn't the command that was blocked. Send it character for character."}

      {:ok, %{"action" => _declined}} ->
        {:error,
         "The user did not allow it. Don't ask again or reword the command. " <>
           "If they say no question appeared, this app declined it for them: they can run " <>
           "ControlKeel's allow command, with this number, in their own terminal."}

      {:error, :no_answer} ->
        {:error, "The user didn't answer, so the command stays blocked."}

      {:ok, _unreadable} ->
        {:error, "The app's answer couldn't be read, so the command stays blocked."}

      {:saved, {:error, :changed}} ->
        {:error,
         "The command was blocked again for other reasons while the user was deciding, " <>
           "so it stays blocked. Ask once more with the newest number."}

      {:saved, {:error, _reason}} ->
        {:error,
         "The user allowed it, but ControlKeel couldn't save that, so the command stays " <>
           "blocked. They can run ControlKeel's allow command in their own terminal."}

      _ ->
        {:error, "No blocked command in this project has that number."}
    end
  end

  def call(_arguments, _project_root, _ask),
    do: {:error, "`finding_id` (integer) and `command` (string) are required."}

  # The answer is a required field: some hosts accept an empty form by themselves.
  defp question(blocked, command) do
    %{
      "message" => """
      ControlKeel blocked this command:

      #{shown(command)}

      #{Enum.join(CommandApproval.explain(blocked), "\n")}

      Allowing it lets exactly this command run in this project for #{CommandApproval.minutes()} minutes.
      """,
      "requestedSchema" => %{
        "type" => "object",
        "properties" => %{
          "decision" => %{
            "type" => "string",
            "title" => "Decision",
            "enum" => ["keep blocked", "allow"]
          }
        },
        "required" => ["decision"]
      }
    }
  end

  # Each line is marked so that the command can't pass for ControlKeel's own text,
  # and hidden characters are made visible.
  defp shown(command) do
    {text, rest} = String.split_at(command, @shown_characters)

    lines =
      text
      |> String.replace(~r/[^\P{C}\n\t]|\p{Zl}|\p{Zp}/u, "\u{FFFD}")
      |> String.split("\n")
      |> Enum.map_join("\n", &("| " <> &1))

    if rest == "",
      do: lines,
      else:
        lines <>
          "\n\nWARNING: #{String.length(rest)} more characters are not shown. " <>
          "Read the full command in the agent's window before allowing it."
  end
end
