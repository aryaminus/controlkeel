defmodule ControlKeel.Repo.Migrations.CreateCommandApprovals do
  @moduledoc """
  One row per blocked shell command, keyed by session and content hash.
  `approved_at` is set only when a person allows it from a terminal. The command
  text is not stored, because it may hold the secret that was found.
  """

  use Ecto.Migration

  def change do
    create table(:command_approvals) do
      add :session_id, references(:sessions, on_delete: :delete_all), null: false
      add :content_sha256, :string, null: false
      add :content_bytes, :integer, null: false
      add :rule_ids, {:array, :string}, null: false, default: []
      add :finding_ids, {:array, :integer}, null: false, default: []
      add :approved_at, :utc_datetime
      add :approved_by, :string
      add :expires_at, :utc_datetime
      add :use_count, :integer, null: false, default: 0
      timestamps(type: :utc_datetime)
    end

    create unique_index(:command_approvals, [:session_id, :content_sha256])
  end
end
