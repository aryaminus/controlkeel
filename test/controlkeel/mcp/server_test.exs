defmodule ControlKeel.MCP.ServerTest do
  use ControlKeel.DataCase

  alias ControlKeel.MCP.Server

  import ControlKeel.MissionFixtures

  @launcher Path.expand("../../../bin/controlkeel-mcp", __DIR__)

  test "server processes framed ck_validate requests over stdio" do
    session = session_fixture()

    request =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 7,
        "method" => "tools/call",
        "params" => %{
          "name" => "ck_validate",
          "arguments" => %{
            "content" =>
              ~s(query = "SELECT * FROM users WHERE email = '" <> params["email"] <> "' OR 1=1 --"),
            "path" => "lib/query_builder.js",
            "kind" => "code",
            "session_id" => session.id
          }
        }
      })

    {:ok, input} = StringIO.open(Server.encode_frame(request))
    {:ok, output} = StringIO.open("")

    {:ok, pid} = Server.start_link(input: input, output: output)
    ref = Process.monitor(pid)

    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000

    {_input, rendered} = StringIO.contents(output)
    assert String.ends_with?(rendered, "\n")
    refute rendered =~ "Content-Length:"

    response = decode_stdio_jsonl(rendered)

    assert get_in(response, ["result", "structuredContent", "decision"]) == "block"

    assert Enum.any?(
             get_in(response, ["result", "structuredContent", "findings"]),
             &(&1["rule_id"] == "security.sql_injection")
           )
  end

  test "a slow tool does not hold up other requests, and still replies after the input closes" do
    parent = self()
    handler = "slow-tool-#{System.unique_integer([:positive])}"

    call = fn id, method, params ->
      Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params})
    end

    {:ok, output} = StringIO.open("")
    pid = start_server(output)
    ref = Process.monitor(pid)

    # Holds the first tool call at its first database query until released.
    :telemetry.attach(
      handler,
      [:control_keel, :repo, :local, :query],
      fn _event, _measurements, _metadata, _config ->
        if self() != pid and self() != parent do
          :telemetry.detach(handler)
          send(parent, {:held, self()})

          receive do
            :release -> :ok
          end
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    session = session_fixture()

    slow = %{"name" => "ck_context", "arguments" => %{"session_id" => session.id}}
    send(pid, {:mcp_payload, call.(1, "tools/call", slow)})
    assert_receive {:held, tool}, 5_000

    send(pid, {:mcp_payload, call.(2, "ping", %{})})
    send(pid, :mcp_eof)
    :sys.get_state(pid)

    assert reply_ids(output) == [2]

    send(tool, :release)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 10_000
    assert reply_ids(output) == [2, 1]
  end

  @tag :capture_log
  test "a tool call that dies is answered with an error" do
    {:ok, output} = StringIO.open("")
    pid = start_server(output)

    :sys.replace_state(pid, fn state ->
      task = Task.Supervisor.async_nolink(state.tasks, fn -> receive(do: (:never -> :ok)) end)
      Process.exit(task.pid, :kill)
      %{state | running: %{task.ref => ~s({"id":5,"method":"tools/call"})}}
    end)

    ref = Process.monitor(pid)
    send(pid, :mcp_eof)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2_000

    {_input, rendered} = StringIO.contents(output)
    assert %{"id" => 5, "error" => %{"code" => -32603}} = decode_stdio_jsonl(rendered)
  end

  @tag :capture_log
  test "MCP launcher emits only one JSONL response on real stdout" do
    tmp_db =
      Path.join(System.tmp_dir!(), "controlkeel-mcp-#{System.unique_integer([:positive])}.db")

    on_exit(fn ->
      Enum.each([tmp_db, tmp_db <> "-wal", tmp_db <> "-shm"], &File.rm/1)
    end)

    request =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 17,
        "method" => "initialize",
        "params" => %{"protocolVersion" => "2024-11-05"}
      })

    shell =
      ~S(printf '%s\n' "$MCP_REQUEST" | "$MCP_SHELL" "$MCP_LAUNCHER" --project-root "$CK_PROJECT_ROOT")

    assert {stdout, 0} =
             System.cmd("/bin/sh", ["-c", shell],
               cd: File.cwd!(),
               env: [
                 {"MCP_REQUEST", request},
                 {"MCP_LAUNCHER", @launcher},
                 {"MCP_SHELL", System.find_executable("dash") || "/bin/sh"},
                 {"CK_PROJECT_ROOT", File.cwd!()},
                 {"MIX_ENV", "test"},
                 {"CK_TEST_DB", tmp_db}
               ]
             )

    assert [line] = String.split(stdout, "\n", trim: true)
    refute stdout =~ "Content-Length:"

    assert %{
             "jsonrpc" => "2.0",
             "id" => 17,
             "result" => %{
               "protocolVersion" => "2024-11-05",
               "serverInfo" => %{"name" => "controlkeel"}
             }
           } = Jason.decode!(line)
  end

  # Temporary, because these tests watch the server stop.
  defp start_server(output) do
    {Server, start_reader: false, output: output}
    |> Supervisor.child_spec(restart: :temporary)
    |> start_supervised!()
  end

  defp reply_ids(output) do
    {_input, rendered} = StringIO.contents(output)
    for line <- String.split(rendered, "\n", trim: true), do: Jason.decode!(line)["id"]
  end

  defp decode_stdio_jsonl(output) do
    output
    |> String.trim_trailing()
    |> String.split("\n", trim: true)
    |> List.last()
    |> Jason.decode!()
  end
end
