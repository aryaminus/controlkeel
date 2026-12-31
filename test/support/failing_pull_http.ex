defmodule ControlKeel.FailingPullHTTP do
  @moduledoc "Cloud sync HTTP stub that accepts pushes and rejects pulls."

  def post(url, _opts) do
    if String.ends_with?(url, "/pull"),
      do: {:ok, %{status: 503, body: %{}}},
      else: {:ok, %{status: 200, body: %{}}}
  end
end
