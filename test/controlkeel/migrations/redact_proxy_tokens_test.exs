defmodule ControlKeel.Migrations.RedactProxyTokensTest do
  use ControlKeel.DataCase, async: false

  import ControlKeel.MissionFixtures

  alias ControlKeel.Mission.Invocation

  Code.require_file(
    "../../../priv/repo/migrations/20270101060000_redact_proxy_tokens_in_invocations.exs",
    __DIR__
  )

  test "old routes lose the token and keep everything else" do
    session = session_fixture()

    ids =
      for route <- [
            "/proxy/openai/old-token_1/v1/responses",
            "/proxy/gemini/[REDACTED]/v1beta/chat/completions",
            "/api/other"
          ] do
        Repo.insert!(%Invocation{
          session_id: session.id,
          source: "proxy",
          tool: "t",
          provider: "openai",
          model: "m",
          decision: "allow",
          metadata: %{"route" => route, "note" => "it's \"kept\""}
        }).id
      end

    version = 20_270_101_060_000
    Repo.query!("DELETE FROM schema_migrations WHERE version = #{version}")

    Ecto.Migrator.up(
      Repo.Local,
      version,
      ControlKeel.Repo.Migrations.RedactProxyTokensInInvocations,
      log: false
    )

    assert Enum.map(ids, &Repo.get!(Invocation, &1).metadata["route"]) == [
             "/proxy/openai/[REDACTED]/v1/responses",
             "/proxy/gemini/[REDACTED]/v1beta/chat/completions",
             "/api/other"
           ]

    assert Repo.get!(Invocation, hd(ids)).metadata["note"] == "it's \"kept\""
  end
end
