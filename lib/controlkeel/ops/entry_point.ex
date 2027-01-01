defmodule ControlKeel.Ops.EntryPoint do
  @moduledoc false

  use Application

  alias ControlKeel.CLI

  @impl true
  def start(_type, _args) do
    if standalone_runtime?() do
      start_standalone()
    else
      ControlKeel.Application.start_link()
    end
  end

  @impl true
  def config_change(changed, _new, removed) do
    ControlKeel.Application.config_change(changed, nil, removed)
  end

  defp start_standalone do
    case CLI.parse(CLI.standalone_argv()) do
      {:ok, parsed} ->
        ensure_standalone_logger_stderr()
        maybe_prepare_stdio_mcp!(parsed)
        maybe_prepare_cli_mode!(parsed)
        maybe_prepare_machine_output!(parsed)
        maybe_prepare_non_server_endpoint!(parsed)

        if CLI.app_required?(parsed) do
          maybe_enable_server(parsed)

          with {:ok, supervisor} <- application_start_fun().() do
            if CLI.server_mode?(parsed) do
              {:ok, supervisor}
            else
              run_and_halt(parsed)
              {:ok, supervisor}
            end
          end
        else
          run_and_halt(parsed)
          {:ok, self()}
        end

      {:error, message} ->
        run_help_and_halt(message)
        {:ok, self()}
    end
  end

  defp maybe_prepare_stdio_mcp!(%{command: :mcp}) do
    # Release boot evaluates config/runtime.exs before this callback; ensure MCP
    # mode is visible to Application and mirror runtime.exs endpoint safeguards.
    System.put_env("CK_MCP_MODE", "1")

    endpoint_config = Application.get_env(:controlkeel, ControlKeelWeb.Endpoint, [])

    Application.put_env(
      :controlkeel,
      ControlKeelWeb.Endpoint,
      endpoint_config
      |> Keyword.put(:watchers, [])
      |> Keyword.put(:server, false)
      |> Keyword.put(:code_reloader, false)
    )

    # Repo SQL and Logger default to noisy stdout in dev; stdio MCP must keep
    # stdout JSON-only (see config/runtime.exs CK_MCP_MODE).
    repo_cfg = Application.get_env(:controlkeel, ControlKeel.Repo.Local) || []

    Application.put_env(
      :controlkeel,
      ControlKeel.Repo.Local,
      Keyword.put(repo_cfg, :log, false)
    )

    cloud_cfg = Application.get_env(:controlkeel, ControlKeel.CloudRepo) || []

    Application.put_env(
      :controlkeel,
      ControlKeel.CloudRepo,
      Keyword.put(cloud_cfg, :log, false)
    )

    if System.get_env("LOGGER_LEVEL") in [nil, ""] do
      Application.put_env(:logger, :level, :warning)
    end
  end

  defp maybe_prepare_stdio_mcp!(_parsed), do: :ok

  defp maybe_prepare_cli_mode!(parsed) do
    # Set CK_CLI_MODE for non-MCP, non-serve CLI commands to avoid debug SQL
    # and build friction, matching the runtime.exs configuration.
    if not mcp_command?(parsed) and not server_command?(parsed) do
      System.put_env("CK_CLI_MODE", "1")

      endpoint_config = Application.get_env(:controlkeel, ControlKeelWeb.Endpoint, [])

      Application.put_env(
        :controlkeel,
        ControlKeelWeb.Endpoint,
        endpoint_config
        |> Keyword.put(:watchers, [])
        |> Keyword.put(:code_reloader, false)
        |> Keyword.put(:live_reload, web_console_logger: false, patterns: [])
      )

      repo_cfg = Application.get_env(:controlkeel, ControlKeel.Repo.Local) || []

      Application.put_env(
        :controlkeel,
        ControlKeel.Repo.Local,
        Keyword.put(repo_cfg, :log, false)
      )

      cloud_cfg = Application.get_env(:controlkeel, ControlKeel.CloudRepo) || []

      Application.put_env(
        :controlkeel,
        ControlKeel.CloudRepo,
        Keyword.put(cloud_cfg, :log, false)
      )

      if System.get_env("LOGGER_LEVEL") in [nil, ""] do
        Application.put_env(:logger, :level, :warning)
      end
    end

    :ok
  end

  defp mcp_command?(%{command: :mcp}), do: true
  defp mcp_command?(_parsed), do: false

  defp server_command?(%{command: :serve}), do: true
  defp server_command?(_parsed), do: false

  defp maybe_prepare_machine_output!(parsed) do
    if System.get_env("LOGGER_LEVEL") in [nil, ""] and machine_output?(parsed) do
      Application.put_env(:logger, :level, :warning)
    end
  end

  defp maybe_prepare_non_server_endpoint!(parsed) do
    if CLI.app_required?(parsed) and not CLI.server_mode?(parsed) do
      endpoint_config = Application.get_env(:controlkeel, ControlKeelWeb.Endpoint, [])

      Application.put_env(
        :controlkeel,
        ControlKeelWeb.Endpoint,
        endpoint_config
        |> Keyword.put(:watchers, [])
        |> Keyword.put(:code_reloader, false)
        |> Keyword.put(:live_reload, web_console_logger: false, patterns: [])
        |> Keyword.put(:server, false)
      )
    end
  end

  defp machine_output?(%{options: options}) do
    json? = option_value(options, :json) == true
    format = option_value(options, :format)

    json? or format in ["json", :json]
  end

  defp machine_output?(_parsed), do: false

  defp option_value(options, key) when is_list(options), do: Keyword.get(options, key)
  defp option_value(options, key) when is_map(options), do: Map.get(options, key)
  defp option_value(_options, _key), do: nil

  defp ensure_standalone_logger_stderr do
    case :logger.get_handler_config(:default) do
      {:ok, %{module: :logger_std_h} = handler} ->
        current_type = handler.config |> Kernel.||(%{}) |> Map.get(:type)

        if current_type == :standard_error do
          :ok
        else
          replacement = %{
            handler
            | config: Map.put(handler.config || %{}, :type, :standard_error)
          }

          with :ok <- :logger.remove_handler(:default),
               {:ok, _handler_id} <- :logger.add_handler(:default, :logger_std_h, replacement) do
            :ok
          else
            _ -> :ok
          end
        end

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp maybe_enable_server(parsed) do
    endpoint_config = Application.get_env(:controlkeel, ControlKeelWeb.Endpoint, [])

    Application.put_env(
      :controlkeel,
      ControlKeelWeb.Endpoint,
      Keyword.put(endpoint_config, :server, CLI.server_mode?(parsed))
    )
  end

  def standalone_runtime? do
    cond do
      System.get_env("__BURRITO") not in [nil, ""] ->
        true

      Code.ensure_loaded?(Burrito.Util) and
          function_exported?(Burrito.Util, :running_standalone?, 0) ->
        Burrito.Util.running_standalone?()

      true ->
        not Code.ensure_loaded?(Mix)
    end
  end

  defp run_and_halt(parsed) do
    halt_vm(until_output_closes(fn -> execute_fun().(parsed) end))
  end

  # Once the reader is gone (`controlkeel status | head`), exit as other tools do
  # when their output closes: 128 + SIGPIPE.
  defp until_output_closes(run) do
    print_without_application_master()
    run.()
  rescue
    error in ErlangError ->
      if error.original == :terminated, do: 141, else: reraise(error, __STACKTRACE__)
  end

  # While the app starts, output passes through its application master. That stays
  # alive when the real output closes, so a print would wait forever, not fail.
  defp print_without_application_master do
    with {:application_master, _, _} <- :proc_lib.translate_initial_call(Process.group_leader()),
         user when is_pid(user) <- Process.whereis(:user) do
      Process.group_leader(self(), user)
    end
  end

  defp run_help_and_halt(message) do
    halt_vm(
      until_output_closes(fn ->
        CLI.execute(%{command: :help, options: %{}, args: []})
        IO.puts(:stderr, message)
        1
      end)
    )
  end

  defp halt_vm(exit_code) do
    halt_fun().(exit_code)
  end

  defp halt_fun do
    Application.get_env(:controlkeel, :entry_point_halt_fun, &System.halt/1)
  end

  defp execute_fun do
    Application.get_env(:controlkeel, :entry_point_execute_fun, &CLI.execute/1)
  end

  defp application_start_fun do
    Application.get_env(
      :controlkeel,
      :entry_point_application_start_fun,
      &ControlKeel.Application.start_link/0
    )
  end
end
