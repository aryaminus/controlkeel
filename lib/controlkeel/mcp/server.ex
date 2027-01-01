defmodule ControlKeel.MCP.Server do
  @moduledoc false

  use GenServer

  require Logger

  alias ControlKeel.MCP.AskPerson
  alias ControlKeel.MCP.Protocol
  alias ControlKeel.Mcp.StdioAuthorization

  @max_running 8
  @answer_timeout :timer.minutes(10)

  @doc false
  def stdio_registered_name, do: :controlkeel_mcp_stdio

  def start_link(opts) when is_list(opts) do
    {name, rest} = Keyword.pop(opts, :name)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, rest, gen_opts)
  end

  def dispatch_request(server, request) do
    GenServer.call(server, {:dispatch, request})
  end

  @impl true
  def init(opts) do
    {:ok, tasks} = Task.Supervisor.start_link()

    state = %{
      tasks: tasks,
      running: %{},
      queue: :queue.new(),
      eof: false,
      can_ask: false,
      questions: %{},
      input: Keyword.get(opts, :input, :stdio),
      output: Keyword.get(opts, :output, :stdio),
      read_task: nil
    }

    state =
      if Keyword.get(opts, :start_reader, true) do
        %{state | read_task: start_reader(state.input)}
      else
        state
      end

    {:ok, state}
  end

  # A tool task waits here while the host shows its question to the person.
  @impl true
  def handle_call({:ask, _params}, _from, %{eof: true} = state),
    do: {:reply, {:error, :no_answer}, state}

  def handle_call({:ask, params}, from, state) do
    id = "ck-ask-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    request = %{"jsonrpc" => "2.0", "id" => id, "method" => "elicitation/create"}
    maybe_write_frame(Map.put(request, "params", params), state.output)
    Process.send_after(self(), {:question_expired, id}, @answer_timeout)
    {:noreply, %{state | questions: Map.put(state.questions, id, from)}}
  end

  def handle_call({:dispatch, request}, _from, state) do
    try do
      {:reply, Protocol.handle_request(request, stdio_opts()), state}
    rescue
      e ->
        Logger.error("MCP dispatch failed: #{Exception.message(e)}")
        {:reply, {:error, "Internal server error"}, state}
    catch
      :exit, e ->
        Logger.error("MCP dispatch exited: #{inspect(e)}")
        {:reply, {:error, "Internal server error"}, state}

      :throw, e ->
        Logger.error("MCP dispatch threw: #{inspect(e)}")
        {:reply, {:error, "Internal server error"}, state}
    end
  end

  # Tool calls can take minutes, so each runs in its own task and the rest of the
  # protocol keeps answering. Only this process writes, so replies never mix.
  @impl true
  def handle_info({:mcp_payload, payload}, state) do
    case Jason.decode(payload) do
      {:ok, %{"id" => id} = reply}
      when is_map_key(state.questions, id) and not is_map_key(reply, "method") ->
        {:noreply, answer_question(state, id, reply)}

      # An answer to a question that has expired.
      {:ok, %{"id" => "ck-ask-" <> _} = reply} when not is_map_key(reply, "method") ->
        {:noreply, state}

      {:ok, %{"method" => "initialize", "params" => params}} ->
        response = answer(payload)
        maybe_write_frame(response, state.output)
        agreed = get_in(response, ["result", "protocolVersion"])
        {:noreply, %{state | can_ask: AskPerson.supported?(params, agreed)}}

      {:ok, %{"method" => "tools/list"}} when state.can_ask ->
        payload |> answer() |> offer_question() |> maybe_write_frame(state.output)
        {:noreply, state}

      _ ->
        if tool_call?(payload) do
          {:noreply, start_queued(%{state | queue: :queue.in(payload, state.queue)})}
        else
          payload |> answer() |> maybe_write_frame(state.output)
          {:noreply, state}
        end
    end
  end

  def handle_info({:question_expired, id}, state), do: {:noreply, answer_question(state, id, %{})}

  # The input can close while tools are still working; their replies are owed.
  # Nobody can answer an open question any more.
  def handle_info(:mcp_eof, state) do
    state = Enum.reduce(Map.keys(state.questions), state, &answer_question(&2, &1, %{}))
    stop_when_done(%{state | eof: true})
  end

  def handle_info({ref, response}, %{running: running} = state) when is_map_key(running, ref) do
    Process.demonitor(ref, [:flush])
    maybe_write_frame(response, state.output)
    finish_task(ref, state)
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{read_task: {_, ref}} = state) do
    {:noreply, %{state | read_task: nil}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{running: running} = state)
      when is_map_key(running, ref) do
    Logger.error("MCP tool call stopped: #{inspect(reason)}")
    maybe_write_frame(internal_error(running[ref]), state.output)
    finish_task(ref, state)
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp answer_question(state, id, reply) do
    {from, questions} = Map.pop(state.questions, id)

    if from do
      result = if is_map(reply["result"]), do: {:ok, reply["result"]}, else: {:error, :no_answer}
      GenServer.reply(from, result)
    end

    %{state | questions: questions}
  end

  defp offer_question(%{"result" => %{"tools" => tools}} = response),
    do: put_in(response, ["result", "tools"], tools ++ [AskPerson.tool()])

  defp offer_question(response), do: response

  defp finish_task(ref, state) do
    stop_when_done(start_queued(%{state | running: Map.delete(state.running, ref)}))
  end

  defp stop_when_done(%{eof: true, running: running} = state) when running == %{},
    do: {:stop, :normal, state}

  defp stop_when_done(state), do: {:noreply, state}

  defp start_queued(state) do
    with true <- map_size(state.running) < @max_running,
         {{:value, payload}, queue} <- :queue.out(state.queue) do
      server = self()
      can_ask = state.can_ask

      task =
        Task.Supervisor.async_nolink(state.tasks, fn ->
          if can_ask, do: ask_or_answer(payload, server), else: answer(payload)
        end)

      start_queued(%{state | queue: queue, running: Map.put(state.running, task.ref, payload)})
    else
      _ -> state
    end
  end

  defp ask_or_answer(payload, server) do
    tool = AskPerson.tool_name()

    case Jason.decode!(payload) do
      %{"id" => id, "params" => %{"name" => ^tool} = params} ->
        ask_person(id, params["arguments"] || %{}, server)

      _ ->
        answer(payload)
    end
  end

  defp ask_person(id, arguments, server) do
    root = stdio_project_root()
    ask = &GenServer.call(server, {:ask, &1}, :infinity)

    outcome =
      with :ok <- StdioAuthorization.authorize_tool_call(root, AskPerson.tool_name(), arguments) do
        AskPerson.call(arguments, root, ask)
      end

    {text, error?} =
      case outcome do
        {:ok, text} -> {text, false}
        {:error, {:forbidden, text}} -> {text, true}
        {:error, text} -> {text, true}
      end

    result = %{"content" => [%{"type" => "text", "text" => text}], "isError" => error?}
    %{"jsonrpc" => "2.0", "id" => id, "result" => result}
  end

  defp answer(payload) do
    Protocol.handle_json(payload, stdio_opts())
  rescue
    e ->
      Logger.error("MCP payload handling failed: #{Exception.message(e)}")
      internal_error(payload)
  catch
    kind, reason ->
      Logger.error("MCP payload handling failed: #{inspect({kind, reason})}")
      internal_error(payload)
  end

  defp tool_call?(payload) do
    case Jason.decode(payload) do
      {:ok, requests} ->
        requests |> List.wrap() |> Enum.any?(&match?(%{"method" => "tools/call"}, &1))

      _ ->
        false
    end
  end

  # Without a reply the host would wait for its own timeout.
  defp internal_error(payload) do
    case Jason.decode(payload) do
      {:ok, requests} when is_list(requests) ->
        for %{"id" => id} <- requests, do: error_reply(id)

      {:ok, %{"id" => id}} ->
        error_reply(id)

      _ ->
        :no_response
    end
  end

  defp error_reply(id) do
    %{
      "jsonrpc" => "2.0",
      "id" => id,
      "error" => %{"code" => -32603, "message" => "Internal error"}
    }
  end

  defp maybe_write_frame(:no_response, _output), do: :ok

  defp maybe_write_frame(response, output) do
    payload = Jason.encode!(response, escape: :unicode_safe)
    frame = encode_frame(payload)
    write_binary(output, frame)
  end

  defp start_reader(input) do
    parent = self()

    {:ok, pid} =
      Task.start_link(fn ->
        # MCP stdio: newline-delimited JSON-RPC (modelcontextprotocol.io).
        _ = :io.setopts(binary: true, encoding: :utf8)
        read_loop(parent, input)
      end)

    ref = Process.monitor(pid)
    {pid, ref}
  end

  defp read_loop(parent, input) do
    case read_frame(input) do
      {:ok, payload} ->
        send(parent, {:mcp_payload, payload})
        read_loop(parent, input)

      :eof ->
        send(parent, :mcp_eof)

      {:error, reason} ->
        send(
          parent,
          {:mcp_payload,
           Jason.encode!(%{
             "jsonrpc" => "2.0",
             "id" => nil,
             "error" => %{"code" => -32700, "message" => "Invalid frame: #{inspect(reason)}"}
           })}
        )

        send(parent, :mcp_eof)
    end
  end

  defp read_frame(input) do
    case IO.read(input, :line) do
      :eof ->
        :eof

      line when is_binary(line) ->
        line = String.trim(line)
        if line == "", do: read_frame(input), else: {:ok, line}
    end
  end

  @doc """
  Encodes one MCP stdio message: JSON bytes plus a trailing newline (MCP spec).
  """
  def encode_frame(payload) when is_binary(payload) do
    payload <> "\n"
  end

  # Use IO.binwrite/2 for :stdio so data goes through the same user I/O path as
  # IO.read/2 in the reader task. :file.write + :file.sync on :standard_io has
  # caused long stalls on some piped MCP hosts (Cursor ~10s abort window).
  defp write_binary(:stdio, data) do
    IO.binwrite(:stdio, data)
  end

  defp write_binary(device, data) do
    case :file.write(device, data) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # project_root drives adaptive tool-group selection; authorize applies the
  # stdio authorization chain (workspace tool policy, guardrails, audit trail)
  # so a local agent cannot run tools ungoverned. See StdioAuthorization.
  defp stdio_opts do
    project_root = stdio_project_root()

    [
      project_root: project_root,
      authorize: StdioAuthorization.authorize_fun(project_root)
    ]
  end

  defp stdio_project_root do
    try do
      case System.get_env("CK_PROJECT_ROOT") do
        v when is_binary(v) and v != "" ->
          v |> String.trim() |> Path.expand()

        _ ->
          File.cwd!()
      end
    rescue
      _ -> System.tmp_dir!()
    catch
      :exit, _ -> System.tmp_dir!()
      :throw, _ -> System.tmp_dir!()
    end
  end
end
