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

    test "slugs, dated names, bare ids and numeric flags are allowed" do
      for content <- [
            "open books-to-read-in-2026-spring",
            "open Overview_2026-01-31_1234567890_report.csv",
            "open reports/AccountInsights-2026.pdf",
            "session 0f8fad5b-d9cb-469f-a165-70867728950e",
            "chrome --virtual-time-budget=4000"
          ] do
        assert Entropy.detect(content, %{"kind" => "shell"}, [@low_rule]) == [], content
      end
    end

    test "credentials shaped like those names are still detected" do
      for content <- [
            "tool --password books-to-read-in-2026-spring",
            "PASSWORD=books-to-read-in-2026-spring",
            "curl -H 'Authorization: Bearer 0f8fad5b-d9cb-469f-a165-70867728950e' example.test",
            "curl -H 'x-api-key: 0f8fad5b-d9cb-469f-a165-70867728950e' example.test",
            "tool --session-token-value=12345678",
            "echo " <> "xoxb" <> "-1234567890-abcdefghij-klmnop",
            "echo " <> "sk" <> "_live_abcdefghijkl_1234567890",
            "echo books-to-aB3dE9fG2hJ4kL6-2026"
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
end
