defmodule ControlKeel.Skills.WriteHookTest do
  @moduledoc "Runs the generated pre-write hooks against a stand-in `controlkeel`."
  use ExUnit.Case, async: true

  alias ControlKeel.Skills.Exporter

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    # Saves its arguments, and blocks when they contain BLOCK-ME.
    stub = Path.join(tmp_dir, "controlkeel")

    File.write!(stub, """
    #!/bin/sh
    printf '%s\\n' "$@" > "#{tmp_dir}/args"
    case "$*" in
      *BLOCK-ME*) printf '%s' '{"decision":"block"}'; exit 1 ;;
      *) printf '%s' '{"decision":"allow"}' ;;
    esac
    """)

    File.chmod!(stub, 0o755)

    File.write!(
      Path.join(tmp_dir, "claude.sh"),
      Exporter.claude_plugin_validate_write_hook_contents()
    )

    File.write!(Path.join(tmp_dir, "cursor.sh"), Exporter.cursor_validate_write_hook_contents())
    :ok
  end

  # `tools` limits which programs the hook can find.
  defp run(tmp_dir, host, event, tools \\ nil) do
    File.write!(Path.join(tmp_dir, "event"), Jason.encode!(event))
    File.rm(Path.join(tmp_dir, "args"))

    path = if tools, do: [{"PATH", tools}], else: []

    {output, 0} =
      System.cmd("/bin/sh", ["-c", ~s(/bin/sh "$1" < "$2"), "sh"] ++ paths(tmp_dir, host),
        env: [{"CONTROLKEEL_BIN", Path.join(tmp_dir, "controlkeel")} | path]
      )

    args = with {:ok, text} <- File.read(Path.join(tmp_dir, "args")), do: text
    {output, args}
  end

  defp paths(tmp_dir, host), do: [Path.join(tmp_dir, host <> ".sh"), Path.join(tmp_dir, "event")]

  defp denied?("claude", output) do
    get_in(Jason.decode!(output), ["hookSpecificOutput", "permissionDecision"]) == "deny"
  end

  defp denied?("cursor", output), do: Jason.decode!(output)["permission"] == "deny"

  for host <- ["claude", "cursor"] do
    test "#{host}: the content being written decides", %{tmp_dir: tmp_dir} do
      inputs = [
        %{"file_path" => "app/.env", "content" => "BLOCK-ME"},
        %{"file_path" => "app/.env", "content" => "-starts with a dash BLOCK-ME"},
        %{"file_path" => "app/.env", "old_string" => "a", "new_string" => "BLOCK-ME"},
        %{"path" => "app/.env", "contents" => "BLOCK-ME"},
        %{
          "file_path" => "app/.env",
          "edits" => [%{"new_string" => "fine"}, %{"new_string" => "BLOCK-ME"}]
        }
      ]

      for input <- inputs do
        {output, _args} =
          run(tmp_dir, unquote(host), %{"tool_name" => "Write", "tool_input" => input})

        assert denied?(unquote(host), output), inspect(input)
      end

      # Text being removed is not what gets written.
      {output, args} =
        run(tmp_dir, unquote(host), %{
          "tool_name" => "Edit",
          "tool_input" => %{
            "file_path" => "app/.env",
            "old_string" => "BLOCK-ME",
            "new_string" => "fine"
          }
        })

      refute denied?(unquote(host), output)
      assert args =~ "--content=fine\n--path=app/.env\n"
    end

    test "#{host}: other files are not validated, and large content is cut", %{tmp_dir: tmp_dir} do
      event = &%{"tool_name" => "Write", "tool_input" => %{"file_path" => &1, "content" => &2}}

      assert {_output, {:error, :enoent}} =
               run(tmp_dir, unquote(host), event.("lib/app.ex", "BLOCK-ME"))

      {output, args} =
        run(tmp_dir, unquote(host), event.("app/.env", String.duplicate("é", 200_000)))

      refute denied?(unquote(host), output)
      assert args |> String.graphemes() |> Enum.count(&(&1 == "é")) == 30_000
    end

    test "#{host}: a quote in the path cannot break the reply", %{tmp_dir: tmp_dir} do
      {output, _args} =
        run(tmp_dir, unquote(host), %{
          "tool_name" => "Write",
          "tool_input" => %{"file_path" => ~S(a"\b/.env), "content" => "BLOCK-ME"}
        })

      assert denied?(unquote(host), output)
    end

    @tag skip: is_nil(System.find_executable("python3"))
    test "#{host}: works without jq", %{tmp_dir: tmp_dir} do
      tools = Path.join(tmp_dir, "tools")
      File.mkdir_p!(tools)

      for name <- ~w(cat grep tr python3 perl git), path = System.find_executable(name) do
        File.ln_s!(path, Path.join(tools, name))
      end

      {output, _args} =
        run(
          tmp_dir,
          unquote(host),
          %{
            "tool_name" => "Edit",
            "tool_input" => %{"file_path" => ".env", "edits" => [%{"new_string" => "BLOCK-ME"}]}
          },
          tools
        )

      assert denied?(unquote(host), output)
    end
  end

  test "cursor: a delete, and the older event shape, still work", %{tmp_dir: tmp_dir} do
    {_output, args} =
      run(tmp_dir, "cursor", %{"tool_name" => "Delete", "input" => %{"path" => ".env"}})

    assert args =~ "--content=Delete to .env"
  end
end
