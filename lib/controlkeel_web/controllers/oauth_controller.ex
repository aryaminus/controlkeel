defmodule ControlKeelWeb.OAuthController do
  use ControlKeelWeb, :controller

  alias ControlKeel.Mcp.ProtocolAccess

  def token(conn, params) do
    with :ok <- require_grant_type(params),
         {:ok, client_id, client_secret} <- client_credentials(conn, params),
         {:ok, service_account} <- ProtocolAccess.authenticate_client(client_id, client_secret),
         {:ok, granted_scopes, resource} <-
           ProtocolAccess.grant_scopes(
             service_account,
             Map.get(params, "scope"),
             Map.get(params, "resource")
           ),
         {:ok, access_token, resource} <-
           ProtocolAccess.issue_access_token(service_account, granted_scopes, resource.id) do
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("pragma", "no-cache")
      |> json(%{
        access_token: access_token,
        token_type: "Bearer",
        expires_in: ProtocolAccess.token_ttl_seconds(),
        scope: Enum.join(granted_scopes, " "),
        resource: resource.audience
      })
    else
      {:error, :unsupported_grant_type} ->
        oauth_error(
          conn,
          :bad_request,
          "unsupported_grant_type",
          "Only client_credentials is supported."
        )

      {:error, reason} when reason in [:missing_client, :unauthorized] ->
        invalid_client(conn, reason)

      {:error, :invalid_scope} ->
        oauth_error(conn, :bad_request, "invalid_scope", "Requested scopes are not allowed.")

      {:error, :invalid_resource} ->
        oauth_error(conn, :bad_request, "invalid_target", "Requested resource is not supported.")
    end
  end

  # An unknown, expired or foreign token also answers 200, as RFC 7009 asks.
  def revoke(conn, params) do
    with {:ok, client_id, client_secret} <- client_credentials(conn, params),
         {:ok, service_account} <- ProtocolAccess.authenticate_client(client_id, client_secret),
         %{"token" => token} when is_binary(token) and token != "" <- params do
      :ok = ProtocolAccess.revoke_access_token(service_account, token)

      conn |> put_resp_header("cache-control", "no-store") |> json(%{})
    else
      {:error, reason} -> invalid_client(conn, reason)
      _ -> oauth_error(conn, :bad_request, "invalid_request", "The token is required.")
    end
  end

  defp invalid_client(conn, :missing_client),
    do: oauth_error(conn, :unauthorized, "invalid_client", "Client credentials are required.")

  defp invalid_client(conn, _reason),
    do: oauth_error(conn, :unauthorized, "invalid_client", "Client credentials are invalid.")

  defp require_grant_type(%{"grant_type" => "client_credentials"}), do: :ok
  defp require_grant_type(_params), do: {:error, :unsupported_grant_type}

  defp client_credentials(conn, params) do
    case parse_basic_auth(conn) do
      {:ok, client_id, client_secret} ->
        {:ok, client_id, client_secret}

      _ ->
        with client_id when is_binary(client_id) and client_id != "" <-
               Map.get(params, "client_id"),
             client_secret when is_binary(client_secret) and client_secret != "" <-
               Map.get(params, "client_secret") do
          {:ok, client_id, client_secret}
        else
          _ -> {:error, :missing_client}
        end
    end
  end

  defp parse_basic_auth(conn) do
    case get_req_header(conn, "authorization") do
      ["Basic " <> encoded] ->
        with {:ok, decoded} <- Base.decode64(encoded),
             [client_id, client_secret] <- String.split(decoded, ":", parts: 2),
             true <- client_id != "" and client_secret != "" do
          {:ok, client_id, client_secret}
        else
          _ -> {:error, :missing_client}
        end

      _ ->
        {:error, :missing_client}
    end
  end

  defp oauth_error(conn, status, error, description) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("pragma", "no-cache")
    |> put_resp_header("www-authenticate", ~s(Basic realm="controlkeel"))
    |> put_status(status)
    |> json(%{error: error, error_description: description})
  end
end
