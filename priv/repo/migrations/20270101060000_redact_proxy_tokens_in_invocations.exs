defmodule ControlKeel.Repo.Migrations.RedactProxyTokensInInvocations do
  use Ecto.Migration

  # Before 0.5.0 the recorded route held the session's proxy token.
  @route ~r{/proxy/(openai|anthropic|gemini)/(?!\[REDACTED\])[^/?"\s]+}

  def up do
    %{rows: rows} =
      repo().query!(
        "SELECT id, CAST(metadata AS TEXT) FROM invocations WHERE CAST(metadata AS TEXT) LIKE '%/proxy/%'",
        [],
        log: false
      )

    for [id, metadata] <- rows,
        redacted = Regex.replace(@route, metadata, "/proxy/\\1/[REDACTED]"),
        redacted != metadata do
      update!(id, redacted)
    end
  end

  # The tokens are gone for good.
  def down, do: :ok

  defp update!(id, metadata) do
    if repo().__adapter__() == Ecto.Adapters.Postgres do
      repo().query!(
        "UPDATE invocations SET metadata = CAST(CAST($1 AS TEXT) AS JSONB) WHERE id = $2",
        [metadata, id],
        log: false
      )
    else
      repo().query!("UPDATE invocations SET metadata = ? WHERE id = ?", [metadata, id],
        log: false
      )
    end
  end
end
