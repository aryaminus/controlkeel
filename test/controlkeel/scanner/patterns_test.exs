defmodule ControlKeel.Scanner.PatternsTest do
  use ExUnit.Case, async: true

  alias ControlKeel.Policy.PackLoader
  alias ControlKeel.Scanner.Patterns

  setup do
    {:ok, rules: PackLoader.load!("baseline")}
  end

  test "detects AWS-style access keys", %{rules: rules} do
    content = ~s(export AWS_ACCESS_KEY_ID="AKIAIOSFODNN7EXAMPLE")

    findings = Patterns.detect(content, %{"path" => "deploy.sh", "kind" => "shell"}, rules)

    assert Enum.any?(findings, &(&1.rule_id == "secret.aws_access_key"))

    finding = Enum.find(findings, &(&1.rule_id == "secret.aws_access_key"))
    assert finding.decision == "block"
    assert finding.location == %{"path" => "deploy.sh", "kind" => "shell"}
    assert finding.metadata["matched_text_redacted"] =~ "AKIA"
  end

  test "detects basic SQL injection patterns", %{rules: rules} do
    content =
      ~s(query = "SELECT * FROM users WHERE email = '" <> params["email"] <> "' OR 1=1 --")

    findings = Patterns.detect(content, %{"path" => "user_query.js", "kind" => "code"}, rules)

    assert Enum.any?(findings, &(&1.rule_id == "security.sql_injection"))
  end

  test "detects unsafe HTML and script injection patterns", %{rules: rules} do
    content = ~s(document.body.innerHTML = userSuppliedMarkup)

    findings = Patterns.detect(content, %{"path" => "app.js", "kind" => "code"}, rules)

    assert Enum.any?(findings, &(&1.rule_id == "security.xss_unsafe_html"))
  end

  test "does not flag benign content", %{rules: rules} do
    content = ~s(const title = "Quarterly marketing report";)

    findings = Patterns.detect(content, %{"path" => "report.js", "kind" => "code"}, rules)

    assert findings == []
  end

  test "does not flag interpolated runtime credential values", %{rules: rules} do
    content = ~S|api_key = "#{fetch_test_fixture()}"|

    findings = Patterns.detect(content, %{"path" => "test/api_test.exs", "kind" => "code"}, rules)

    refute Enum.any?(findings, &(&1.rule_id == "secret.hardcoded_credential"))
  end

  # Built from parts, so the fixtures don't look like credentials in source.
  @fake String.duplicate("hunter2", 2)
  @tag_open Enum.join(["<", "script"])

  defp flagged?(content, rules, rule_id, input \\ %{"kind" => "shell"}) do
    content |> Patterns.detect(input, rules) |> Enum.any?(&(&1.rule_id == rule_id))
  end

  defp assign(name, value), do: "export " <> name <> "=" <> value

  test "shell values read at run time are not hardcoded credentials", %{rules: rules} do
    for value <- [
          ~S|"$(cat /run/secrets/session)"|,
          ~S|"$(< ~/.config/session)"|,
          ~S|"$(printenv CI_VALUE)"|,
          ~S|"$(openssl rand -hex 32)"|,
          ~S|"$SESSION_VALUE"|,
          ~S|"${CI_VALUE}"|,
          ~S|"${session_value}"|
        ] do
      content = assign("ADMIN_PASSWORD", value)
      refute flagged?(content, rules, "secret.hardcoded_credential"), content

      refute flagged?(content, rules, "secret.hardcoded_credential", %{
               "kind" => "code",
               "path" => "deploy.sh"
             })
    end
  end

  test "literal values in shell are still hardcoded credentials", %{rules: rules} do
    for value <- [
          ~s|"#{@fake}"|,
          ~S|'$SESSION_VALUE'|,
          ~s|"$(echo #{@fake})"|,
          ~s|"$(cat x; echo #{@fake})"|,
          ~s|"$(cat <<< #{@fake})"|,
          ~s|"$(base64 -d #{@fake})"|,
          ~s|"$(some-tool --value #{@fake})"|,
          ~s|"${X:-#{@fake}}"|,
          ~s|"$(cat x)#{@fake}"|,
          ~s|"$lower-#{@fake}"|
        ] do
      content = assign("ADMIN_PASSWORD", value)
      assert flagged?(content, rules, "secret.hardcoded_credential"), content
    end
  end

  test "shell expansion is not exempt in other languages", %{rules: rules} do
    content = assign("ADMIN_PASSWORD", ~S|"$SESSION_VALUE"|)
    input = %{"kind" => "code", "path" => "settings.py"}
    assert flagged?(content, rules, "secret.hardcoded_credential", input)
  end

  test "a runtime value does not hide a literal after it", %{rules: rules} do
    shell = assign("A_TOKEN", ~S|"$CI_VALUE"|) <> "; " <> assign("B_TOKEN", ~s|"#{@fake}"|)
    assert flagged?(shell, rules, "secret.hardcoded_credential")

    elixir = assign("a_token", ~S|"#{fetch()}"|) <> "; " <> assign("b_token", ~s|"#{@fake}"|)
    assert flagged?(elixir, rules, "secret.hardcoded_credential", %{"kind" => "code"})
  end

  test "regexes that look for script tags are not unsafe HTML", %{rules: rules} do
    for rest <- [".*?</script>", "[^>]*>", "\\b", "\\s+src="] do
      content = "grep -E '" <> @tag_open <> rest <> "' page.html"
      refute flagged?(content, rules, "security.xss_unsafe_html"), content
    end
  end

  test "script tags are still unsafe HTML", %{rules: rules} do
    for rest <- [">run()", " src=//x.test>", "/src=x>", "\\nsrc=x>", "\nsrc=x>", "'", ""] do
      assert flagged?(@tag_open <> rest, rules, "security.xss_unsafe_html"), rest
    end

    both = "strip('" <> @tag_open <> ".*?>'); add('" <> @tag_open <> ">run()')"
    assert flagged?(both, rules, "security.xss_unsafe_html")
  end

  describe "rules that look for a shape" do
    test "leave ordinary content alone", %{rules: rules} do
      for content <- [
            "SELECT id FROM items WHERE state <> ? AND n < i+1",
            "grep -E 'SELECT id FROM \\w+' notes.txt",
            ~s(subprocess.run("git ls-files src", shell=True\)),
            "wrongPassword: 'That password did not open the file.'",
            "wrongPassword: 'Этот пароль не открыл файл.'"
          ] do
        assert Patterns.detect(content, %{"kind" => "shell"}, rules) == [], content
      end
    end

    test "still catch the real thing", %{rules: rules} do
      for {rule_id, content} <- [
            {"security.sql_injection", ~s("SELECT * FROM users WHERE id=" + id)},
            {"security.sql_injection", ~s("SELECT * FROM " + table)},
            {"security.sql_injection", "~s(SELECT * FROM users WHERE id = ) <> id"},
            {"security.sql_injection", ~s(`SELECT * FROM users WHERE id=${id}`)},
            {"security.code_execution", ~s(subprocess.run(command, shell=True\))},
            {"security.code_execution", ~s(subprocess.run("ls " + path, shell=True\))},
            {"security.code_execution",
             ~S|subprocess.run("printf \", %s\" " + user_input, shell=True)|},
            {"security.code_execution", ~s(subprocess.run(f"ls {path}", shell=True\))},
            {"secret.hardcoded_credential", "password: 'correct horse battery staple'"},
            {"secret.hardcoded_credential", "password: 'hunter2hunter2.'"}
          ] do
        findings = Patterns.detect(content, %{"kind" => "code"}, rules)
        assert Enum.any?(findings, &(&1.rule_id == rule_id)), content
      end
    end
  end
end
