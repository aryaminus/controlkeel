defmodule ControlKeel.Ops.DeploymentAdvisorTest do
  use ExUnit.Case, async: true

  alias ControlKeel.Ops.DeploymentAdvisor, as: Advisor

  setup do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "controlkeel-advisor-#{System.unique_integer([:positive])}"
      )

    File.rm_rf!(tmp_dir)
    File.mkdir_p!(tmp_dir)

    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    {:ok, tmp_dir: tmp_dir}
  end

  test "analyzes a Phoenix project", %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "mix.exs"), """
    defmodule MyApp.MixProject do
      use Mix.Project
      defp deps, do: [{:phoenix, "~> 1.7"}]
    end
    """)

    File.mkdir_p!(Path.join(tmp_dir, "config"))
    File.write!(Path.join(tmp_dir, "config/config.exs"), "use Mix.Config")

    assert {:ok, result} = Advisor.analyze(tmp_dir)
    assert result.stack == :phoenix
    assert length(result.platforms) > 0
    assert result.monthly_cost_range.low == 0
    assert result.monthly_cost_range.high == 50
    assert length(result.generators) == 4

    [dockerfile, compose, ci, env] = result.generators
    assert dockerfile.filename == "Dockerfile"
    assert compose.filename == "docker-compose.yml"
    assert ci.filename == ".github/workflows/ci.yml"
    assert env.filename == ".env.example"

    assert dockerfile.content =~ "debian:bookworm-slim"
    assert dockerfile.content =~ "kerl build"
    assert dockerfile.content =~ "/app/_build/prod/rel/"
    refute dockerfile.content =~ "_release.tar.gz"
    assert compose.content =~ "postgres"
    assert ci.content =~ "setup-beam"
    assert ci.content =~ "mix format --check-formatted"
    refute ci.content =~ "scripts/verify_ci_workflow.sh"
    refute ci.content =~ "postinstall.js"
    assert env.content =~ "SECRET_KEY_BASE"
  end

  test "generates SQLite-aware Phoenix templates", %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "mix.exs"), """
    defmodule ControlKeel.MixProject do
      use Mix.Project
      def project, do: [app: :controlkeel, deps: deps()]
      defp deps, do: [{:phoenix, "~> 1.8"}, {:ecto_sqlite3, ">= 0.0.0"}]
    end
    """)

    File.mkdir_p!(Path.join(tmp_dir, "config"))
    File.write!(Path.join(tmp_dir, "config/config.exs"), "import Config")

    assert {:ok, result} = Advisor.analyze(tmp_dir)
    [dockerfile, compose, _ci, env] = result.generators

    assert dockerfile.content =~ "/app/_build/prod/rel/controlkeel"
    assert dockerfile.content =~ ~s(CMD ["/app/bin/controlkeel", "start"])
    assert compose.content =~ "DATABASE_PATH"
    refute compose.content =~ "postgres:16-alpine"
    assert env.content =~ "DATABASE_PATH=./controlkeel_dev.db"
    refute env.content =~ "POSTGRES_DB"
  end

  test "analyzes a generic React project", %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "package.json"), ~s({"dependencies": {"react": "^18"}}))

    assert {:ok, result} = Advisor.analyze(tmp_dir)
    assert result.stack == :react
    assert result.monthly_cost_range.high == 20

    [dockerfile, compose | _] = result.generators
    assert dockerfile.content =~ "node:20"
    assert dockerfile.content =~ "nginx:alpine"
    assert dockerfile.content =~ "/app/dist"
    refute dockerfile.content =~ ".next/standalone"
    assert compose.content =~ ~s("80:80")
    refute compose.content =~ "NEXT_PUBLIC_API_URL"
  end

  test "generates Next.js-specific React Dockerfile", %{tmp_dir: tmp_dir} do
    File.write!(
      Path.join(tmp_dir, "package.json"),
      ~s({"dependencies": {"react": "^18", "next": "^15"}})
    )

    assert {:ok, result} = Advisor.analyze(tmp_dir)
    [dockerfile, compose | _] = result.generators

    assert dockerfile.content =~ ".next/standalone"
    assert dockerfile.content =~ ~s(CMD ["node", "server.js"])
    assert compose.content =~ ~s("3000:3000")
    assert compose.content =~ "NEXT_PUBLIC_API_URL"
  end

  test "analyzes a Rails project", %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "Gemfile"), """
    source 'https://rubygems.org'
    gem 'rails', '~> 7.0'
    """)

    assert {:ok, result} = Advisor.analyze(tmp_dir)
    assert result.stack == :rails
    assert result.monthly_cost_range.low == 7
  end

  test "analyzes a Node project", %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "package.json"), ~s({"dependencies": {"express": "^4"}}))

    assert {:ok, result} = Advisor.analyze(tmp_dir)
    assert result.stack == :node

    [dockerfile | _] = result.generators
    assert dockerfile.content =~ "RUN npm ci"
    assert dockerfile.content =~ "RUN npm run build"
    assert dockerfile.content =~ "RUN npm prune --omit=dev"
    refute dockerfile.content =~ "npm ci --only=production"
  end

  test "analyzes a Python project", %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "requirements.txt"), "Flask==3.0.0\nWerkzeug==3.0.0")

    assert {:ok, result} = Advisor.analyze(tmp_dir)
    assert result.stack == :python

    [dockerfile | _] = result.generators
    assert dockerfile.content =~ "pip install --no-cache-dir -r requirements.txt gunicorn==23.0.0"
    assert dockerfile.content =~ ~s(CMD ["gunicorn")
    assert dockerfile.content =~ "COPY --from=build /usr/local/bin /usr/local/bin"
  end

  test "falls back to static for unknown projects", %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "index.html"), "<html></html>")

    assert {:ok, result} = Advisor.analyze(tmp_dir)
    assert result.stack == :static
    assert result.monthly_cost_range.high == 0
  end

  test "generate_files writes files to disk", %{tmp_dir: tmp_dir} do
    generators = [
      %{name: "Test", filename: "test_output.txt", content: "hello world"}
    ]

    assert {:ok, results} = Advisor.generate_files(tmp_dir, generators)
    [{:ok, "Test", path, _content, :written}] = results
    assert File.read!(path) == "hello world"
  end

  test "generate_files in dry_run mode skips writing", %{tmp_dir: tmp_dir} do
    generators = [
      %{name: "Test", filename: "dry_run_test.txt", content: "should not appear"}
    ]

    assert {:ok, results} = Advisor.generate_files(tmp_dir, generators, dry_run: true)
    [{:ok, "Test", _path, _content, :skipped}] = results
    refute File.exists?(Path.join(tmp_dir, "dry_run_test.txt"))
  end

  test "generate_files does not overwrite existing files by default", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, ".github/workflows/ci.yml")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "existing-content")

    generators = [
      %{name: "CI Pipeline", filename: ".github/workflows/ci.yml", content: "new-content"}
    ]

    assert {:ok, results} = Advisor.generate_files(tmp_dir, generators)
    [{:ok, "CI Pipeline", ^path, "new-content", :skipped}] = results
    assert File.read!(path) == "existing-content"
  end

  test "generate_files reports per-file failures without raising", %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, ".github"), "not a directory")

    generators = [
      %{name: "Env Template", filename: ".env.example", content: "SECRET_KEY_BASE=dev"},
      %{name: "CI Pipeline", filename: ".github/workflows/ci.yml", content: "ci"}
    ]

    ci_path = Path.join(tmp_dir, ".github/workflows/ci.yml")

    assert {:ok,
            [
              {:ok, "Env Template", env_path, _content, :written},
              {:error, "CI Pipeline", ^ci_path, reason}
            ]} =
             Advisor.generate_files(tmp_dir, generators)

    assert is_atom(reason)
    assert File.exists?(env_path)
    refute File.exists?(ci_path)
  end

  test "generate_files overwrites existing files when overwrite is set", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "test_overwrite.txt")
    File.write!(path, "old")

    generators = [%{name: "Test", filename: "test_overwrite.txt", content: "new"}]

    assert {:ok, [{:ok, "Test", ^path, "new", :written}]} =
             Advisor.generate_files(tmp_dir, generators, overwrite: true)

    assert File.read!(path) == "new"
  end

  test "dns_ssl_guide returns DNS and SSL information" do
    guide = Advisor.dns_ssl_guide(:phoenix)

    assert is_list(guide.dns_setup)
    assert is_list(guide.ssl_setup)
    assert length(guide.domain_registrars) > 0
    assert is_map(guide.free_ssl)
  end

  test "db_migration_guide returns migration steps" do
    guide = Advisor.db_migration_guide(:phoenix)

    assert guide.stack == :phoenix
    assert is_list(guide.steps)
    assert guide.steps |> Enum.any?(&String.contains?(&1, "ecto"))
    assert is_binary(guide.rollback)
    assert is_binary(guide.backup_before)
  end

  test "scaling_guide returns scaling recommendations" do
    guide = Advisor.scaling_guide(:phoenix)

    assert guide.stack == :phoenix
    assert is_map(guide.vertical_scaling)
    assert length(guide.vertical_scaling.tiers) == 3
    assert is_binary(guide.horizontal_scaling)
    assert is_binary(guide.database_scaling)
    assert length(guide.caching) > 0
    assert length(guide.monitoring) > 0
    assert length(guide.concurrent_users_guide) > 0
  end

  test "Phoenix platforms prioritize Fly.io", %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "mix.exs"), """
    defmodule MyApp.MixProject do
      use Mix.Project
      defp deps, do: [{:phoenix, "~> 1.7"}]
    end
    """)

    {:ok, result} = Advisor.analyze(tmp_dir)
    [first | _] = result.platforms
    assert first.id == :fly_io
  end
end
