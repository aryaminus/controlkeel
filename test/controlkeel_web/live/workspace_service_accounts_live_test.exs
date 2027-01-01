defmodule ControlKeelWeb.WorkspaceServiceAccountsLiveTest do
  use ControlKeelWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias ControlKeel.Accounts
  alias ControlKeel.Mission

  defp create_user!(email) do
    {:ok, user} = Accounts.create_user(%{email: email})
    user
  end

  defp org_workspace! do
    owner = create_user!("sa-owner@example.com")

    {:ok, org} =
      Accounts.create_org_with_owner(owner.id, %{name: "SaCo", slug: "saco"})

    {:ok, ws} =
      Mission.create_workspace(%{
        "name" => "Core",
        "slug" => "core",
        "agent" => "claude",
        "industry" => "web",
        "compliance_profile" => "general",
        "status" => "active",
        "org_id" => org.id
      })

    {org, ws, owner}
  end

  defp conn_for(user, _org) do
    build_conn()
    |> Plug.Test.init_test_session(%{
      "current_user_id" => user.id
    })
  end

  test "owner can view workspace service accounts under the org route" do
    {org, ws, owner} = org_workspace!()

    {:ok, _view, html} =
      live(conn_for(owner, org), ~p"/saco/workspaces/#{ws.slug}/service-accounts")

    assert html =~ "Service accounts"
    assert html =~ "SaCo"
    # Sidebar shows workspace nav with the current page active.
    assert html =~ "sidebar-org-nav"
    assert html =~ ~s(href="/saco/workspaces/core/webhooks")
    assert html =~ "aria-current=\"page\""
  end

  test "wrong org slug renders an in-place scope error" do
    {_org, ws, owner} = org_workspace!()
    org = %{id: -1, slug: "saco"}

    {:ok, view, _html} =
      live(conn_for(owner, org), ~p"/other/workspaces/#{ws.slug}/service-accounts")

    assert has_element?(view, "[data-scope-error]")
  end

  test "unknown workspace slug renders an in-place scope error" do
    {org, _ws, owner} = org_workspace!()

    {:ok, view, _html} =
      live(conn_for(owner, org), ~p"/saco/workspaces/no-such-ws/service-accounts")

    assert has_element?(view, "[data-scope-error]")
  end

  test "the create form takes an expiry and shows a bad one" do
    {org, ws, owner} = org_workspace!()

    {:ok, view, _html} =
      live(conn_for(owner, org), ~p"/saco/workspaces/#{ws.slug}/service-accounts")

    form = &form(view, "#create-service-account", sa: %{name: "ci", expires_in_days: &1})

    assert form.("0") |> render_submit() =~ "must be a whole number from 1 to 36500"
    assert ControlKeel.Platform.list_service_accounts(ws.id) == []

    form.("30") |> render_submit()
    form.("") |> render_submit()

    assert [bounded, forever] = ControlKeel.Platform.list_service_accounts(ws.id)
    assert DateTime.diff(bounded.expires_at, DateTime.utc_now(), :day) in 29..30
    assert forever.expires_at == nil
  end

  test "an unused account is marked" do
    {org, ws, owner} = org_workspace!()

    for name <- ["old", "new"],
        do: ControlKeel.Platform.create_service_account(ws.id, %{"name" => name})

    [new, old] = ControlKeel.Platform.list_service_accounts(ws.id)
    long_ago = DateTime.utc_now() |> DateTime.add(-100, :day) |> DateTime.truncate(:second)
    old |> Ecto.Changeset.change(inserted_at: long_ago) |> ControlKeel.Repo.update!()

    {:ok, view, _html} =
      live(conn_for(owner, org), ~p"/saco/workspaces/#{ws.slug}/service-accounts")

    assert has_element?(view, "#sa-#{old.id} [data-sa-dormant]")
    refute has_element?(view, "#sa-#{new.id} [data-sa-dormant]")
  end
end
