defmodule ControlKeel.Platform.RevokedAccessToken do
  @moduledoc """
  Denylist entry for one OAuth access token, named by its `jti` claim. The row is
  only needed until the token would have expired anyway.
  """

  use Ecto.Schema

  schema "revoked_access_tokens" do
    field :jti, :string
    field :expires_at, :utc_datetime

    timestamps(type: :utc_datetime, updated_at: false)
  end
end
