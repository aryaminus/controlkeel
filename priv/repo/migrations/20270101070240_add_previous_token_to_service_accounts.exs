defmodule ControlKeel.Repo.Migrations.AddPreviousTokenToServiceAccounts do
  use Ecto.Migration

  def change do
    alter table(:service_accounts) do
      add :previous_token_hash, :string
      add :previous_token_expires_at, :utc_datetime
    end

    create index(:service_accounts, [:previous_token_hash])
  end
end
