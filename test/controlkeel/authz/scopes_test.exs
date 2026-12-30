defmodule ControlKeel.Authz.ScopesTest do
  use ControlKeel.DataCase, async: true

  import ControlKeel.MissionFixtures

  alias ControlKeel.Authz.Scopes
  alias ControlKeel.Platform
  alias ControlKeel.Platform.ServiceAccount

  test "validates canonical scopes and supported singular aliases" do
    assert Scopes.valid?("findings:write")
    assert Scopes.valid?("finding:write")
    assert Scopes.valid?("reviews:read")
    assert Scopes.valid?("review:read")
    assert Scopes.valid?("mcp:access")
    assert Scopes.valid?("admin")
    assert Scopes.valid?("*")
    refute Scopes.valid?("nonsense:scope")
    refute Scopes.valid?("")
  end

  test "matches?/2 resolves singular/plural aliases and wildcards" do
    assert Scopes.matches?(["finding:write"], "findings:write")
    assert Scopes.matches?(["findings:write"], "finding:write")
    assert Scopes.matches?(["review:read"], "reviews:read")
    assert Scopes.matches?(["reviews:write"], "review:write")
    assert Scopes.matches?(["admin"], "webhooks:write")
    assert Scopes.matches?(["*"], "policy_sets:write")
    refute Scopes.matches?(["context:read"], "findings:write")
  end

  test "ServiceAccount changeset rejects unknown scopes" do
    workspace = workspace_fixture()

    changeset =
      ServiceAccount.changeset(%ServiceAccount{}, %{
        workspace_id: workspace.id,
        name: "bad-scopes",
        token_hash: "hash-#{System.unique_integer([:positive])}",
        scopes: ["mcp:access", "bogus:scope"]
      })

    refute changeset.valid?
    assert {"contains unknown scopes: bogus:scope", _} = changeset.errors[:scopes]
  end

  test "Platform.service_account_has_scope?/2 honors singular/plural aliases" do
    workspace = workspace_fixture()

    {:ok, %{service_account: account}} =
      Platform.create_service_account(workspace.id, %{
        "name" => "alias-sa",
        "scopes" => ["finding:write", "review:read"]
      })

    assert Platform.service_account_has_scope?(account, "findings:write")
    assert Platform.service_account_has_scope?(account, "reviews:read")
    refute Platform.service_account_has_scope?(account, "webhooks:write")
  end
end
