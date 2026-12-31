defmodule ControlKeel.Scanner.Patterns do
  @moduledoc false

  alias ControlKeel.Policy.Rule
  alias ControlKeel.Scanner.Finding

  def detect(content, input, rules) when is_binary(content) and is_list(rules) do
    Enum.flat_map(rules, fn
      %Rule{matcher: %{"type" => "regex", "patterns" => patterns} = matcher} = rule ->
        if applies_to_path?(matcher, input),
          do: detect_rule(content, input, rule, List.wrap(patterns)),
          else: []

      _rule ->
        []
    end)
  end

  # `path_pattern` limits a language-specific rule to files of that language.
  # Without a path the language is unknown, so the rule stays quiet.
  # Windows separators are normalized, so patterns only need `/`.
  defp applies_to_path?(%{"path_pattern" => pattern}, input) do
    case Map.get(input, "path") do
      path when is_binary(path) ->
        Regex.match?(Regex.compile!(pattern), String.replace(path, "\\", "/"))

      _ ->
        false
    end
  end

  defp applies_to_path?(_matcher, _input), do: true

  defp detect_rule(content, input, rule, patterns) do
    patterns
    |> Enum.map(&Regex.compile!/1)
    |> Enum.reduce_while([], fn regex, acc ->
      # Look past exempt matches, so a runtime value never hides a literal
      # credential that comes after it.
      regex
      |> Regex.scan(content)
      |> Enum.find(fn [match | _rest] -> not runtime_credential?(rule, input, match) end)
      |> case do
        nil -> {:cont, acc}
        [match | _rest] -> {:halt, [finding_from_match(rule, input, match)]}
      end
    end)
  end

  defp credential_rule?(rule) do
    rule.id in ["secret.hardcoded_credential", "software.hardcoded_credential"]
  end

  defp runtime_credential?(rule, input, match) do
    credential_rule?(rule) and
      (interpolated_runtime_value?(match) or sentence?(match) or
         (shell_input?(input) and shell_runtime_value?(match)))
  end

  defp shell_input?(input) do
    Map.get(input, "kind") == "shell" or
      Path.extname(Map.get(input, "path") || "") in [".sh", ".bash", ".zsh"]
  end

  # Commands that read a value from outside the script. Any other command could
  # be handed the secret as an argument, so it isn't exempt.
  @shell_value_readers Enum.join(
                         [
                           "(?:cat\\s+|<\\s*)[\\w.\\/~$-]+",
                           "printenv\\s+[A-Za-z_]\\w*",
                           "openssl\\s+rand(?:\\s+-(?:hex|base64))?\\s+\\d+",
                           "gh\\s+auth\\s+token"
                         ],
                         "|"
                       )

  # A double-quoted `$OTHER`, `${OTHER}` or `$(cat file)` is read at run time.
  # Single quotes don't expand and `${X:-default}` can hold a literal, so those
  # still count. So does a bare lowercase `$name`, which is also what a password
  # starting with `$` looks like; `${name}` is unambiguous.
  defp shell_runtime_value?(match) do
    Regex.match?(
      ~r/="(?:\$[A-Z_][A-Z0-9_]*|\$\{[A-Za-z_]\w*\}|\$\(\s*(?:#{@shell_value_readers})\s*\))"$/,
      match
    )
  end

  # Interface text under a key such as `wrongPassword`: three words or more that
  # end the way a sentence does.
  defp sentence?(match) do
    Regex.match?(~r/[:=]\s*["']\s*(?:[^\s"']+\s+){2,}[^\s"']+[.!?…।۔。]\s*["']$/u, match)
  end

  defp interpolated_runtime_value?(match) do
    Regex.match?(~r/[:=]\s*["']\s*#\{[^}]+\}\s*["']$/, match)
  end

  defp finding_from_match(rule, input, match) do
    redacted = Finding.redact(match)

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
        "matcher" => "regex",
        "matched_text_redacted" => redacted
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
