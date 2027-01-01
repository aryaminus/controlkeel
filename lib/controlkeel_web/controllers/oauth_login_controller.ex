defmodule ControlKeelWeb.OAuthLoginController do
  @moduledoc """
  Browser OAuth sign-in for Google and GitHub.

  Two-phase flow:

    * `GET /auth/:provider/request` — redirects the user to the OAuth provider.
    * `GET /auth/:provider/callback` — the provider redirects back here; the
      authorization code is exchanged, userinfo is fetched, the user is found
      or created, and the session is established.

  On any failure, the user is flashed an error and sent back to `/auth/login`.
  """

  use ControlKeelWeb, :controller

  alias ControlKeel.Accounts
  alias ControlKeel.Accounts.OAuthProviders
  alias ControlKeel.Accounts.OrgIdentityProvider
  alias ControlKeel.Accounts.OrgIdentityProviders
  alias ControlKeel.Accounts.OAuthProviders.DefaultAdapter
  alias ControlKeelWeb.Endpoint

  @doc "Phase 1 — redirect the user to the OAuth provider's authorization page"
  def request(conn, %{"provider" => provider_name}) do
    with {:ok, provider} <- safe_to_atom(provider_name),
         {:ok, %{url: url, session_params: session_params}} <-
           OAuthProviders.authorize_url(provider) do
      conn
      |> put_session(:oauth_session_params, session_params)
      |> put_session(:oauth_provider, provider_name)
      |> redirect(external: url)
    else
      {:error, :not_configured} ->
        conn
        |> put_flash(:error, "Sign-in with #{provider_name} is not configured.")
        |> redirect(to: ~p"/auth/login")

      {:error, _reason} ->
        conn
        |> put_flash(:error, "Failed to start sign-in. Please try again.")
        |> redirect(to: ~p"/auth/login")
    end
  end

  def request(conn, _params), do: redirect(conn, to: ~p"/auth/login")

  @doc "Phase 2 — handle the OAuth provider callback"
  def callback(conn, params) do
    provider_name = get_session(conn, :oauth_provider)
    session_params = get_session(conn, :oauth_session_params) || %{}

    with {:ok, provider} <- safe_to_atom(provider_name),
         {:ok, %{email: email, name: name, email_verified: email_verified}} <-
           OAuthProviders.callback(provider, params, session_params),
         :ok <- require_verified_email(provider, email_verified),
         {:ok, user, _created} <- Accounts.find_or_create_user(email, name) do
      invitation_token = get_session(conn, :pending_invitation_token)

      conn
      |> delete_session(:oauth_session_params)
      |> delete_session(:oauth_provider)
      |> delete_session(:pending_invitation_token)
      |> put_session(:current_user_id, user.id)
      |> put_session(:session_last_active, DateTime.utc_now() |> DateTime.to_iso8601())
      |> put_flash(:info, "Signed in with #{provider_display_name(provider_name)}.")
      |> redirect(
        to:
          if invitation_token do
            ~p"/invitations/#{invitation_token}"
          else
            ~p"/"
          end
      )
    else
      {:error, :not_configured} ->
        conn
        |> clear_oauth_session()
        |> put_flash(:error, "Sign-in with #{provider_name} is not configured.")
        |> redirect(to: ~p"/auth/login")

      {:error, :missing_email} ->
        conn
        |> clear_oauth_session()
        |> put_flash(:error, "Provider did not return an email address.")
        |> redirect(to: ~p"/auth/login")

      {:error, :email_not_verified} ->
        conn
        |> clear_oauth_session()
        |> put_flash(
          :error,
          "Your #{provider_display_name(provider_name)} email is not verified. " <>
            "Verify it with #{provider_display_name(provider_name)} and try again."
        )
        |> redirect(to: ~p"/auth/login")

      {:error, :account_disabled} ->
        conn
        |> clear_oauth_session()
        |> put_flash(:error, "This account has been disabled. Contact your administrator.")
        |> redirect(to: ~p"/auth/login")

      # An adapter that returns claims without the `email_verified` key (the
      # PR #244 contract) fails the pattern match above, and the
      # with-expression hands the raw `{:ok, claims}` tuple here. Fail closed
      # with the generic denial instead of crashing with a WithClauseError —
      # only a complete, provider-verified claims map may sign in.
      {:ok, _claims} ->
        conn
        |> clear_oauth_session()
        |> put_flash(:error, "Authentication failed. Please try again.")
        |> redirect(to: ~p"/auth/login")

      {:error, %Ecto.Changeset{}} ->
        conn
        |> clear_oauth_session()
        |> put_flash(:error, "Could not create your account. Please try again.")
        |> redirect(to: ~p"/auth/login")

      {:error, _reason} ->
        conn
        |> clear_oauth_session()
        |> put_flash(:error, "Authentication failed. Please try again.")
        |> redirect(to: ~p"/auth/login")
    end
  end

  # ── Private ─────────────────────────────────────────────────────────

  # Sign-in is refused unless the provider asserts the returned email is
  # verified. Without this, a provider account carrying someone else's
  # (unverified) email would match the victim's existing account in
  # find_or_create_user/2 and take it over — the pre-account-hijacking class
  # (see #241). Fails closed when the provider sends no verification claim.
  defp require_verified_email(_provider, true), do: :ok
  defp require_verified_email(_provider, _unverified), do: {:error, :email_not_verified}

  @doc "Phase 1 — redirect to a tenant's own OIDC provider"
  def oidc_request(conn, %{"org_slug" => org_slug, "provider_slug" => provider_slug}) do
    with :ok <- check_oidc_rate_limit(conn),
         {:ok, provider} <- OrgIdentityProviders.fetch_for_org(org_slug, provider_slug),
         {:ok, cfg} <- OrgIdentityProviders.assent_config(provider) do
      redirect_uri =
        Endpoint.url() <>
          ~p"/auth/oidc/#{provider.org.slug}/#{provider.slug}/callback"

      case DefaultAdapter.oidc_authorize_url(cfg, redirect_uri) do
        {:ok, %{url: url, session_params: sp}} ->
          conn
          |> put_session(:oidc_session_params, sp)
          |> put_session(:oidc_org_slug, provider.org.slug)
          |> put_session(:oidc_provider_slug, provider.slug)
          |> redirect(external: url)

        {:error, _reason} ->
          conn
          |> clear_oauth_session()
          |> put_flash(:error, "Could not start sign-in with this provider.")
          |> redirect(to: ~p"/auth/login")
      end
    else
      {:error, :rate_limited} ->
        conn
        |> put_flash(:error, "Too many sign-in attempts. Please wait a moment and try again.")
        |> redirect(to: ~p"/auth/login")

      {:error, :undecryptable_secret} ->
        conn
        |> clear_oauth_session()
        |> put_flash(
          :error,
          "This identity provider is misconfigured. Contact your administrator."
        )
        |> redirect(to: ~p"/auth/login")

      _ ->
        conn
        |> clear_oauth_session()
        |> put_flash(:error, "Unknown identity provider.")
        |> redirect(to: ~p"/auth/login")
    end
  end

  @doc "Phase 2 — handle a tenant OIDC provider callback"
  def oidc_callback(conn, %{"org_slug" => org_slug, "provider_slug" => provider_slug} = params) do
    session_params = get_session(conn, :oidc_session_params)
    session_org_slug = get_session(conn, :oidc_org_slug)
    session_provider_slug = get_session(conn, :oidc_provider_slug)

    with :ok <- check_oidc_rate_limit(conn),
         true <-
           is_binary(session_org_slug) and session_org_slug == String.downcase(org_slug) and
             is_binary(session_provider_slug) and
             session_provider_slug == String.downcase(provider_slug),
         %{state: state} when is_binary(state) <- session_params,
         {:ok, provider} <- OrgIdentityProviders.fetch_for_org(org_slug, provider_slug),
         {:ok, cfg} <- OrgIdentityProviders.assent_config(provider),
         {:ok, %{email: email, name: name}} <-
           DefaultAdapter.oidc_callback(
             cfg,
             params,
             session_params,
             Endpoint.url() <>
               ~p"/auth/oidc/#{provider.org.slug}/#{provider.slug}/callback"
           ),
         :ok <- check_domain(provider, email),
         {:ok, user, _created} <- Accounts.find_or_create_org_user(email, name, provider.org_id) do
      invitation_token = get_session(conn, :pending_invitation_token)

      conn
      |> clear_oauth_session()
      |> delete_session(:pending_invitation_token)
      |> put_session(:current_user_id, user.id)
      |> put_session(:session_last_active, DateTime.utc_now() |> DateTime.to_iso8601())
      |> put_flash(:info, "Signed in with #{provider.name}.")
      |> redirect(
        to:
          if invitation_token do
            ~p"/invitations/#{invitation_token}"
          else
            ~p"/"
          end
      )
    else
      {:error, :rate_limited} ->
        conn
        |> put_flash(:error, "Too many sign-in attempts. Please wait a moment and try again.")
        |> redirect(to: ~p"/auth/login")

      {:error, :email_not_verified} ->
        conn
        |> clear_oauth_session()
        |> put_flash(:error, "Your #{provider_name(conn)} email is not verified.")
        |> redirect(to: ~p"/auth/login")

      {:error, :domain_not_allowed} ->
        conn
        |> clear_oauth_session()
        |> put_flash(:error, "That email domain is not allowed for this provider.")
        |> redirect(to: ~p"/auth/login")

      {:error, :other_organization} ->
        conn
        |> clear_oauth_session()
        |> put_flash(
          :error,
          "This account also belongs to another organization. Sign in with your usual method."
        )
        |> redirect(to: ~p"/auth/login")

      {:error, :undecryptable_secret} ->
        conn
        |> clear_oauth_session()
        |> put_flash(:error, "This identity provider is misconfigured.")
        |> redirect(to: ~p"/auth/login")

      {:error, :account_disabled} ->
        conn
        |> clear_oauth_session()
        |> put_flash(:error, "This account has been disabled. Contact your administrator.")
        |> redirect(to: ~p"/auth/login")

      _ ->
        conn
        |> clear_oauth_session()
        |> put_flash(:error, "Authentication failed. Please try again.")
        |> redirect(to: ~p"/auth/login")
    end
  end

  defp check_oidc_rate_limit(conn) do
    ip = ControlKeelWeb.ClientIp.from_conn(conn)

    case ControlKeel.Cloud.RateLimiter.hit_key({:oidc_auth, ip}, burst: 20, refill_per_sec: 0.5) do
      :ok -> :ok
      {:error, :rate_limited, _retry_after} -> {:error, :rate_limited}
    end
  end

  defp check_domain(provider, email) do
    if OrgIdentityProvider.domain_allowed?(provider, email) do
      :ok
    else
      {:error, :domain_not_allowed}
    end
  end

  defp provider_name(conn) do
    case get_session(conn, :oidc_provider_slug) do
      nil -> "your identity provider"
      slug -> slug
    end
  end

  defp safe_to_atom("google"), do: {:ok, :google}
  defp safe_to_atom("github"), do: {:ok, :github}
  defp safe_to_atom(_), do: {:error, :invalid_provider}

  defp clear_oauth_session(conn) do
    conn
    |> delete_session(:oauth_session_params)
    |> delete_session(:oauth_provider)
    |> delete_session(:oidc_session_params)
    |> delete_session(:oidc_org_slug)
    |> delete_session(:oidc_provider_slug)
    |> delete_session(:oidc_slug)
  end

  defp provider_display_name(provider_name) when is_binary(provider_name) do
    case provider_name do
      "github" -> "GitHub"
      "google" -> "Google"
      _ -> String.capitalize(provider_name)
    end
  end
end
