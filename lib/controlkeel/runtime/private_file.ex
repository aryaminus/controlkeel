defmodule ControlKeel.Runtime.PrivateFile do
  @moduledoc """
  Keeps local secrets and databases readable by their owner only.

  Setting the mode is best effort: some filesystems have no modes, and the app
  must still start there.
  """

  @doc "Writes a file, restricting it before the contents go in."
  def write(path, contents) do
    with :ok <- File.touch(path) do
      protect(path)
      File.write(path, contents)
    end
  end

  @doc "Makes an existing file readable and writable by its owner only."
  def protect(path) do
    _ = File.chmod(path, 0o600)
    :ok
  end

  @doc """
  Prepares a SQLite database before it is opened. SQLite gives new `-wal` and
  `-shm` files the database's own mode, so only existing ones need changing.
  """
  def protect_database(path) do
    with false <- File.exists?(path),
         :ok <- File.mkdir_p(Path.dirname(path)) do
      File.touch(path)
    end

    Enum.each(["", "-wal", "-shm"], &protect(path <> &1))
  end
end
