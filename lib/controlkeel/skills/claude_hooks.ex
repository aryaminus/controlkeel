defmodule ControlKeel.Skills.ClaudeHooks do
  @moduledoc false

  def write_hooks(root) do
    hooks_dir = Path.join(root, ".claude/hooks")
    File.mkdir_p!(hooks_dir)

    hooks = [
      {"permission-request.sh",
       ControlKeel.Skills.Exporter.review_bridge_shell_contents("claude-code")},
      {"post-compact.sh", post_compact_hook()},
      {"pre-compact.sh", pre_compact_hook()},
      {"pre-tool-use-bash.sh",
       ControlKeel.Skills.Exporter.shell_gate_hook_contents(:claude_code)},
      {"pre-tool-use-write.sh",
       ControlKeel.Skills.Exporter.claude_plugin_validate_write_hook_contents()},
      {"stop.sh", ControlKeel.Skills.Exporter.stop_hook_contents()},
      {"user-prompt-submit.sh", user_prompt_submit_hook()}
    ]

    # Hooks earlier releases installed that only repeated static reminders
    # (or booted the CLI on every event). Remove them so an upgrade stops
    # firing them even when an older settings.json still references them.
    remove_retired_hooks(hooks_dir)

    paths =
      for {filename, content} <- hooks do
        path = Path.join(hooks_dir, filename)
        File.write!(path, content)
        File.chmod!(path, 0o755)
        %{"path" => path, "kind" => "hook"}
      end

    paths
  end

  @doc """
  Removes hook scripts earlier releases generated, but only when the file's
  contents show ControlKeel wrote it. A user script that happens to share a
  retired name is left alone.
  """
  def remove_retired_hooks(hooks_dir) do
    Enum.each(retired_hooks(), fn filename ->
      path = Path.join(hooks_dir, filename)

      with {:ok, contents} <- File.read(path),
           true <- ck_generated?(contents) do
        _ = File.rm(path)
      end
    end)
  end

  @doc "Whether the contents are a hook script that ControlKeel wrote."
  def ck_generated?(contents) do
    String.starts_with?(contents, "#!/usr/bin/env sh") and
      Regex.match?(~r/ControlKeel|ck_context|ck_validate|ck_bin\(\)/, contents)
  end

  @doc false
  def retired_hooks do
    [
      "config-change.sh",
      "post-tool-batch.sh",
      "post-tool-use-bash.sh",
      "session-start.sh",
      "subagent-start.sh",
      "subagent-stop.sh",
      "task-created.sh",
      "task-completed.sh"
    ]
  end

  defp post_compact_hook do
    """
    #!/usr/bin/env sh
    printf '{"systemMessage":"Context was compacted. You are in a ControlKeel-governed session: always call ck_context before proceeding, ck_validate before code or shell changes, and ck_finding for any issues you discover."}'
    """
  end

  defp pre_compact_hook do
    """
    #!/usr/bin/env sh
    printf '{"systemMessage":"Context compaction is about to run. Preserve the active ControlKeel gate, approved decisions, blocked findings, proof obligations, and next valid action in the compacted summary."}'
    """
  end

  defp user_prompt_submit_hook do
    """
    #!/usr/bin/env sh
    input=$(cat)
    prompt=$(printf '%s' "$input" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("prompt",""))' 2>/dev/null || echo "")
    [ -z "$prompt" ] && exit 0
    printf '%s' "$prompt" | grep -qE '(AKIA[0-9A-Z]{16}|sk-[A-Za-z0-9_-]{20,}|BEGIN (RSA|OPENSSH|PGP) PRIVATE KEY)' && printf '{"decision":"block","reason":"Potential secret in prompt. Remove credentials before continuing."}'
    exit 0
    """
  end
end
