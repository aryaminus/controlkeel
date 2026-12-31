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
        signal("TERM", pids)
        await_exit(pids, System.monotonic_time(:millisecond) + @grace_ms)
        signal("KILL", running(pids))
    end

    :ok
  end

  def terminate_tree(_unknown), do: :ok

  @doc "Whether the process is still running. A zombie has already stopped."
  def alive?(os_pid), do: running([os_pid]) != []

  defp running(pids) do
    for {pid, _ppid, state} <- process_table(), pid in pids, state != "Z", do: pid
  end

  defp signal(_signal, []), do: :ok

  # The shell's built-in `kill`: slim containers do not ship the command.
  defp signal(signal, pids) do
    System.cmd("sh", ["-c", "kill -#{signal} #{Enum.join(pids, " ")}"], stderr_to_stdout: true)
  end

  defp await_exit(pids, deadline) do
    if running(pids) != [] and System.monotonic_time(:millisecond) < deadline do
      Process.sleep(50)
      await_exit(pids, deadline)
    end
  end

  defp descendants(root) do
    children =
      Enum.group_by(process_table(), fn {_, ppid, _} -> ppid end, fn {pid, _, _} -> pid end)

    collect(root, children)
  end

  defp collect(pid, children) do
    children |> Map.get(pid, []) |> Enum.flat_map(&[&1 | collect(&1, children)])
  end

  # `{pid, parent pid, state}` for every process. Linux is read from /proc,
  # because slim containers do not ship `ps` either.
  defp process_table do
    case Path.wildcard("/proc/[0-9]*/stat") do
      [] -> ps_table()
      paths -> Enum.flat_map(paths, &proc_entry/1)
    end
  end

  # "pid (command) state ppid ...", where the command may itself hold ") ".
  defp proc_entry(path) do
    with {:ok, stat} <- File.read(path),
         [state, ppid | _] <- stat |> String.split(") ") |> List.last() |> String.split() do
      pid = path |> Path.dirname() |> Path.basename() |> String.to_integer()
      [{pid, String.to_integer(ppid), state}]
    else
      # The process ended while the table was being read.
      _ -> []
    end
  end

  defp ps_table do
    {output, 0} = System.cmd("ps", ["-A", "-o", "pid=,ppid=,stat="])

    for line <- String.split(output, "\n", trim: true),
        [pid, ppid, state] <- [String.split(line)] do
      {String.to_integer(pid), String.to_integer(ppid), String.first(state)}
    end
  end
end
