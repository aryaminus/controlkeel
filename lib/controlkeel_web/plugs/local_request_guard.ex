defmodule ControlKeelWeb.Plugs.LocalRequestGuard do
  @moduledoc """
  Keeps other websites out of the local app, which has no login.

  In local mode a request must name this machine (or a configured host) in its
  `Host` header, and a request that changes state or opens a WebSocket must not
  carry another site's `Origin`. Command-line tools and agents send no `Origin`,
  so they are unaffected. Hosted modes authenticate instead and are not checked.

  Allowed besides loopback names: `PHX_HOST` and the comma-separated
  `CONTROLKEEL_ALLOWED_HOSTS`.
  """

  @behaviour Plug

  import Plug.Conn

  alias ControlKeel.Runtime.Defaults
  alias ControlKeel.Runtime.Mode

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    cond do
      Mode.current() != :local ->
        conn

      not allowed_host?(conn.host) ->
        reject(conn, "Host not allowed. Set PHX_HOST or CONTROLKEEL_ALLOWED_HOSTS to allow it.")

      checks_origin?(conn) and not Enum.all?(get_req_header(conn, "origin"), &own?(&1, conn)) ->
        reject(conn, "Cross-origin request refused.")

      true ->
        conn
    end
  end

  defp checks_origin?(conn) do
    conn.method not in ["GET", "HEAD", "OPTIONS"] or get_req_header(conn, "upgrade") != []
  end

  # Another local web app on a different port is still another site. A configured
  # host may sit behind a proxy with its own scheme and port, so only its name counts.
  defp own?(origin, conn) do
    uri = URI.parse(origin)
    host = String.downcase(uri.host || "")

    {host, uri.port} == {String.downcase(conn.host), conn.port} or
      (host in configured_hosts() and not loopback?(host))
  end

  defp allowed_host?(host) do
    host = String.downcase(host)
    loopback?(host) or host in configured_hosts()
  end

  defp configured_hosts do
    [
      Defaults.endpoint_url_config()[:host]
      | Application.get_env(:controlkeel, :local_allowed_hosts, [])
    ]
    |> Enum.map(&String.downcase/1)
  end

  defp loopback?("localhost"), do: true

  defp loopback?(host) do
    address = host |> String.trim_leading("[") |> String.trim_trailing("]")

    case :inet.parse_strict_address(String.to_charlist(address)) do
      {:ok, {127, _, _, _}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
      _ -> false
    end
  end

  defp reject(conn, message) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(403, message)
    |> halt()
  end
end
