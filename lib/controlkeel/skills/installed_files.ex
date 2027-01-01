defmodule ControlKeel.Skills.InstalledFiles do
  @moduledoc """
  Remembers what ControlKeel wrote into folders the user also keeps files in.

  Host folders are shared, and neither a file's name nor its text proves who
  wrote it. The record holds each installed file's hash, so a file counts as
  ControlKeel's only while it is exactly what ControlKeel put there.
  """

  @bundles "/controlkeel/dist/"
  @record "installed-files.json"

  @doc "Runs `fun` with the project's record and saves what it returns."
  def update(source, fun) do
    path = record_path(source)
    before = read(path)
    updated = fun.(before)

    if path && updated != before do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, Jason.encode!(updated, pretty: true) <> "\n")
    end

    :ok
  end

  @doc "Whether the project's record knows this file, edited or not."
  def recorded?(source, path),
    do: source |> record_path() |> read() |> Map.has_key?(Path.expand(path))

  @doc "Whether the project's record knows this file and nobody has edited it."
  def untouched?(source, path),
    do: source |> record_path() |> read() |> unchanged?(path)

  def record(installed, path), do: Map.put(installed, Path.expand(path), hash(path))

  @doc "Whether the file is still exactly as ControlKeel installed it."
  def unchanged?(installed, path) do
    recorded = installed[Path.expand(path)]
    recorded != nil and File.regular?(path) and recorded == hash(path)
  end

  @doc "A staged file's path inside its bundle."
  def path_in_bundle(source) do
    case split(source) do
      [_project, rest] -> rest |> Path.split() |> Enum.drop(1) |> Path.join()
      _ -> source
    end
  end

  defp record_path(source) do
    case split(source) do
      [project, _rest] -> Path.join([project, "controlkeel", @record])
      _ -> nil
    end
  end

  # The last occurrence: the project itself may live under such a path.
  defp split(source) do
    case source |> Path.expand() |> String.split(@bundles) do
      [_only] -> nil
      parts -> [parts |> Enum.drop(-1) |> Enum.join(@bundles), List.last(parts)]
    end
  end

  defp read(nil), do: %{}

  defp read(path) do
    with {:ok, body} <- File.read(path), {:ok, %{} = installed} <- Jason.decode(body) do
      installed
    else
      # Without a record nothing is known to be ours, so nothing is replaced.
      _ -> %{}
    end
  end

  defp hash(path), do: :sha256 |> :crypto.hash(File.read!(path)) |> Base.encode16(case: :lower)
end
