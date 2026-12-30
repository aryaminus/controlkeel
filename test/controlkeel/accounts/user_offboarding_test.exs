defmodule ControlKeel.Accounts.UserOffboardingTest do
  @moduledoc """
  Verifies issue #328: system-wide user disable/enable primitives are removed,
  org-scoped `revoke_membership/2` isolates revocation to one org, and legacy
  `users.status == "disabled"` rows remain blocked at authentication boundaries.
  """
  use ControlKeel.DataCase, async: false

  alias ControlKeel.Accounts
  alias ControlKeel.Repo

  defp user_fixture do
    n = System.unique_integer([:positive])
    {:ok, user} = Accounts.create_user(%{email: "offboard-#{n}@example.com"})
    user
  end

  defp mark_legacy_disabled!(user) do
    user
    |> Ecto.Changeset.change(status: "disabled")
    |> Repo.update!()
  end

  describe "system-wide disable/enable removal (#328)" do
    test "Accounts no longer exposes global disable_user/1 or enable_user/1" do
      refute function_exported?(Accounts, :disable_user, 1)
      refute function_exported?(Accounts, :enable_user, 1)
    end

    test "org-scoped revoke_membership/2 blocks revoked org while other orgs survive" do
      owner = user_fixture()
      member = user_fixture()
      n = System.unique_integer([:positive])

      {:ok, org_a} =
        Accounts.create_org_with_owner(owner.id, %{name: "Org A #{n}", slug: "org-a-#{n}"})

      {:ok, org_b} =
        Accounts.create_org_with_owner(owner.id, %{name: "Org B #{n}", slug: "org-b-#{n}"})

      {:ok, m_a} =
        %Accounts.Membership{}
        |> Accounts.Membership.changeset(%{
          org_id: org_a.id,
          user_id: member.id,
          role: "member",
          status: "active"
        })
        |> Repo.insert()

      {:ok, _m_b} =
        %Accounts.Membership{}
        |> Accounts.Membership.changeset(%{
          org_id: org_b.id,
          user_id: member.id,
          role: "member",
          status: "active"
        })
        |> Repo.insert()

      assert {:ok, _revoked} = Accounts.revoke_membership(m_a.id, owner.id)

      # Member loses access to org A, retains org B, and remains active globally.
      assert Accounts.user_active?(Accounts.get_user(member.id))
      assert Accounts.get_active_membership(member.id, org_a.id) == nil
      assert Accounts.get_active_membership(member.id, org_b.id) != nil
    end
  end

  describe "legacy disabled row defense-in-depth" do
    test "user_active?/1 returns false for legacy disabled rows" do
      user = user_fixture()
      assert Accounts.user_active?(user)

      disabled = mark_legacy_disabled!(user)
      refute Accounts.user_active?(disabled)
    end

    test "find_or_create_user/2 refuses legacy disabled accounts" do
      user = user_fixture()
      mark_legacy_disabled!(user)

      assert {:error, :account_disabled} =
               Accounts.find_or_create_user(user.email, user.name)
    end

    test "an active account still signs in" do
      user = user_fixture()

      assert {:ok, found, false} = Accounts.find_or_create_user(user.email, user.name)
      assert found.id == user.id
    end

    test "an unknown email still creates a user" do
      n = System.unique_integer([:positive])

      assert {:ok, _user, true} =
               Accounts.find_or_create_user("brand-new-#{n}@example.com", "New")
    end
  end
end
