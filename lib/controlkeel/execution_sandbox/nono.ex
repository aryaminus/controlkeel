defmodule ControlKeel.ExecutionSandbox.Nono do
  @moduledoc false

  @behaviour ControlKeel.ExecutionSandbox

  alias ControlKeel.ExecutionSandbox.Local

  @probe_ms 15_000
  @default_profile "auto"
  @default_allow_cwd true
  @default_allow_net false
  @default_rollback true

  @impl true
  def run(command, args, opts) do
    nono_args = build_nono_args(command, args, Keyword.get(opts, :cwd), opts)
    run_opts = Keyword.take(opts, [:env, :cwd, :timeout_ms, :result_path, :heartbeat_path])

    case Local.run("nono", nono_args, run_opts) do
      {:ok, run} -> {:ok, run}
      {:error, reason} -> {:error, {:nono_execution_failed, inspect(reason)}}
    end
  end

  @impl true
  def available? do
    case Local.run("nono", ["--version"], timeout_ms: @probe_ms) do
      {:ok, %{output: output, exit_status: 0}} -> String.trim(output) != ""
      _ -> false
    end
  end

  @impl true
  def adapter_name, do: "nono"

  defp build_nono_args(command, args, cwd, opts) do
    config = read_nono_config()
    profile = Keyword.get(opts, :nono_profile, Map.get(config, "profile", @default_profile))

    allow_cwd? =
      Keyword.get(opts, :nono_allow_cwd, Map.get(config, "allow_cwd", @default_allow_cwd))

    allow_net? =
      Keyword.get(opts, :nono_allow_net, Map.get(config, "allow_net", @default_allow_net))

    rollback? = Keyword.get(opts, :nono_rollback, Map.get(config, "rollback", @default_rollback))
    extra_allow = Keyword.get(opts, :nono_allow, Map.get(config, "allow", []))

    ["run"] ++
      profile_args(profile, command) ++
      maybe_allow_cwd(cwd, allow_cwd?) ++
      allow_flags(extra_allow) ++
      rollback_flags(rollback?) ++
      maybe_allow_net(allow_net?) ++ ["--", command] ++ args
  end

  defp profile_args("auto", command) do
    case inferred_profile(command) do
      nil -> []
      profile -> ["--profile", profile]
    end
  end

  defp profile_args(profile, _command) when is_binary(profile) and profile != "" do
    ["--profile", profile]
  end

  defp profile_args(_, _command), do: []

  defp maybe_allow_cwd(cwd, true) when is_binary(cwd) and cwd != "", do: ["--allow-cwd"]
  defp maybe_allow_cwd(_, _), do: []

  defp allow_flags(paths) when is_list(paths) do
    Enum.flat_map(paths, fn
      path when is_binary(path) and path != "" -> ["--allow", path]
      _ -> []
    end)
  end

  defp allow_flags(_), do: []

  defp rollback_flags(true), do: ["--rollback"]
  defp rollback_flags(false), do: ["--no-rollback"]
  defp rollback_flags(_), do: []

  defp maybe_allow_net(true), do: ["--allow-net"]
  defp maybe_allow_net(_), do: []

  defp inferred_profile(command) do
    case Path.basename(command) do
      "claude" -> "claude-code"
      "codex" -> "codex"
      "opencode" -> "opencode"
      "swival" -> "swival"
      _ -> nil
    end
  end

  defp read_nono_config do
    path = ControlKeel.Runtime.Paths.config_path()

    case File.read(path) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, %{"execution_sandbox_nono" => %{} = config}} -> config
          _ -> %{}
        end

      _ ->
        %{}
    end
  end
end
