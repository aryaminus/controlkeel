defmodule ControlKeel.OsProcess do
  @moduledoc """
  Stops an external process together with everything it started.

  Closing a port only closes its pipes: the child is not signalled and keeps
  running, so a run that must end has to be terminated explicitly.
  """

  @grace_ms 1_000

  @doc "Asks the process tree to exit, then kills whatever is left."
  def terminate_tree(os_pid) when is_integer(os_pid) and os_pid > 0 do
    case :os.type() do
      {:win32, _} ->
        System.cmd("taskkill", ["/PID", to_string(os_pid), "/T", "/F"], stderr_to_stdout: true)

      _ ->
        # Listed before signalling: orphans are re-parented and cannot be found later.
        pids = [os_pid | descendants(os_pid)]
        signal("-TERM", pids)
        await_exit(pids, System.monotonic_time(:millisecond) + @grace_ms)
        signal("-KILL", Enum.filter(pids, &alive?/1))
    end

    :ok
  rescue
    # No `kill`, `ps` or `taskkill` on this system: nothing more can be done.
    ErlangError -> :ok
  end

  def terminate_tree(_unknown), do: :ok

  @doc "Whether a process with this id exists."
  def alive?(os_pid) do
    match?({_, 0}, System.cmd("kill", ["-0", to_string(os_pid)], stderr_to_stdout: true))
  end

  defp signal(_signal, []), do: :ok

  defp signal(signal, pids),
    do: System.cmd("kill", [signal | Enum.map(pids, &to_string/1)], stderr_to_stdout: true)

  defp await_exit(pids, deadline) do
    if Enum.any?(pids, &alive?/1) and System.monotonic_time(:millisecond) < deadline do
      Process.sleep(50)
      await_exit(pids, deadline)
    end
  end

  defp descendants(root) do
    {output, 0} = System.cmd("ps", ["-A", "-o", "pid=,ppid="])

    children =
      output
      |> String.split("\n", trim: true)
      |> Enum.map(fn line -> line |> String.split() |> Enum.map(&String.to_integer/1) end)
      |> Enum.group_by(fn [_pid, ppid] -> ppid end, fn [pid, _ppid] -> pid end)

    collect(root, children)
  end

  defp collect(pid, children) do
    children |> Map.get(pid, []) |> Enum.flat_map(&[&1 | collect(&1, children)])
  end
end
