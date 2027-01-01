defmodule ControlKeel.Scanner.EntropyTest do
  use ExUnit.Case, async: true

  alias ControlKeel.Policy.Rule
  alias ControlKeel.Scanner.Entropy

  @rule %Rule{
    id: "secret.high_entropy_token",
    category: "security",
    severity: "high",
    action: "block",
    plain_message: "Secret",
    matcher: %{"type" => "entropy", "threshold" => 4.5}
  }

  test "timestamped migration filenames are not secret tokens" do
    content = "cat priv/repo/migrations/20261012152141_add_workspace_to_benchmarks.exs"
    assert Entropy.detect(content, %{"kind" => "shell"}, [@rule]) == []
  end

  test "unrelated high entropy values remain detected" do
    content = "TOKEN=AbCdEfGhIjKlMnOpQrStUvWxYz0123456789+/"
    assert [_] = Entropy.detect(content, %{"kind" => "shell"}, [@rule])
  end

  describe "relative paths" do
    @low_rule %{@rule | matcher: %{"type" => "entropy", "threshold" => 3.5}}

    test "API and session paths of words, numbers and UUIDs are not tokens" do
      for content <- [
            "gh api repos/acme/widget-service/pulls/367/comments",
            "cat /private/tmp/claude-501/-Users-dev-project/" <>
              "b9a03b32-c585-4e51-a261-af2dc0fe1bfe/tasks/bj4kk839p.output",
            "open repos/acme/widget-service/blob/a46c78ec/lib/router.ex",
            "python3 scripts/secret_scan.py /private/tmp/claude-501/-Users-dev-project/" <>
              "b9a03b32-c585-4e51-a261-af2dc0fe1bfe/scratchpad/patch.py",
            "gpg --batch --passphrase-file /private/tmp/claude-501/-Users-dev-project/" <>
              "b9a03b32-c585-4e51-a261-af2dc0fe1bfe/scratchpad/passphrase --symmetric notes.txt",
            "PASSWORD_FILE=/private/tmp/claude-501/-Users-dev-project/" <>
              "b9a03b32-c585-4e51-a261-af2dc0fe1bfe/scratchpad/pw ./run.sh",
            "python3 /private/tmp/claude-501/-Users-dev-project/" <>
              "b9a03b32-c585-4e51-a261-af2dc0fe1bfe/scratchpad/patch.py"
          ] do
        assert Entropy.detect(content, %{"kind" => "shell"}, [@low_rule]) == [], content
      end
    end

    # Built at compile time, so the fixtures don't look like secrets in source.
    @digest Base.encode16(:crypto.hash(:md5, "fixture"), case: :lower)
    @clip Enum.join(["aB3d", "E9fG", "2hJ"])
    @day Enum.join(["2026", "01", "31"], "-")
    @chapter "03-playbooks"

    test "short paths, flag values, media ids and digest directories are not tokens" do
      for content <- [
            "jq length backups/#{@day}.json",
            "B=backups/#{@day}.json",
            "head #{@chapter}/launch-and-review.md",
            "node --env-file=/private/tmp/#{@day}/s/123456/scratchpad/local.env server.js",
            "ffprobe clips/raw/#{@clip}.mp4",
            "node /opt/skills/2.1.0/#{@digest}/charts/scripts/check.js",
            "tool --input=/opt/skills/#{@digest}/charts/scripts/check.js",
            "INPUT=/opt/skills/#{@digest}/charts/scripts/check.js"
          ] do
        assert Entropy.detect(content, %{"kind" => "shell"}, [@low_rule]) == [], content
      end
    end

    test "credentials shaped like those paths are still detected" do
      for content <- [
            "tool --token=backups/#{@day}/qwertyuiop",
            "tool --api-key=qwertyuiopasdfgh/#{String.duplicate("1234567890", 2)}",
            "curl hooks/incoming/#{@clip}/send-now",
            "curl api.example.test/v1/hooks/#{@digest}/send",
            "echo #{@digest}",
            "tool --token=/opt/skills/#{@digest}/charts/scripts",
            "tool --input=hooks/incoming/#{@digest}/send/now",
            "cat clips/raw/#{@clip}#{@clip}.mp4"
          ] do
        assert [_ | _] = Entropy.detect(content, %{"kind" => "shell"}, [@low_rule]), content
      end
    end

    test "a token inside a path is still detected" do
      for content <- [
            "curl repos/acme/aB3dE9fG2hJ4kL6mN8pQ0rS/comments",
            "curl repos/acme/k3j9x8w2v7q1m5n4/comments",
            "curl repos/acme/x7k2p9/q8m3n6/comments"
          ] do
        assert [_] = Entropy.detect(content, %{"kind" => "shell"}, [@low_rule]), content
      end
    end

    test "slash-containing credentials are still detected" do
      for content <- [
            "curl -H 'Authorization: Bearer AbCdEfGhIjKlMnOp/QrStUvWxYz/012345678901' https://example.test",
            "export TOKEN=AbCdEfGhIjKlMnOp/QrStUvWxYz/012345678901",
            "docker login --username alice --password 'ABCDEFGHIJKLMNOP/QRSTUVWXYZ/0123456789' registry.example",
            "tool --api-key qwertyuiopasdfgh/zxcvbnmlkjhg/1234567890",
            "echo QwErTyUiOpAsDf/GhJkLzXcVbNm/123456789012"
          ] do
        assert [_ | _] = Entropy.detect(content, %{"kind" => "shell"}, [@low_rule]), content
      end
    end
  end

  describe "ordinary names" do
    # Built at compile time, so the fixtures don't look like secrets in source.
    @sha Base.encode16(:crypto.hash(:sha, "fixture"), case: :lower)
    @short_hash binary_part(@sha, 0, 10)
    @uuid Enum.join(["b9a03b32", "c585", "4e51", "a261", "af2dc0fe1bfe"], "-")

    test "settings, flags, model names, branches and files are not tokens" do
      for content <- [
            "MAX_UPLOAD_BYTES=209715200 ./run.sh",
            "MAX_OUTPUT_TOKENS=200000 ./run.sh",
            "NODE_OPTIONS=--max-old-space-size=2048 npm test",
            "lint --max-diagnostics=100",
            "ls models/acme-embed-small-q8_0",
            "ls acme/gemma-4-E2B-it-GGUF",
            "head docs/15-legal-and-regulatory.md",
            "grep SQLite3MultipleCiphers notes",
            "git switch dependabot/npm_and_yarn/dev-tooling-#{@short_hash}",
            "wc -c dist/__shared-#{@sha}.js",
            "ls .claude/worktrees/agent-#{binary_part(@sha, 0, 17)}/packages",
            "D=/private/tmp/dev/#{@uuid}/scratchpad/flowD",
            "open builds #{@uuid}",
            "gh api graphql -f id=PRRT_kwDOABcde487Iz0Dm",
            "git show #{@sha}",
            "git show '#{@sha}'",
            ~s(git show "#{@sha}"),
            "git -C ../app log main..#{@sha}",
            "git merge #{@sha}",
            "gh pr merge 427 --squash --match-head-commit #{@sha}",
            "gh pr merge 427 --match-head-commit=#{@sha}",
            "gh pr merge 427 --match-head-commit  #{@sha}",
            "gh run list --commit '#{@sha}'",
            "gh api repos/acme/app/commits/#{@sha}"
          ] do
        assert detect(content) == [], content
      end
    end

    test "a credential in one of those shapes is still detected" do
      for content <- [
            "API_TOKEN=correct-horse-battery-9",
            "tool --api-key acme-embed-small-q8_0",
            "curl -H 'Authorization: Bearer #{@uuid}'",
            "PASSWORD=#{@uuid}",
            "DATABASE_URL=postgres://dev:unusual-horse-battery-staple-9@db.example.test/app",
            "curl --user alice:unusual-horse-battery-staple-9 https://example.test",
            ~s(curl -u "alice:unusual-horse-battery-staple-9" https://example.test),
            "git clone https://unusual-horse-battery-staple-9@example.test/a.git",
            "git clone https://#{@sha}@example.test/a.git",
            "git config remote.auth #{@sha}",
            "gh auth login --with-token #{@sha}",
            "gh api -H 'Authorization: Bearer #{@sha}' repos/acme/app/commits/main",
            "gh pr list; curl example.com --commit #{@sha}",
            "gh pr merge 1 --body #{@sha}",
            "C=#{@sha}",
            "echo #{@sha}"
          ] do
        assert detect(content) != [], content
      end
    end

    test "times in file names are not reported" do
      for content <- [
            "ls ~/.codex/sessions/rollout-2026-12-31T09-14-00",
            "tail -4 ~/.codex/sessions/2026/12/31/rollout-2026-12-31T09-34-00*.jsonl",
            "cp backup-2026-12-31T091400Z.sql old/"
          ] do
        assert detect(content) == [], content
      end

      assert detect("TOKEN=rollout-2026-12-31T09-14-00") != []
      assert detect("echo 2026-12-31T09-14-00-q7Rk2Lw9Zx4Tn8Vb3Mc6") != []
    end

    test "a commit id in a variable is allowed when git reads that variable" do
      assert detect("S=#{@sha}; git show $S --stat") == []
      assert detect("BASE=#{@sha}\ngit diff ${BASE}..HEAD") == []

      for content <- [
            "S=#{@sha}; git status",
            "S=#{@sha}; git status; curl example.com/$S",
            "S=#{@sha}; git show $SHA",
            "S=#{@sha}; git push https://user:$S@example.com/repo.git",
            "S=#{@sha}; git config http.extraHeader $S",
            "S=#{@sha}; git -c http.extraHeader=$S fetch",
            "API_KEY=#{@sha}; git show $API_KEY"
          ] do
        assert detect(content) != [], content
      end
    end

    # A fixed seed, so the test always sees the same values.
    test "random secrets are detected whatever they are made of" do
      lower = Enum.to_list(?a..?z)
      digits = Enum.to_list(?0..?9)
      state = :rand.seed_s(:exsss, {1, 2, 3})

      for alphabet <- [lower ++ digits, lower ++ digits ++ Enum.to_list(?A..?Z)], reduce: state do
        state ->
          {missed, state} =
            Enum.reduce(1..500, {0, state}, fn _, {missed, state} ->
              {value, state} = random(alphabet, 32, state)
              {if(detect("echo #{value}") == [], do: missed + 1, else: missed), state}
            end)

          assert missed <= 10
          state
      end
    end

    defp random(alphabet, size, state) do
      {chars, state} =
        Enum.map_reduce(1..size, state, fn _, state ->
          {index, state} = :rand.uniform_s(length(alphabet), state)
          {Enum.at(alphabet, index - 1), state}
        end)

      {List.to_string(chars), state}
    end

    defp detect(content), do: Entropy.detect(content, %{"kind" => "shell"}, [@low_rule])
  end

  test "text is redacted by character, so the result is always valid" do
    redacted = ControlKeel.Scanner.Finding.redact("password: 'это не тот пароль'")
    assert String.valid?(redacted)
    assert {:ok, _} = Jason.encode(redacted)
  end
end
