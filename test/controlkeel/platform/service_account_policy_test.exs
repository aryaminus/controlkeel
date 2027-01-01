defmodule ControlKeel.Platform.ServiceAccountPolicyTest do
  @moduledoc "Configured lifetimes, rotation overlap, unused accounts and access token revocation."
  use ControlKeel.DataCase, async: false

  import ControlKeel.MissionFixtures
  import Ecto.Query

  alias ControlKeel.Mcp.ProtocolAccess
  alias ControlKeel.Platform
  alias ControlKeel.Platform.{RevokedAccessToken, ServiceAccount}

  setup do
    previous = Application.get_env(:controlkeel, :service_accounts)
    on_exit(fn -> Application.put_env(:controlkeel, :service_accounts, previous) end)
    {:ok, workspace: workspace_fixture()}
  end

  defp configure(opts), do: Application.put_env(:controlkeel, :service_accounts, opts)

  defp create!(workspace, attrs \\ %{}, opts \\ []) do
    {:ok, created} =
      Platform.create_service_account(workspace.id, Map.merge(%{"name" => "a"}, attrs), opts)

    created
  end

  defp set!(account, changes),
    do:
      account.id
      |> Platform.get_service_account()
      |> Ecto.Changeset.change(changes)
      |> Repo.update!()

  defp days_from_now(days),
    do: DateTime.utc_now() |> DateTime.add(days, :day) |> DateTime.truncate(:second)

  defp days_left(account),
    do: round(DateTime.diff(account.expires_at, DateTime.utc_now()) / 86_400)

  defp event_types(account),
    do: account.id |> Platform.list_nhi_audit_events() |> Enum.map(& &1.event_type)

  describe "configured lifetimes" do
    test "the default applies when no expiry is asked for", %{workspace: workspace} do
      configure(default_days: 30, max_days: 90)
      assert create!(workspace).service_account |> days_left() == 30
      assert create!(workspace, %{"expires_in_days" => 90}).service_account |> days_left() == 90

      configure(max_days: 90)
      assert create!(workspace, %{"expires_at" => nil}).service_account |> days_left() == 90
    end

    test "nothing outlasts the maximum", %{workspace: workspace} do
      %{service_account: account} = create!(workspace)
      configure(max_days: 90)
      too_long = [[expires_in_days: 91], [expires_at: days_from_now(91)]]

      for opts <- too_long do
        attrs = Map.new(opts, fn {key, value} -> {to_string(key), value} end)

        assert {:error, %Ecto.Changeset{}} =
                 Platform.create_service_account(workspace.id, Map.put(attrs, "name", "b"))

        assert {:error, %Ecto.Changeset{}} = Platform.rotate_service_account(account.id, opts)

        assert {:error, %Ecto.Changeset{}} =
                 Platform.update_service_account_expiry(account.id, opts)
      end

      assert {:ok, cleared} = Platform.update_service_account_expiry(account.id, expires_at: nil)
      assert days_left(cleared) == 90
    end

    test "rotation shortens an expiry but never extends it", %{workspace: workspace} do
      %{service_account: forever} = create!(workspace)
      %{service_account: long} = create!(workspace, %{"expires_in_days" => 400})
      %{service_account: short} = create!(workspace, %{"expires_in_days" => 5})
      configure(default_days: 30, max_days: 90)

      for {account, days} <- [{forever, 30}, {long, 90}, {short, 5}] do
        {:ok, %{service_account: rotated}} = Platform.rotate_service_account(account.id)
        assert days_left(rotated) == days
      end
    end

    test "an account still can't make or rotate one that outlives it", %{workspace: workspace} do
      %{service_account: granter} = create!(workspace, %{"expires_in_days" => 5})
      %{service_account: forever} = create!(workspace)
      configure(default_days: 30, max_days: 90)
      opts = [granted_by: granter]

      assert create!(workspace, %{}, opts).service_account.expires_at == granter.expires_at
      assert {:error, :forbidden} = Platform.rotate_service_account(forever.id, opts)

      assert {:error, :forbidden} =
               Platform.rotate_service_account(granter.id, [expires_in_days: 30] ++ opts)

      assert {:error, :forbidden} =
               Platform.create_service_account(
                 workspace.id,
                 %{"name" => "b", "expires_in_days" => 30},
                 opts
               )
    end
  end

  describe "rotation overlap" do
    setup %{workspace: workspace} do
      configure(rotation_overlap_minutes: 10)
      %{service_account: account, token: old} = create!(workspace, %{"scopes" => "admin"})
      {:ok, account: account, old: old}
    end

    test "both tokens work until the overlap ends", %{account: account, old: old} do
      {:ok, %{service_account: rotated, token: new}} =
        Platform.rotate_agent_identity_token(account.id)

      assert DateTime.diff(rotated.previous_token_expires_at, DateTime.utc_now()) in 595..600
      assert {:ok, %{superseded_token: true}} = Platform.authenticate_service_account(old)
      assert {:ok, %{superseded_token: false}} = Platform.authenticate_service_account(new)

      set!(account, previous_token_expires_at: days_from_now(0))
      assert {:error, :unauthorized} = Platform.authenticate_service_account(old)
      assert {:ok, _} = Platform.authenticate_service_account(new)
    end

    test "rotating again ends the oldest token", %{account: account, old: old} do
      {:ok, %{token: second}} = Platform.rotate_service_account(account.id)
      {:ok, _} = Platform.rotate_service_account(account.id)

      assert {:error, :unauthorized} = Platform.authenticate_service_account(old)
      assert {:ok, _} = Platform.authenticate_service_account(second)
    end

    test "revoking or expiring ends both tokens", %{account: account, old: old} do
      {:ok, %{token: new}} = Platform.rotate_service_account(account.id)
      {:ok, _} = Platform.expire_service_account(account.id)

      for token <- [old, new],
          do: assert({:error, :unauthorized} = Platform.authenticate_service_account(token))

      # Extending the expiry again brings back the current token only.
      {:ok, _} = Platform.update_service_account_expiry(account.id, expires_in_days: 1)
      assert {:error, :unauthorized} = Platform.authenticate_service_account(old)
      assert {:ok, _} = Platform.authenticate_service_account(new)

      {:ok, %{token: newest}} = Platform.rotate_service_account(account.id)
      {:ok, _} = Platform.revoke_service_account(account.id)

      for token <- [new, newest],
          do: assert({:error, :unauthorized} = Platform.authenticate_service_account(token))
    end

    test "a token that no longer worked gets no overlap", %{account: account, old: old} do
      {:ok, _} = Platform.expire_service_account(account.id)
      {:ok, _} = Platform.rotate_service_account(account.id, expires_in_days: 5)
      assert {:error, :unauthorized} = Platform.authenticate_service_account(old)

      set!(account, status: "disabled")
      {:ok, %{service_account: rotated}} = Platform.rotate_service_account(account.id)
      assert rotated.previous_token_hash == nil
    end

    test "the old token can't create or rotate accounts", %{account: account, old: old} do
      {:ok, _} = Platform.rotate_service_account(account.id)
      {:ok, granter} = Platform.authenticate_service_account(old)

      assert {:error, :forbidden} =
               Platform.rotate_service_account(account.id, granted_by: granter)

      assert {:error, :forbidden} =
               Platform.create_service_account(account.workspace_id, %{"name" => "b"},
                 granted_by: granter
               )
    end

    test "access tokens from the old token end with it", %{account: account, old: old} do
      {:ok, before, _} = ProtocolAccess.issue_access_token(account, ["mcp:access"], "mcp")
      {:ok, %{token: new}} = Platform.rotate_service_account(account.id)

      [during, current] =
        for secret <- [old, new] do
          {:ok, signed_in} = Platform.authenticate_service_account(secret)
          {:ok, token, _} = ProtocolAccess.issue_access_token(signed_in, ["mcp:access"], "mcp")
          token
        end

      for token <- [before, during, current],
          do: assert({:ok, _} = ProtocolAccess.verify_access_token(token, "mcp"))

      set!(account, previous_token_expires_at: days_from_now(0))

      for token <- [before, during],
          do: assert({:error, :unauthorized} = ProtocolAccess.verify_access_token(token, "mcp"))

      assert {:ok, _} = ProtocolAccess.verify_access_token(current, "mcp")
    end

    test "a client can't supply the old token or a use date", %{workspace: workspace} do
      %{service_account: account} =
        create!(workspace, %{
          "previous_token_hash" => "x",
          "previous_token_expires_at" => DateTime.to_iso8601(days_from_now(900)),
          "rotated_at" => DateTime.to_iso8601(days_from_now(900))
        })

      assert %{previous_token_hash: nil, previous_token_expires_at: nil, rotated_at: nil} =
               account
    end

    test "token hashes stay out of inspected accounts", %{account: account} do
      {:ok, %{service_account: rotated}} = Platform.rotate_service_account(account.id)
      refute inspect(rotated) =~ rotated.token_hash
      refute inspect(rotated) =~ rotated.previous_token_hash
    end
  end

  describe "unused accounts" do
    test "using one again is recorded once", %{workspace: workspace} do
      configure([])
      %{service_account: account, token: token} = create!(workspace)
      assert {:ok, _} = Platform.authenticate_service_account(token)
      refute "dormant_used" in event_types(account)

      old = days_from_now(-91)
      dormant = set!(account, last_used_at: old, inserted_at: old)
      assert ServiceAccount.dormant?(dormant)

      assert {:ok, _} = Platform.authenticate_service_account(token)
      assert {:ok, _} = Platform.authenticate_service_account(token)
      assert event_types(account) == ["dormant_used"]
    end

    test "one is refused and revoked when configured", %{workspace: workspace} do
      configure(dormant_days: 10, revoke_dormant: true)
      %{service_account: account, token: token} = create!(workspace)
      set!(account, inserted_at: days_from_now(-11))

      assert {:error, :unauthorized} = Platform.authenticate_service_account(token)
      assert Platform.get_service_account(account.id).status == "revoked"
      assert Enum.sort(event_types(account)) == ["deprovisioned", "dormant_used"]
    end
  end

  describe "access token revocation" do
    test "ends one token and leaves the others", %{workspace: workspace} do
      %{service_account: account} = create!(workspace, %{"scopes" => "mcp:access"})
      %{service_account: other} = create!(workspace, %{"scopes" => "mcp:access"})
      {:ok, first, _} = ProtocolAccess.issue_access_token(account, ["mcp:access"], "mcp")
      {:ok, second, _} = ProtocolAccess.issue_access_token(account, ["mcp:access"], "mcp")

      assert :ok = ProtocolAccess.revoke_access_token(other, first)
      assert {:ok, _} = ProtocolAccess.verify_access_token(first, "mcp")

      assert :ok = ProtocolAccess.revoke_access_token(account, first)
      assert :ok = ProtocolAccess.revoke_access_token(account, first)
      assert :ok = ProtocolAccess.revoke_access_token(account, "junk")
      assert {:error, :unauthorized} = ProtocolAccess.verify_access_token(first, "mcp")
      assert {:ok, _} = ProtocolAccess.verify_access_token(second, "mcp")
      assert "access_token_revoked" in event_types(account)
    end

    test "drops entries once their token has expired", %{workspace: workspace} do
      %{service_account: account} = create!(workspace)
      :ok = Platform.revoke_access_token(account, "expired", days_from_now(-1))
      :ok = Platform.revoke_access_token(account, "live", days_from_now(1))
      assert Repo.all(from t in RevokedAccessToken, select: t.jti) == ["live"]
    end
  end
end
