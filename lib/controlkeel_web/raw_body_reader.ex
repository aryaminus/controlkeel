defmodule ControlKeelWeb.RawBodyReader do
  @moduledoc """
  Keeps the raw request body for the proxy. A body over the parser's `:length`
  comes back as `:more`, which `Plug.Parsers` turns into a 413.
  """

  def read_body(conn, opts) do
    with {:ok, body, conn} <- Plug.Conn.read_body(conn, opts) do
      {:ok, body, put_in(conn.private[:raw_body], body)}
    end
  end
end
