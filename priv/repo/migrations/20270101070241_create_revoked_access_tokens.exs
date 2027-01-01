defmodule ControlKeel.Repo.Migrations.CreateRevokedAccessTokens do
  use Ecto.Migration

  def change do
    create table(:revoked_access_tokens) do
      add :jti, :string, null: false
      add :expires_at, :utc_datetime, null: false
      timestamps(type: :utc_datetime, updated_at: false)
    end

    create unique_index(:revoked_access_tokens, [:jti])
    create index(:revoked_access_tokens, [:expires_at])
  end
end
