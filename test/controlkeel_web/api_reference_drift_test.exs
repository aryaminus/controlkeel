defmodule ControlKeelWeb.ApiReferenceDriftTest do
  use ExUnit.Case, async: true

  @doc_path Path.expand("../../docs/api-reference.md", __DIR__)

  test "every documented METHOD /path in docs/api-reference.md exists in ControlKeelWeb.Router" do
    doc = File.read!(@doc_path)

    documented =
      Regex.scan(~r/`(GET|POST|PUT|PATCH|DELETE)\s+(\/[^`\s]+)`/, doc)
      |> Enum.map(fn [_, verb, path] -> {String.downcase(verb), path} end)
      |> Enum.uniq()

    assert documented != [], "expected documented routes in docs/api-reference.md"

    router_routes =
      ControlKeelWeb.Router.__routes__()
      |> Enum.map(fn route -> {to_string(route.verb), route.path} end)
      |> MapSet.new()

    missing =
      Enum.reject(documented, fn {verb, path} ->
        MapSet.member?(router_routes, {verb, path})
      end)

    assert missing == [],
           "docs/api-reference.md documents routes missing from ControlKeelWeb.Router: #{inspect(missing)}"
  end
end
