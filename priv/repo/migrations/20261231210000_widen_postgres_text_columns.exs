defmodule ControlKeel.Repo.Migrations.WidenPostgresTextColumns do
  use Ecto.Migration

  # `:string` is varchar(255) on Postgres. An embedding is a JSON list of
  # hundreds of numbers, and notes and reasons are free text, so all of them can
  # exceed it. SQLite does not enforce the length, so nothing changes there.
  @columns [
    memory_embeddings: :embedding_text,
    review_audit_events: :note,
    finding_audit_events: :reason
  ]

  def up do
    if postgres?() do
      for {table, column} <- @columns do
        alter table(table) do
          modify column, :text
        end
      end
    end
  end

  # Narrowing again could fail on, or cut off, values stored since.
  def down, do: :ok

  defp postgres?, do: repo().__adapter__() == Ecto.Adapters.Postgres
end
