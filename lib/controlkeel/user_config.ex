defmodule ControlKeel.UserConfig do
  @moduledoc """
  Reads configuration files that belong to the user before ControlKeel adds
  its own entry to them.

  A file that exists but cannot be understood raises instead of reading as
  empty: writing back an "empty" config would erase the user's settings.
  """

  defmodule Error do
    @moduledoc "A user's config file could not be read or understood."
    defexception [:message]
  end

  @doc "Returns the file's top-level map, or `%{}` when it is missing or blank."
  def read_map!(path, format \\ :json) do
    case File.read(path) do
      {:ok, contents} ->
        if String.trim(contents) == "", do: %{}, else: decode!(contents, path, format)

      {:error, :enoent} ->
        %{}

      {:error, reason} ->
        raise Error,
              "Could not read #{path}: #{:file.format_error(reason)}. ControlKeel left it unchanged."
    end
  end

  defp decode!(contents, path, format) do
    case decode(contents, format) do
      {:ok, %{} = map} ->
        map

      # A YAML file holding only comments.
      {:ok, nil} when format == :yaml ->
        %{}

      _ ->
        raise Error,
              "#{path} is not plain #{format |> to_string() |> String.upcase()} that ControlKeel can edit safely, so it was left unchanged. " <>
                "Fix the file (comments are not supported in JSON), then run the command again."
    end
  end

  defp decode(contents, :json), do: Jason.decode(contents)
  defp decode(contents, :yaml), do: YamlElixir.read_from_string(contents)
end
