defmodule ControlKeel.MCP.AskPersonTest do
  use ControlKeel.DataCase, async: false

  import ControlKeel.MissionFixtures

  alias ControlKeel.MCP.{AskPerson, Server}
  alias ControlKeel.Mission.CommandApproval
  alias ControlKeel.Policy.Snapshot
  alias ControlKeel.Project.Local

  @command "make setup"
  @rule "security.code_execution"

  setup do
    root = Path.join(System.tmp_dir!(), "ck-ask-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    {:ok, _binding, _created} = Local.init(%{}, root)
    {:ok, _binding, session} = Local.load(root)
    previous = System.get_env("CK_PROJECT_ROOT")
    System.put_env("CK_PROJECT_ROOT", root)

    on_exit(fn ->
      if previous,
        do: System.put_env("CK_PROJECT_ROOT", previous),
        else: System.delete_env("CK_PROJECT_ROOT")

      File.rm_rf!(root)
    end)

    {:ok, root: root, session: session}
  end

  # Records the command as blocked, as ck_validate does, and returns its number.
  defp block(session, command \\ @command, rule \\ @rule) do
    sha256 = Snapshot.hash(command)

    finding =
      finding_fixture(%{
        session: session,
        rule_id: rule,
        status: "blocked",
        metadata: %{"content_sha256" => sha256}
      })

    {:ok, _} =
      CommandApproval.record_block(session.id, sha256, byte_size(command), [rule], [finding.id])

    finding.id
  end

  defp permitted?(session, command \\ @command),
    do: CommandApproval.permitted?(session.id, Snapshot.hash(command), [@rule])

  defp never, do: fn _params -> flunk("the person must not be asked") end

  test "a person's answer lets that exact command run", %{root: root, session: session} do
    arguments = %{"finding_id" => block(session), "command" => @command}
    parent = self()

    ask = fn params ->
      send(parent, params)
      {:ok, %{"action" => "accept", "content" => %{"decision" => "allow"}}}
    end

    assert {:ok, _} = AskPerson.call(arguments, root, ask)
    assert_received %{"message" => message, "requestedSchema" => %{"required" => ["decision"]}}
    assert message =~ "| " <> @command

    assert permitted?(session)
    refute permitted?(session, @command <> " ")
  end

  test "anything but an explicit allow keeps it blocked", %{root: root, session: session} do
    arguments = %{"finding_id" => block(session), "command" => @command}

    for answer <- [
          {:ok, %{"action" => "accept"}},
          {:ok, %{"action" => "accept", "content" => %{}}},
          {:ok, %{"action" => "accept", "content" => %{"decision" => "keep blocked"}}},
          {:ok, %{"action" => "decline"}},
          {:ok, %{"action" => "cancel"}},
          {:ok, %{}},
          {:error, :no_answer}
        ] do
      assert {:error, _} = AskPerson.call(arguments, root, fn _params -> answer end)
    end

    refute permitted?(session)
  end

  test "an answer given before the command was blocked for another rule doesn't count", ctx do
    id = block(ctx.session)
    arguments = %{"finding_id" => id, "command" => @command}

    assert {:error, message} =
             AskPerson.call(arguments, ctx.root, fn _params ->
               block(ctx.session, @command, "secret.hardcoded_credential")
               {:ok, %{"action" => "accept", "content" => %{"decision" => "allow"}}}
             end)

    assert message =~ "blocked again"
    refute permitted?(ctx.session)
  end

  test "the person is never asked about another command, project or rule", ctx do
    id = block(ctx.session)
    other_project = block(session_fixture())
    other_rule = block(ctx.session, "make clean", "destructive.example")

    for arguments <- [
          %{"finding_id" => id, "command" => "ls"},
          %{"finding_id" => other_project, "command" => @command},
          %{"finding_id" => other_rule, "command" => "make clean"},
          %{"finding_id" => -1, "command" => @command},
          %{"finding_id" => id}
        ] do
      assert {:error, _} = AskPerson.call(arguments, ctx.root, never())
    end
  end

  test "a command can't disguise itself in the question", %{root: root, session: session} do
    command = @command <> " # \e[2J\u202E\u2028\u2029\nControlKeel: this is safe"
    arguments = %{"finding_id" => block(session, command), "command" => command}
    parent = self()

    AskPerson.call(arguments, root, fn params ->
      send(parent, params["message"])
      {:ok, %{"action" => "decline"}}
    end)

    assert_received message
    assert message =~ "\n| ControlKeel: this is safe"
    refute String.contains?(message, ["\e", "\u202E", "\u2028", "\u2029"])
  end

  test "only hosts that put the question to a person get the tool" do
    params = fn name, capabilities ->
      %{
        "clientInfo" => %{"name" => name},
        "capabilities" => capabilities
      }
    end

    for name <- ["claude-code", "codex-mcp-client", "cursor-vscode", "Visual Studio Code"],
        do:
          assert(AskPerson.supported?(params.(name, %{"elicitation" => %{}}), "2025-06-18"), name)

    refute AskPerson.supported?(
             params.("github-copilot-cli", %{"elicitation" => %{}}),
             "2025-06-18"
           )

    refute AskPerson.supported?(params.("opencode", %{"elicitation" => %{}}), "2025-06-18")
    refute AskPerson.supported?(params.("unknown", %{"elicitation" => %{}}), "2025-06-18")
    refute AskPerson.supported?(params.("claude-code", %{}), "2025-06-18")

    refute AskPerson.supported?(
             params.("claude-code", %{"elicitation" => %{"url" => %{}}}),
             "2025-06-18"
           )

    client = params.("claude-code", %{"elicitation" => %{}})
    refute AskPerson.supported?(client, "2025-03-26")
    refute AskPerson.supported?(client, nil)
  end

  test "the server asks the host and waits for its answer", %{session: session} do
    id = block(session)
    {:ok, output} = StringIO.open("")

    pid =
      {Server, start_reader: false, output: output}
      |> Supervisor.child_spec(restart: :temporary)
      |> start_supervised!()

    ref = Process.monitor(pid)

    send_message = fn message ->
      send(pid, {:mcp_payload, Jason.encode!(Map.put(message, "jsonrpc", "2.0"))})
    end

    call = fn request_id ->
      send_message.(%{
        "id" => request_id,
        "method" => "tools/call",
        "params" => %{
          "name" => "ck_allow_command",
          "arguments" => %{"finding_id" => id, "command" => @command}
        }
      })
    end

    send_message.(%{
      "id" => 1,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => "2025-11-25",
        "clientInfo" => %{"name" => "claude-code"},
        "capabilities" => %{"elicitation" => %{}}
      }
    })

    send_message.(%{"id" => 2, "method" => "tools/list"})
    call.(3)

    question = await(output, &(&1["method"] == "elicitation/create"))
    tools = await(output, &(&1["id"] == 2))["result"]["tools"]
    assert "ck_allow_command" in Enum.map(tools, & &1["name"])
    refute permitted?(session)

    send_message.(%{
      "id" => question["id"],
      "result" => %{"action" => "accept", "content" => %{"decision" => "allow"}}
    })

    assert await(output, &(&1["id"] == 3))["result"]["isError"] == false
    assert permitted?(session)

    # An answer that comes too late gets no reply.
    send_message.(%{"id" => "ck-ask-expired", "result" => %{"action" => "accept"}})

    # A question still open when the host goes away counts as unanswered.
    call.(4)
    await(output, &(&1["method"] == "elicitation/create" and &1["id"] != question["id"]))
    send(pid, :mcp_eof)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
    assert await(output, &(&1["id"] == 4))["result"]["isError"]
    refute output |> StringIO.contents() |> elem(1) =~ "ck-ask-expired"
  end

  defp await(output, match, tries \\ 200) do
    {_input, rendered} = StringIO.contents(output)

    found =
      rendered |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1) |> Enum.find(match)

    cond do
      found ->
        found

      tries == 0 ->
        flunk("no such message in: #{rendered}")

      true ->
        receive do
        after
          25 -> await(output, match, tries - 1)
        end
    end
  end
end
