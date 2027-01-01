defmodule ControlKeel.Repo.Migrations.AddWorkspaceIdToGovernanceTables do
  use Ecto.Migration

  # A governance row belongs to its session's workspace. Triggers copy that
  # workspace onto the row, so no insert path can forget it or set another one.
  @tables ~w(tasks findings reviews proof_bundles invocations session_events)

  # The observability tables whose rows must go when their workspace does.
  @workspace_owned ~w(observability_benchmark_drafts observability_eval_candidates observability_imports)

  def up do
    unless postgres?(), do: narrow_search_triggers()

    for table <- @tables do
      alter table(table) do
        add :workspace_id, :integer
      end
    end

    flush()

    for table <- @tables do
      execute("""
      UPDATE #{table} SET workspace_id =
        (SELECT s.workspace_id FROM sessions s WHERE s.id = #{table}.session_id)
      """)
    end

    if postgres?(), do: postgres_up(), else: sqlite_up()

    for table <- @tables do
      create index(table, [:workspace_id, :inserted_at])
    end
  end

  def down do
    if postgres?(), do: postgres_down(), else: sqlite_down()

    for table <- @tables do
      drop index(table, [:workspace_id, :inserted_at])

      alter table(table) do
        remove :workspace_id
      end
    end
  end

  defp postgres_up do
    execute("""
    CREATE FUNCTION ck_set_workspace_from_session() RETURNS trigger AS $$
    BEGIN
      SELECT workspace_id INTO NEW.workspace_id FROM sessions WHERE id = NEW.session_id;
      RETURN NEW;
    END $$ LANGUAGE plpgsql
    """)

    for table <- @tables do
      execute("""
      CREATE TRIGGER #{table}_workspace BEFORE INSERT OR UPDATE OF session_id, workspace_id
      ON #{table} FOR EACH ROW EXECUTE FUNCTION ck_set_workspace_from_session()
      """)

      execute("ALTER TABLE #{table} ALTER COLUMN workspace_id SET NOT NULL")
    end

    execute("""
    CREATE FUNCTION ck_move_session_rows() RETURNS trigger AS $$
    BEGIN
      #{move_rows()}
      RETURN NULL;
    END $$ LANGUAGE plpgsql
    """)

    execute("""
    CREATE TRIGGER sessions_workspace AFTER UPDATE OF workspace_id ON sessions
    FOR EACH ROW WHEN (NEW.workspace_id IS DISTINCT FROM OLD.workspace_id)
    EXECUTE FUNCTION ck_move_session_rows()
    """)

    set_workspace_delete_rule("CASCADE")
  end

  defp postgres_down do
    set_workspace_delete_rule("SET NULL")
    execute("DROP TRIGGER sessions_workspace ON sessions")
    for table <- @tables, do: execute("DROP TRIGGER #{table}_workspace ON #{table}")
    execute("DROP FUNCTION ck_move_session_rows()")
    execute("DROP FUNCTION ck_set_workspace_from_session()")
  end

  defp set_workspace_delete_rule(rule) do
    for table <- @workspace_owned do
      execute("ALTER TABLE #{table} DROP CONSTRAINT #{table}_workspace_id_fkey")

      execute("""
      ALTER TABLE #{table} ADD CONSTRAINT #{table}_workspace_id_fkey
      FOREIGN KEY (workspace_id) REFERENCES workspaces(id) ON DELETE #{rule}
      """)
    end
  end

  # SQLite can't add NOT NULL or change a foreign key without rebuilding the
  # table, so triggers do all of it there.
  defp sqlite_up do
    for table <- @tables,
        {suffix, event} <- [
          {"insert", "INSERT"},
          {"update", "UPDATE OF session_id, workspace_id"}
        ] do
      execute("""
      CREATE TRIGGER #{table}_workspace_#{suffix} AFTER #{event} ON #{table}
      WHEN NEW.workspace_id IS NOT (SELECT workspace_id FROM sessions WHERE id = NEW.session_id)
      BEGIN
        UPDATE #{table} SET workspace_id =
          (SELECT workspace_id FROM sessions WHERE id = NEW.session_id)
        WHERE id = NEW.id;
      END
      """)
    end

    execute("""
    CREATE TRIGGER sessions_workspace AFTER UPDATE OF workspace_id ON sessions
    WHEN NEW.workspace_id IS NOT OLD.workspace_id
    BEGIN
      #{move_rows()}
    END
    """)

    execute("""
    CREATE TRIGGER workspaces_delete_owned BEFORE DELETE ON workspaces
    BEGIN
      #{Enum.map_join(@workspace_owned, "\n", &"DELETE FROM #{&1} WHERE workspace_id = OLD.id;")}
    END
    """)
  end

  defp sqlite_down do
    execute("DROP TRIGGER workspaces_delete_owned")
    execute("DROP TRIGGER sessions_workspace")

    for table <- @tables, suffix <- ~w(insert update) do
      execute("DROP TRIGGER #{table}_workspace_#{suffix}")
    end
  end

  defp move_rows do
    Enum.map_join(
      @tables,
      "\n",
      &"UPDATE #{&1} SET workspace_id = NEW.workspace_id WHERE session_id = NEW.id;"
    )
  end

  # The search index triggers ran on every update. Filling workspace_id during an
  # insert would then remove a row from the index before it was added.
  defp narrow_search_triggers do
    for {table, columns} <- [
          findings: ~w(title plain_message category severity),
          tasks: ~w(title validation_gate status)
        ] do
      names = Enum.join(columns, ", ")
      old = Enum.map_join(columns, ", ", &"old.#{&1}")
      new = Enum.map_join(columns, ", ", &"new.#{&1}")

      execute("DROP TRIGGER IF EXISTS #{table}_fts_update")

      execute("""
      CREATE TRIGGER #{table}_fts_update AFTER UPDATE OF #{names} ON #{table} BEGIN
        INSERT INTO #{table}_fts(#{table}_fts, rowid, #{names}) VALUES ('delete', old.id, #{old});
        INSERT INTO #{table}_fts(rowid, #{names}) VALUES (new.id, #{new});
      END
      """)
    end
  end

  defp postgres?, do: repo().__adapter__() == Ecto.Adapters.Postgres
end
