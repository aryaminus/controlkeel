defmodule ControlKeel.Mission.WorkspaceOwnershipTest do
  use ControlKeel.DataCase, async: false

  import ControlKeel.MissionFixtures

  alias ControlKeel.Mission
  alias ControlKeel.Mission.{Invocation, SessionEvent}
  alias ControlKeel.Observability.ImportedEnvelope

  @tables ~w(tasks findings reviews proof_bundles invocations session_events)

  # Every table without a workspace or org column, and how its rows are owned.
  @no_tenant_column %{
    "audit_exports" => "session",
    "benchmark_results" => "benchmark run",
    "benchmark_scenarios" => "benchmark suite",
    "command_approvals" => "session",
    "data_lifecycle_events" => "kept after the tenant is erased",
    "device_authorizations" => "user",
    "external_service_interactions" => "session",
    "finding_audit_events" => "finding",
    "memory_embeddings" => "memory record",
    "nhi_audit_events" => "service account",
    "orgs" => "is the tenant",
    "review_audit_events" => "review",
    "revoked_access_tokens" => "random token id, no tenant data",
    "rollback_snapshots" => "session",
    "schema_migrations" => "not tenant data",
    "session_digests" => "session",
    "task_check_results" => "session",
    "task_checkpoints" => "session",
    "task_edges" => "session",
    "task_runs" => "session",
    "users" => "belongs to orgs through memberships"
  }

  defp populated_session do
    session = session_fixture()
    task = task_fixture(%{session: session})
    finding = finding_fixture(%{session: session})
    review_fixture(%{session: session, task: task})
    proof_bundle_fixture(%{session: session, task: task})

    Repo.insert!(%Invocation{
      session_id: session.id,
      source: "proxy",
      tool: "t",
      decision: "allow",
      metadata: %{}
    })

    Repo.insert!(%SessionEvent{
      session_id: session.id,
      event_type: "test.event",
      actor: "test",
      summary: "s",
      body: "b"
    })

    %{session: session, finding: finding}
  end

  defp workspaces_of(table, session_id) do
    Repo.query!("SELECT DISTINCT workspace_id FROM #{table} WHERE session_id = #{session_id}").rows
  end

  test "every governance row carries its session's workspace and follows it" do
    %{session: a} = populated_session()
    %{session: b} = populated_session()
    assert a.workspace_id != b.workspace_id

    for table <- @tables, session <- [a, b] do
      assert workspaces_of(table, session.id) == [[session.workspace_id]], table
    end

    # A wrong value does not stick.
    for table <- @tables do
      Repo.query!(
        "UPDATE #{table} SET workspace_id = #{b.workspace_id} WHERE session_id = #{a.id}"
      )

      assert workspaces_of(table, a.id) == [[a.workspace_id]], table
    end

    a |> Ecto.Changeset.change(workspace_id: b.workspace_id) |> Repo.update!()

    for table <- @tables do
      assert workspaces_of(table, a.id) == [[b.workspace_id]], table
    end
  end

  @tag :sqlite_only
  test "the search index stays in step with inserts, edits and moves" do
    %{session: session, finding: finding} = populated_session()
    other = workspace_fixture()

    find = fn word ->
      Repo.query!("SELECT rowid FROM findings_fts WHERE findings_fts MATCH ?", [word]).rows
    end

    finding |> Ecto.Changeset.change(title: "zebrafish") |> Repo.update!()
    assert find.("zebrafish") == [[finding.id]]

    session |> Ecto.Changeset.change(workspace_id: other.id) |> Repo.update!()
    assert find.("zebrafish") == [[finding.id]]

    Repo.query!("INSERT INTO findings_fts(findings_fts, rank) VALUES ('integrity-check', 1)")
    Repo.query!("INSERT INTO tasks_fts(tasks_fts, rank) VALUES ('integrity-check', 1)")
  end

  test "reads limited to one workspace return only its rows" do
    %{session: a, finding: finding} = populated_session()
    populated_session()

    for filter <- [%{workspace_id: a.workspace_id}, %{workspace_ids: [a.workspace_id]}] do
      found = Mission.browse_findings(filter).entries
      assert finding.id in Enum.map(found, & &1.id)
      assert Enum.uniq(Enum.map(found, & &1.session_id)) == [a.id]

      assert Enum.uniq(
               Enum.map(
                 Mission.browse_proof_bundles(filter).entries,
                 & &1.session_id
               )
             ) == [a.id]
    end
  end

  test "deleting a workspace deletes its observability rows" do
    workspace = workspace_fixture()

    row =
      Repo.insert!(%ImportedEnvelope{
        schema_version: "1",
        integrity_status: "verified",
        payload_sha256: "sha-#{System.unique_integer([:positive])}",
        imported_at: DateTime.utc_now(:second),
        workspace_id: workspace.id
      })

    Repo.delete!(workspace)
    refute Repo.get(ImportedEnvelope, row.id)
  end

  @tag :sqlite_only
  test "every table says which tenant owns its rows" do
    missing =
      for [table] <- Repo.query!("SELECT name FROM sqlite_master WHERE type = 'table'").rows,
          not String.contains?(table, "_fts"),
          not String.starts_with?(table, "sqlite_"),
          columns = Enum.map(Repo.query!("PRAGMA table_info(#{table})").rows, &Enum.at(&1, 1)),
          Enum.all?(~w(workspace_id org_id), &(&1 not in columns)),
          do: table

    assert Enum.sort(missing) == @no_tenant_column |> Map.keys() |> Enum.sort(),
           "give the new table a workspace_id or org_id, or explain here why it has none"
  end
end
