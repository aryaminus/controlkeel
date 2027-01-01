defmodule ControlKeel.Runtime.PrivateFileTest do
  use ExUnit.Case, async: false

  import Bitwise

  alias ControlKeel.ProviderBroker
  alias ControlKeel.Repo.Local
  alias ControlKeel.Runtime.Defaults
  alias ControlKeel.Runtime.PrivateFile

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    saved = Map.new(~w(CONTROLKEEL_HOME SECRET_KEY_BASE), &{&1, System.get_env(&1)})
    System.put_env("CONTROLKEEL_HOME", tmp_dir)
    System.delete_env("SECRET_KEY_BASE")

    on_exit(fn ->
      Enum.each(saved, fn {name, value} ->
        if value, do: System.put_env(name, value), else: System.delete_env(name)
      end)
    end)
  end

  defp mode(path), do: File.stat!(path).mode &&& 0o777

  test "the generated secret key is owner-only, and an older one is tightened" do
    secret = Defaults.secret_key_base()
    path = Path.join(Defaults.app_data_dir(), "secret_key_base")
    assert mode(path) == 0o600

    File.chmod!(path, 0o644)
    assert Defaults.secret_key_base() == secret
    assert mode(path) == 0o600
  end

  test "the provider key file is owner-only" do
    assert {:ok, _config} = ProviderBroker.set_key("openai", "example-key")
    assert mode(ControlKeel.Runtime.Paths.config_path()) == 0o600
  end

  @tag skip: Local.__adapter__() != Ecto.Adapters.SQLite3
  test "a new database and its side files are owner-only", %{tmp_dir: tmp_dir} do
    path = Path.join([tmp_dir, "new", "controlkeel.db"])
    options = [name: nil, database: path, pool: DBConnection.ConnectionPool, pool_size: 1]

    repo = start_supervised!({Local, options})
    Ecto.Adapters.SQL.query!(repo, "CREATE TABLE example (id INTEGER)", [])

    for suffix <- ["", "-wal", "-shm"], do: assert(mode(path <> suffix) == 0o600)
  end

  test "a path that cannot be prepared does not raise", %{tmp_dir: tmp_dir} do
    file = Path.join(tmp_dir, "file")
    File.write!(file, "")

    assert PrivateFile.protect(Path.join(tmp_dir, "missing")) == :ok
    assert PrivateFile.protect_database(Path.join(file, "below/a/file.db")) == :ok
  end
end
