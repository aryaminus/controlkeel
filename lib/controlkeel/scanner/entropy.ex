defmodule ControlKeel.Scanner.Entropy do
  @moduledoc false

  alias ControlKeel.Policy.Rule
  alias ControlKeel.Scanner.Finding

  def detect(content, input, rules) when is_binary(content) and is_list(rules) do
    Enum.flat_map(rules, fn
      %Rule{matcher: %{"type" => "entropy"} = matcher} = rule ->
        candidate_pattern = Map.get(matcher, "candidate_pattern", "[A-Za-z0-9_\\-=/+]{20,}")
        min_length = Map.get(matcher, "min_length", 20)
        threshold = Map.get(matcher, "threshold", 3.5)

        content
        |> then(&Regex.scan(Regex.compile!(candidate_pattern), &1))
        |> List.flatten()
        |> Enum.uniq()
        |> Enum.filter(&(byte_size(&1) >= min_length))
        |> Enum.filter(&high_entropy?(&1, threshold))
        |> Enum.reject(&benign_code_or_path_token?(content, &1))
        |> Enum.reject(&inline_data_uri_payload?(content, &1))
        |> Enum.map(&finding_from_candidate(rule, input, &1))

      _rule ->
        []
    end)
  end

  defp entropy(value) when is_binary(value) and value != "" do
    value
    |> String.to_charlist()
    |> Enum.frequencies()
    |> Enum.reduce(0.0, fn {_char, count}, acc ->
      probability = count / byte_size(value)
      acc - probability * :math.log2(probability)
    end)
  end

  defp entropy(_value), do: 0.0

  defp high_entropy?(value, threshold) do
    entropy(value) >= threshold and
      String.match?(value, ~r/[A-Za-z]/) and
      String.match?(value, ~r/[0-9]/)
  end

  defp inline_data_uri_payload?(content, candidate) do
    pattern = ~r/data:image\/[a-z0-9.+-]+;base64,#{Regex.escape(candidate)}/i
    Regex.match?(pattern, content)
  end

  defp benign_code_or_path_token?(content, candidate) do
    migration_path?(content, candidate) or
      url_path_fragment?(content, candidate) or
      plain_path_value?(content, candidate) or
      ordinary_name?(content, candidate) or
      git_revision?(content, candidate) or
      github_revision?(content, candidate) or
      git_revision_variable?(content, candidate)
  end

  # Names people and tools write: `MAX_UPLOAD_BYTES=209715200`,
  # `--max-diagnostics=100`, `acme-embed-2B-q8_0`, `agent-<hex>` under a local
  # path. Judged piece by piece, because a long name has high entropy as a whole
  # while a secret has a long random run in it.
  # UUIDs name things too: sessions, builds, records.
  @uuid ~r/(?<![0-9A-Za-z])[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}(?![0-9A-Za-z])/i

  # So do times: `rollout-2026-12-31T09-14-00`.
  @timestamp ~r/(?<![0-9A-Za-z])\d{4}-\d{2}-\d{2}T\d{2}-?\d{2}(?:-?\d{2})?Z?(?![0-9A-Za-z])/

  defp ordinary_name?(content, candidate) do
    {names, ids} =
      @uuid
      |> Regex.replace(candidate, "uuid")
      |> then(&Regex.replace(@timestamp, &1, "time"))
      |> String.split(["/", "-", "_", ".", "=", "+"], trim: true)
      |> Enum.split_with(&ordinary_piece?/1)

    {words, mixed} = Enum.split_with(names, &Regex.match?(~r/^(?:[A-Za-z]+|\d+)$/, &1))

    length(mixed) <= length(words) + 1 and
      (ids == [] or short_id?(words, ids) or file_ids?(content, candidate, ids) or
         public_node_id?(candidate)) and
      not credential_value?(content, candidate)
  end

  # A word, a number, or a short mix with one number in it (`q8`, `E2B`). A
  # longer mix must read as words (`SQLite3MultipleCiphers`): random text
  # switches between cases and digits every one or two characters.
  defp ordinary_piece?(piece) do
    runs = Regex.scan(~r/[A-Z]?[a-z]+|[A-Z]+|\d+/, piece)
    numbers = Enum.count(runs, fn [run] -> run =~ ~r/^\d/ end)
    readable? = byte_size(piece) >= 3 * length(runs)

    cond do
      byte_size(piece) <= 4 -> true
      numbers > 1 -> false
      piece =~ ~r/^(?:[a-z]+|[A-Z]+|\d+)$/ -> true
      piece =~ ~r/[a-z]/ and piece =~ ~r/[A-Z]/ -> readable? or byte_size(piece) <= 6
      true -> byte_size(piece) <= 12
    end
  end

  # One abbreviated hash at the end of a name (`dependabot/npm/dev-tools-9590037cbf`).
  defp short_id?(words, ids) do
    length(words) >= 3 and match?([_], ids) and hd(ids) =~ ~r/^[0-9a-f]{5,12}$/
  end

  # Lowercase hex in a file name or a local path: a build hash, a digest or a
  # task directory. The same hex by itself, or in a URL path, still counts.
  defp file_ids?(content, candidate, ids) do
    {_name, value} = split_name(candidate)

    Enum.all?(ids, &(&1 =~ ~r/^[0-9a-f]{5,64}$/)) and
      (local_path?(content, value) or built_file?(content, candidate))
  end

  defp built_file?(content, candidate) do
    Regex.match?(
      ~r/#{Regex.escape(candidate)}\.(?:m?js|css|map|json|html|png|svg|woff2?|ttf|wasm|md|txt|log|patch|diff)\b/,
      content
    )
  end

  # GitHub's node ids (`PRRT_kwDO...`) are public names for issues, pull
  # requests and comments, and don't grant anything.
  defp public_node_id?(candidate) do
    {_name, value} = split_name(candidate)
    Regex.match?(~r/^[A-Z][A-Za-z]{0,5}_kwDO[A-Za-z0-9_-]{4,32}$/, value)
  end

  # A full commit id handed to a Git command that reads or moves to a revision.
  defp git_revision?(content, candidate) do
    Regex.match?(~r/^[0-9a-f]{40}$/, candidate) and
      git_revision_argument?(content, candidate) and
      not credential_value?(content, candidate)
  end

  # `argument` is a pattern for the commit id, or for the variable that holds it.
  defp git_revision_argument?(content, argument) do
    Regex.match?(
      ~r/\bgit\s+(?:-C\s+\S+\s+)?(?:show|log|diff|checkout|switch|cherry-pick|rev-parse|merge-base|cat-file|revert|merge|rebase|reset|ls-tree|blame|branch|worktree|archive)\s(?:[^\n;|&]*[\s.^~"'])?["']?#{argument}(?![0-9A-Za-z@])/,
      content
    )
  end

  # A full commit id handed to the GitHub CLI: `gh pr merge --match-head-commit <sha>`,
  # `gh run list --commit <sha>` or `gh api repos/acme/app/commits/<sha>`.
  defp github_revision?(content, candidate) do
    with [_, sha] <- Regex.run(~r/(?:^|[\/=])([0-9a-f]{40})$/, candidate) do
      Regex.match?(
        ~r/\bgh\s(?:[^\n;|&]*\s)?(?:--(?:match-head-commit|commit)(?:\s+|=)["']?|api\s[^\n;|&]*\/commits\/)#{sha}(?![0-9A-Za-z@])/,
        content
      ) and not credential_value?(content, candidate)
    else
      _ -> false
    end
  end

  # A full commit id kept in a variable that a Git command then reads:
  # `S=<sha>; git show $S`.
  defp git_revision_variable?(content, candidate) do
    with {name, value} when is_binary(name) <- split_name(candidate),
         true <- Regex.match?(~r/^[0-9a-f]{40}$/, value) do
      name = Regex.escape(name)

      git_revision_argument?(content, "\\$(?:#{name}\\b|\\{#{name}\\})") and
        not credential_value?(content, candidate)
    else
      _ -> false
    end
  end

  # The value sits where a credential goes: after `Bearer`, in a credential flag
  # or in a credential-named key. A number of tokens is not a token.
  defp credential_value?(content, candidate) do
    {name, value} = split_name(candidate)

    not (is_binary(name) and token_count?(name, value)) and
      ((is_binary(name) and credential_name?(name)) or credential_context?(content, candidate))
  end

  defp token_count?(name, value) do
    Regex.match?(~r/tokens$/i, name) and Regex.match?(~r/^\d{1,9}$/, value)
  end

  # The candidate may carry a `NAME=` or `--flag=` prefix, since `=` and `-` are
  # in the candidate alphabet. Judge the name and the path value separately.
  defp plain_path_value?(content, candidate) do
    {name, value} = split_name(candidate)

    (word_path?(value) or file_path?(content, candidate, value)) and
      not (is_binary(name) and credential_name?(name)) and
      not credential_context?(content, candidate)
  end

  defp split_name(candidate) do
    case Regex.run(~r/^((?:--?)?[A-Za-z_][A-Za-z0-9_-]*)=(.+)$/, candidate) do
      [_, name, value] -> {name, value}
      _ -> {nil, candidate}
    end
  end

  # The candidate is an auth scheme value (`Bearer <x>`) or is assigned to a
  # credential-named key (`GITHUB_TOKEN=<x>`, `"secret": "<x>"`). A keyword
  # inside some other argument, such as a `secret_scan.py` script, does not
  # count.
  defp credential_context?(content, candidate) do
    escaped = Regex.escape(candidate)

    Regex.match?(~r/\b(?:bearer|basic)\s+["']?#{escaped}/i, content) or
      url_password?(content, candidate) or
      user_password?(content, escaped) or
      credential_flag_value?(content, escaped) or
      credential_assignment?(content, escaped)
  end

  # `curl -u user:<x>` and `--user user:<x>`.
  defp user_password?(content, escaped) do
    Regex.match?(~r/\s(?:-u|--(?:proxy-)?user)[\s=]*["']?[^\s:"']*:#{escaped}/, content)
  end

  # `scheme://user:<x>@host` or `scheme://<x>@host`.
  # `/` is in the candidate alphabet, so the candidate may start with the `//`.
  defp url_password?(content, candidate) do
    escaped = candidate |> String.trim_leading("/") |> Regex.escape()
    Regex.match?(~r/:\/\/(?:[^\s\/@"']*:[^\s@"']*|[^\s\/@"']*)#{escaped}[^\s@"']*@/, content)
  end

  # `GITHUB_TOKEN=<x>` or `"secret": "<x>"`, but not `PASSWORD_FILE=<path>`.
  defp credential_assignment?(content, escaped) do
    ~r/([A-Za-z0-9_-]+)["']?\s*[:=]\s*["']?#{escaped}/
    |> Regex.scan(content, capture: :all_but_first)
    |> List.flatten()
    |> Enum.any?(&credential_name?/1)
  end

  defp credential_name?(name) do
    Regex.match?(~r/token|secret|password|passwd|pass|api[_-]?key|auth/i, name) and
      not Regex.match?(~r/(?:file|path|dir)$/i, name)
  end

  # `--password <x>`, `--api-key=<x>` and similar. Flags that take a file or
  # directory (`--password-file`, `--token-path`) carry a path, not a secret.
  defp credential_flag_value?(content, escaped) do
    ~r/(?:^|\s)(--?[A-Za-z0-9_-]+)(?:\s+|=)["']?#{escaped}/
    |> Regex.scan(content, capture: :all_but_first)
    |> List.flatten()
    |> Enum.any?(&credential_name?/1)
  end

  # API or file paths made of plain words, plain numbers and UUIDs, such as a
  # GitHub `pulls/<n>/comments` path or a session directory. Words must be
  # lowercase, Capitalized or UPPERCASE; base64 secrets mix case and digits
  # inside a run, so they don't take this shape. A candidate right after a
  # credential keyword is never treated as a path.
  # One short lowercase id (a task id or short commit SHA) is also allowed;
  # it is too short to be a credential on its own.
  defp word_path?(candidate) do
    segments = String.split(candidate, "/", trim: true)
    {plain, other} = Enum.split_with(segments, &path_segment?/1)

    case other do
      [] -> length(plain) >= 2
      [id] -> length(plain) >= 3 and Regex.match?(~r/^[a-z0-9]{1,12}(?:\.[a-z]+)?$/, id)
      _ -> false
    end
  end

  # Plain-word paths with one id that only makes sense as part of a file path:
  # a short mixed-case file name with an extension, such as a video id, or a
  # digest directory under a local path (`~/cache/<md5>/tool/run.js`).
  defp file_path?(content, candidate, value) do
    segments = String.split(value, "/", trim: true)

    case Enum.reject(segments, &path_segment?/1) do
      [id] ->
        media_file?(content, candidate, segments, id) or
          digest_directory?(content, value, segments, id)

      _ ->
        false
    end
  end

  defp media_file?(content, candidate, segments, id) do
    length(segments) >= 3 and id == List.last(segments) and
      Regex.match?(~r/^[A-Za-z0-9]{1,12}$/, id) and
      Regex.match?(~r/#{Regex.escape(candidate)}\.[a-z][a-z0-9]{1,4}\b/, content)
  end

  defp digest_directory?(content, value, segments, id) do
    length(segments) >= 4 and id != List.last(segments) and
      Regex.match?(~r/^(?:[0-9a-f]{32}|[0-9a-f]{40}|[0-9a-f]{64})$/, id) and
      local_path?(content, value)
  end

  # The word holding the path starts with `/`, `~/`, `./`, `../` or a hidden
  # directory (`.git/`). Takes the
  # value without its `NAME=` or `--flag=` prefix, because words split at `=`.
  defp local_path?(content, value) do
    content
    |> String.split(~r/[\s"'=]+/, trim: true)
    |> Enum.any?(fn word ->
      String.contains?(word, value) and Regex.match?(~r/^(?:~|\.{1,2}|\.[a-z]+)?\//, word)
    end)
  end

  defp path_segment?(segment) do
    Regex.match?(~r/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i, segment) or
      segment
      |> String.split(["-", "_", "."], trim: true)
      |> Enum.all?(&Regex.match?(~r/^(?:[A-Z]?[a-z]+|[A-Z]{1,8}|\d+)$/, &1))
  end

  defp migration_path?(content, candidate) do
    Regex.match?(
      ~r/^(?:[A-Za-z0-9_-]+\/)*priv\/repo\/migrations\/[0-9]{14}_[a-z0-9_]+$/,
      candidate
    ) and
      String.contains?(content, candidate <> ".exs")
  end

  defp url_path_fragment?(content, candidate) do
    String.contains?(candidate, "/") and
      Regex.match?(~r/^[A-Za-z0-9_.\/-]+$/, candidate) and
      Regex.match?(~r/https?:\/\/[A-Za-z0-9_.\/-]*#{Regex.escape(candidate)}/, content)
  end

  defp finding_from_candidate(rule, input, candidate) do
    redacted = Finding.redact(candidate)

    %Finding{
      id: fingerprint(rule.id, redacted, input),
      severity: rule.severity,
      category: rule.category,
      rule_id: rule.id,
      decision: Finding.action_to_decision(rule.action),
      plain_message: rule.plain_message,
      location: %{
        "path" => Map.get(input, "path"),
        "kind" => Map.get(input, "kind", "code")
      },
      metadata: %{
        "scanner" => "fast_path",
        "matcher" => "entropy",
        "matched_text_redacted" => redacted,
        "entropy" => Float.round(entropy(candidate), 3)
      }
    }
  end

  defp fingerprint(rule_id, redacted, input) do
    seed =
      [rule_id, redacted, Map.get(input, "path"), Map.get(input, "kind")]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(":")

    "fp_" <> (:crypto.hash(:sha256, seed) |> Base.encode16(case: :lower) |> binary_part(0, 12))
  end
end
