defmodule ControlKeel.Scanner.PatternsTest do
  use ExUnit.Case, async: true

  alias ControlKeel.Policy.PackLoader
  alias ControlKeel.Scanner.Patterns

  setup do
    {:ok, rules: PackLoader.load!("baseline")}
  end

  describe "language-specific rules" do
    @go "quality.go_ignored_error"
    @python "quality.python_unpinned_dependency"

    test "the Go rule reads only Go files", %{rules: rules} do
      content = "status, body, _ = call(url)"

      for input <- [
            %{"kind" => "shell"},
            %{"kind" => "code"},
            %{"kind" => "code", "path" => "client.py"}
          ] do
        refute Enum.any?(Patterns.detect(content, input, rules), &(&1.rule_id == @go))
      end

      go = Patterns.detect("value, _ := load(path)", %{"path" => "cmd/main.go"}, rules)
      assert Enum.any?(go, &(&1.rule_id == @go))
    end

    test "the Python dependency rule reads only requirements files", %{rules: rules} do
      for {content, input} <- [
            {"cat > notes.txt", %{"kind" => "shell"}},
            {"cat >> ~/notes.md <<'E'\nhello\nE", %{"kind" => "shell"}},
            {"ls", %{"kind" => "shell"}},
            {"hello", %{"kind" => "text", "path" => "notes.txt"}}
          ] do
        refute Enum.any?(Patterns.detect(content, input, rules), &(&1.rule_id == @python)),
               content
      end
    end

    test "unpinned requirements are found on any line", %{rules: rules} do
      for path <- [
            "requirements.txt",
            "app/requirements-dev.txt",
            "requirements/base.in",
            "C:\\repo\\requirements.txt",
            "requirements\\base.in"
          ],
          line <- ["requests>=2.0", "requests", "requests[socks] > 2", "requests  # http"] do
        findings = Patterns.detect("flask==3.0.0\n#{line}\n", %{"path" => path}, rules)
        assert Enum.any?(findings, &(&1.rule_id == @python)), "#{path}: #{line}"
      end

      pinned = "# web\nflask==3.0.0\nrequests~=2.31\n\n-r base.txt\n"
      findings = Patterns.detect(pinned, %{"path" => "requirements.txt"}, rules)
      refute Enum.any?(findings, &(&1.rule_id == @python))
    end
  end

  test "nested SQL functions and quoted keyword text are read by their structure", %{rules: rules} do
    for sql <- ["COALESCE(NULLIF(score, 0), 1)", "COALESCE(ABS(score), 0)"] do
      content = "~s(SELECT #{sql} FROM items WHERE id = ) <> id"
      assert flagged?(content, rules, "security.sql_injection", %{"path" => "a.ex"}), content
    end

    for content <- [
          ~S"~s|SELECT a \| b FROM items WHERE id = | <> id",
          ~S"~s(SELECT a \) b FROM items WHERE id = ) <> id",
          ~S"~s(SELECT COALESCE(score, 0\) FROM items WHERE id = ) <> id"
        ] do
      assert flagged?(content, rules, "security.sql_injection", %{"path" => "a.ex"}), content
    end

    for note <- [", executable=python", "foo, executable=user_input"] do
      content = ~s|subprocess.run("ls", shell=True, env={"note": "#{note}"})|
      refute flagged?(content, rules, "security.code_execution", %{"path" => "a.py"}), content
    end
  end

  test "a method named exec is not code execution, but the function is", %{rules: rules} do
    for {content, flagged} <- [
          {"$db->exec($sql);", false},
          {"db.exec(sql)", false},
          {"exec($command);", true},
          {"$x = exec($command);", true}
        ] do
      assert flagged?(content, rules, "security.code_execution", %{"path" => "a.php"}) == flagged,
             content
    end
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

  test "placeholders in examples are not hardcoded credentials", %{rules: rules} do
    for value <- [~S|"<client-secret>"|, ~S|'<your password>'|, ~S|"ck_live_..."|, ~S|"......"|] do
      content = assign("ADMIN_PASSWORD", value)
      refute flagged?(content, rules, "secret.hardcoded_credential"), content
    end

    for value <- [~s|"<#{@fake}>"|, ~s|"#{@fake}..."|, ~s|"<name>#{@fake}"|] do
      content = assign("ADMIN_PASSWORD", value)
      assert flagged?(content, rules, "secret.hardcoded_credential"), content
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
            "label = ~s{status: } <> name # SELECT id FROM items",
            "~s|SELECT id FROM items WHERE COALESCE(score, 0) <> 1|",
            "~s(SELECT id FROM items WHERE COALESCE(score, 0) <> 1)",
            "grep -E 'SELECT id FROM \\w+' notes.txt",
            ~s(subprocess.run("git ls-files src", shell=True\)),
            ~s|subprocess.run("ls", shell=True, executable = "/bin/sh")|,
            ~s|subprocess.run("ls", shell=True, executable=None)|,
            ~s|subprocess.run("ls", shell=True, env={"note": "executable=python"})|,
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
            {"security.sql_injection", "%Q{SELECT * FROM users WHERE id = } + params[:id]"},
            {"security.sql_injection", "~s(SELECT * FROM users WHERE id = ) <> id"},
            {"security.sql_injection", ~s(`SELECT * FROM users WHERE id=${id}`)},
            {"security.code_execution", ~s(subprocess.run(command, shell=True\))},
            {"security.code_execution", ~s(subprocess.run("ls " + path, shell=True\))},
            {"security.code_execution",
             ~S|subprocess.run("printf \", %s\" " + user_input, shell=True)|},
            {"security.code_execution",
             ~s|subprocess.run("ls", shell=True, executable=user_input)|},
            {"security.code_execution",
             ~s|subprocess.run("ls", shell=True, env=dict(a=1), executable=user_input)|},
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
