defmodule ControlKeelWeb.LegacyControllerTest do
  use ControlKeelWeb.ConnCase, async: false

  alias ControlKeel.Accounts
  alias ControlKeel.Mission

  import ControlKeel.MissionFixtures

  defp create_workspace(org, name, slug) do
    {:ok, workspace} =
      Mission.create_workspace(%{
        name: name,
        slug: slug,
        industry: "web",
        agent: "claude",
        budget_cents: 0,
        compliance_profile: "general",
        status: "active",
        org_id: org.id
      })

    workspace
  end

  setup do
    {:ok, org} = Accounts.create_org(%{name: "Acme Corp", slug: "acme-corp"})
    workspace = create_workspace(org, "Platform", "platform")

    {:ok, org: org, workspace: workspace}
  end

  describe "legacy /organizations/:slug/workspaces/:id shapes" do
    test "detail redirects to the slug-based URL", %{conn: conn, org: org, workspace: ws} do
      conn = get(conn, ~p"/organizations/#{org.slug}/workspaces/#{ws.id}")

      assert redirected_to(conn, 302) == "/#{org.slug}/workspaces/#{ws.slug}"
    end

    test "settings redirects to the slug-based settings URL", %{
      conn: conn,
      org: org,
      workspace: ws
    } do
      conn = get(conn, ~p"/organizations/#{org.slug}/workspaces/#{ws.id}/settings")

      assert redirected_to(conn, 302) == "/#{org.slug}/workspaces/#{ws.slug}/settings"
    end

    test "a stale org slug still resolves via the workspace's org", %{
      conn: conn,
      org: org,
      workspace: ws
    } do
      conn = get(conn, "/organizations/stale-slug/workspaces/#{ws.id}")

      assert redirected_to(conn, 302) == "/#{org.slug}/workspaces/#{ws.slug}"
    end
  end

  describe "legacy /workspaces/:id/* shapes" do
    test "each tab page redirects to its slug-based URL", %{
      conn: conn,
      org: org,
      workspace: ws
    } do
      for page <- ~w(repos service-accounts webhooks tool-policy) do
        conn = get(conn, "/workspaces/#{ws.id}/#{page}")

        assert redirected_to(conn, 302) == "/#{org.slug}/workspaces/#{ws.slug}/#{page}"
      end
    end

    test "unknown ids 404", %{conn: conn} do
      assert get(conn, "/workspaces/999999/repos").status == 404
    end

    test "uncastable ids 404 instead of raising", %{conn: conn} do
      assert get(conn, "/workspaces/abc").status == 404
    end

    test "unknown subpaths 404", %{conn: conn, workspace: ws} do
      assert get(conn, "/workspaces/#{ws.id}/nope").status == 404
    end
  end

  test "on a shared server, people without access get a 404, not the names", %{conn: conn} do
    {org, ws, session} = org_bound_session_fixture()
    mode = Application.get_env(:controlkeel, :runtime_mode)
    Application.put_env(:controlkeel, :runtime_mode, :cloud)
    on_exit(fn -> Application.put_env(:controlkeel, :runtime_mode, mode || :local) end)

    {:ok, member} = Accounts.create_user(%{email: "in@example.com", name: "In"})
    {:ok, outsider} = Accounts.create_user(%{email: "out@example.com", name: "Out"})

    {:ok, _} =
      ControlKeel.Repo.insert(%Accounts.Membership{
        user_id: member.id,
        org_id: org.id,
        role: "viewer",
        status: "active"
      })

    conn = init_test_session(conn, %{})

    paths = [
      "/workspaces/#{ws.id}/repos",
      "/sessions/#{session.id}",
      "/observability/sessions/#{session.id}"
    ]

    for path <- paths do
      assert get(conn, path).status != 302 or redirected_to(get(conn, path)) =~ "/auth/login"

      assert conn
             |> init_test_session(%{current_user_id: outsider.id})
             |> get(path)
             |> response(404)

      assert conn
             |> init_test_session(%{current_user_id: member.id})
             |> get(path)
             |> redirected_to() =~
               "/#{org.slug}/workspaces/#{ws.slug}"
    end
  end

  describe "legacy /sessions/:id shapes" do
    test "session redirects to the org-scoped URL", %{conn: conn} do
      {org, ws, session} = org_bound_session_fixture()

      conn = get(conn, "/sessions/#{session.id}")

      assert redirected_to(conn, 302) ==
               "/#{org.slug}/workspaces/#{ws.slug}/sessions/#{session.id}"
    end

    test "session subpages preserve their suffix", %{conn: conn} do
      {org, ws, session} = org_bound_session_fixture()

      conn = get(conn, "/sessions/#{session.id}/reviews")

      assert redirected_to(conn, 302) ==
               "/#{org.slug}/workspaces/#{ws.slug}/sessions/#{session.id}/reviews"
    end

    test "unknown session ids 404", %{conn: conn} do
      assert get(conn, "/sessions/999999").status == 404
    end

    test "uncastable session ids 404 instead of raising", %{conn: conn} do
      assert get(conn, "/sessions/abc").status == 404
    end

    test "session without org binding falls back to default nesting in local mode", %{
      conn: conn
    } do
      alias ControlKeel.Bootstrap.LocalDefaults

      ws = workspace_fixture()
      session = session_fixture(%{workspace: ws})

      conn = get(conn, "/sessions/#{session.id}/reviews")

      assert redirected_to(conn, 302) ==
               "/#{LocalDefaults.default_org_slug()}/workspaces/#{LocalDefaults.default_workspace_slug()}/sessions/#{session.id}/reviews"
    end
  end
end
