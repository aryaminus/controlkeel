defmodule ControlKeel.Mcp.ProtocolAccess do
  @moduledoc false

  alias ControlKeel.Platform
  alias ControlKeel.Platform.ServiceAccount
  alias ControlKeelWeb.Endpoint

  @token_salt "protocol-access"
  @default_token_ttl 3_600
  @protocol_scopes ~w(
    mcp:access
    a2a:access
    context:read
    proofs:read
    memory:read
    cost:read
    outcome:read
    validate:run
    memory:write
    regression:write
    outcome:write
    finding:write
    budget:write
    review:read
    review:write
    review:respond
    route:read
    skills:read
    delegate:run
  )

  def protocol_scopes, do: @protocol_scopes

  def token_ttl_seconds do
    Application.get_env(:controlkeel, :protocol_access_token_ttl_seconds, @default_token_ttl)
  end

  def oauth_client_id(%ServiceAccount{id: id}), do: oauth_client_id(id)
  def oauth_client_id(id) when is_integer(id), do: "ck-sa-#{id}"

  def authenticate_client(client_id, client_secret)
      when is_binary(client_id) and is_binary(client_secret) do
    with {:ok, expected_id} <- parse_client_id(client_id),
         {:ok, service_account} <- Platform.authenticate_service_account(client_secret),
         true <- service_account.id == expected_id || {:error, :unauthorized} do
      {:ok, service_account}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  def grant_scopes(%ServiceAccount{} = service_account, requested_scope, resource_input) do
    with {:ok, resource} <- normalize_resource(resource_input) do
      available_scopes = available_scopes(service_account)

      granted_scopes =
        requested_scope
        |> requested_scopes()
        |> case do
          [] -> available_scopes
          requested -> requested
        end

      cond do
        granted_scopes == [] ->
          {:error, :invalid_scope}

        not Enum.all?(granted_scopes, &(&1 in available_scopes)) ->
          {:error, :invalid_scope}

        resource.access_scope not in granted_scopes ->
          {:error, :invalid_scope}

        true ->
          {:ok, granted_scopes, resource}
      end
    end
  end

  def issue_access_token(%ServiceAccount{} = service_account, scopes, resource_input) do
    with {:ok, resource} <- normalize_resource(resource_input) do
      claims = %{
        "service_account_id" => service_account.id,
        "workspace_id" => service_account.workspace_id,
        "scopes" => scopes,
        "aud" => resource.audience,
        "resource" => resource.id,
        "sa_ver" => service_account |> signed_in_hash() |> token_version(),
        "jti" => 16 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
      }

      {:ok, Phoenix.Token.sign(Endpoint, @token_salt, claims), resource}
    end
  end

  def verify_access_token(token, resource_input, required_scopes \\ [])
      when is_binary(token) and is_list(required_scopes) do
    with {:ok, resource} <- normalize_resource(resource_input),
         {:ok, claims} <-
           Phoenix.Token.verify(Endpoint, @token_salt, token, max_age: token_ttl_seconds()),
         {:ok, service_account} <- verify_active_service_account(claims),
         :ok <- verify_not_revoked(claims),
         :ok <- verify_audience(claims, resource),
         :ok <- verify_scope_membership(claims, required_scopes) do
      {:ok,
       %{
         service_account: service_account,
         scopes: Map.get(claims, "scopes", []),
         resource: resource.id,
         audience: resource.audience,
         claims: claims
       }}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Revokes one access token of `service_account` before it expires. Any other
  token is left alone; the answer is the same, so it reveals nothing.
  """
  def revoke_access_token(%ServiceAccount{id: id} = service_account, token)
      when is_binary(token) do
    ttl = token_ttl_seconds()

    case Phoenix.Token.verify(Endpoint, @token_salt, token, max_age: ttl) do
      {:ok, %{"service_account_id" => ^id, "jti" => jti}} when is_binary(jti) ->
        Platform.revoke_access_token(
          service_account,
          jti,
          DateTime.add(DateTime.utc_now(), ttl, :second)
        )

      _ ->
        :ok
    end
  end

  def protected_resource_metadata(resource_input) do
    {:ok, resource} = normalize_resource(resource_input)

    %{
      "resource" => resource.audience,
      "authorization_servers" => [issuer()],
      "scopes_supported" => @protocol_scopes,
      "bearer_methods_supported" => ["header"],
      "resource_documentation" => Endpoint.url() <> "/docs/getting-started"
    }
  end

  def authorization_server_metadata do
    %{
      "issuer" => issuer(),
      "token_endpoint" => Endpoint.url() <> "/oauth/token",
      "revocation_endpoint" => Endpoint.url() <> "/oauth/revoke",
      "revocation_endpoint_auth_methods_supported" => [
        "client_secret_basic",
        "client_secret_post"
      ],
      "grant_types_supported" => ["client_credentials"],
      "token_endpoint_auth_methods_supported" => ["client_secret_basic", "client_secret_post"],
      "scopes_supported" => @protocol_scopes
    }
  end

  def challenge_header(resource_input, opts \\ []) do
    {:ok, resource} = normalize_resource(resource_input)

    attributes =
      [{"realm", "controlkeel"}] ++
        challenge_resource_metadata(resource, opts) ++ challenge_error_attributes(opts)

    "Bearer " <>
      Enum.map_join(attributes, ", ", fn {key, value} -> ~s(#{key}="#{value}") end)
  end

  def normalize_resource(nil), do: normalize_resource("mcp")

  def normalize_resource(resource) when is_binary(resource) do
    trimmed = String.trim(resource)
    base = Endpoint.url()

    cond do
      trimmed in ["", "mcp"] ->
        {:ok,
         %{
           id: "mcp",
           audience: base <> "/mcp",
           access_scope: "mcp:access",
           metadata_path: "/.well-known/oauth-protected-resource/mcp"
         }}

      trimmed == base <> "/mcp" ->
        normalize_resource("mcp")

      trimmed == "a2a" ->
        {:ok,
         %{
           id: "a2a",
           audience: base <> "/a2a",
           access_scope: "a2a:access",
           metadata_path: "/.well-known/oauth-protected-resource/mcp"
         }}

      trimmed == base <> "/a2a" ->
        normalize_resource("a2a")

      true ->
        {:error, :invalid_resource}
    end
  end

  defp requested_scopes(nil), do: []
  defp requested_scopes(""), do: []

  defp requested_scopes(value) when is_binary(value) do
    value
    |> String.split(~r/[\s,]+/, trim: true)
    |> Enum.uniq()
  end

  defp available_scopes(%ServiceAccount{} = service_account) do
    scopes = ServiceAccount.scope_list(service_account)

    if "admin" in scopes or "*" in scopes do
      @protocol_scopes
    else
      Enum.filter(@protocol_scopes, &ControlKeel.Authz.Scopes.matches?(scopes, &1))
    end
  end

  defp parse_client_id("ck-sa-" <> rest) do
    case Integer.parse(rest) do
      {id, ""} -> {:ok, id}
      _ -> {:error, :unauthorized}
    end
  end

  defp parse_client_id(_other), do: {:error, :unauthorized}

  defp verify_active_service_account(%{"service_account_id" => id} = claims)
       when is_integer(id) do
    case Platform.get_service_account(id) do
      %ServiceAccount{} = account ->
        # Re-checked on every request, so both service account expiry and
        # token rotation immediately cut off outstanding OAuth access tokens.
        if ServiceAccount.usable?(account) and token_version_matches?(claims, account) do
          {:ok, account}
        else
          {:error, :unauthorized}
        end

      _ ->
        {:error, :unauthorized}
    end
  end

  defp verify_active_service_account(_claims), do: {:error, :unauthorized}

  defp verify_not_revoked(%{"jti" => jti}) when is_binary(jti) do
    if Platform.access_token_revoked?(jti), do: {:error, :unauthorized}, else: :ok
  end

  defp verify_not_revoked(_claims), do: {:error, :unauthorized}

  # An access token obtained with a replaced secret stops working with that secret.
  defp signed_in_hash(%ServiceAccount{superseded_token: true} = account),
    do: account.previous_token_hash

  defp signed_in_hash(%ServiceAccount{} = account), do: account.token_hash

  defp token_version(hash) when is_binary(hash) do
    :crypto.hash(:sha256, hash) |> Base.url_encode64(padding: false)
  end

  defp token_version(_), do: ""

  defp token_version_matches?(%{"sa_ver" => claimed}, %ServiceAccount{} = account)
       when is_binary(claimed) do
    Plug.Crypto.secure_compare(claimed, token_version(account.token_hash)) or
      (ServiceAccount.previous_token_valid?(account) and
         Plug.Crypto.secure_compare(claimed, token_version(account.previous_token_hash)))
  end

  defp token_version_matches?(_claims, _account), do: false

  defp verify_audience(%{"aud" => audience}, %{audience: audience}), do: :ok
  defp verify_audience(_claims, _resource), do: {:error, :unauthorized}

  defp verify_scope_membership(claims, required_scopes) do
    granted = Map.get(claims, "scopes", [])

    if Enum.all?(required_scopes, &(&1 in granted)) do
      :ok
    else
      {:error, :insufficient_scope}
    end
  end

  defp issuer, do: Endpoint.url()

  defp challenge_error_attributes(opts) do
    case Keyword.get(opts, :error) do
      nil ->
        []

      error ->
        [{"error", error}] ++
          case Keyword.get(opts, :error_description) do
            nil -> []
            description -> [{"error_description", description}]
          end
    end
  end

  defp challenge_resource_metadata(resource, opts) do
    if Keyword.get(opts, :include_resource_metadata, true) do
      [{"resource_metadata", Endpoint.url() <> resource.metadata_path}]
    else
      []
    end
  end
end
