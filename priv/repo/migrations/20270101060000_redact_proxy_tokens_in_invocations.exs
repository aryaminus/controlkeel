defmodule ControlKeel.Repo.Migrations.RedactProxyTokensInInvocations do
  use Ecto.Migration

  # Before 0.5.0 the recorded route held the session's proxy token.
  @route ~r{^/proxy/(openai|anthropic|gemini)/(?!\[REDACTED\])[^/?]+}

  def up, do: redact(repo())

  # The tokens are gone for good.
  def down, do: :ok

  @doc false
  def redact(repo) do
    %{rows: rows} =
      repo.query!(
        "SELECT id, CAST(metadata AS TEXT) FROM invocations WHERE CAST(metadata AS TEXT) LIKE '%/proxy/%'",
        [],
        log: false
      )

    for [id, json] <- rows,
        {:ok, %{"route" => route} = metadata} when is_binary(route) <- [Jason.decode(json)],
        redacted = Regex.replace(@route, route, "/proxy/\\1/[REDACTED]"),
        redacted != route do
      update!(repo, id, Jason.encode!(%{metadata | "route" => redacted}))
    end
  end

  defp update!(repo, id, json) do
    if repo.__adapter__() == Ecto.Adapters.Postgres do
      repo.query!(
        "UPDATE invocations SET metadata = CAST(CAST($1 AS TEXT) AS JSONB) WHERE id = $2",
        [json, id],
        log: false
      )
    else
      repo.query!("UPDATE invocations SET metadata = ? WHERE id = ?", [json, id], log: false)
    end
  end
end
