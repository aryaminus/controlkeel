defmodule ControlKeel.Governance.PreCommitHook do
  @moduledoc false

  alias ControlKeel.Scanner

  def install(project_root, opts \\ []) do
    hook_type = Keyword.get(opts, :type, :git_pre_commit)
    enforce = Keyword.get(opts, :enforce, false)

    case hook_type do
      :git_pre_commit ->
        install_git_hook(project_root, enforce)

      :mix_task ->
        {:ok, :mix_task_available}

      :github_action ->
        {:ok, :github_action_available}
    end
  end

  def check(project_root, opts \\ []) do
    domain_pack = Keyword.get(opts, :domain_pack)
    enforce = Keyword.get(opts, :enforce, false)

    with {:ok, [_ | _] = staged_files} <- get_staged_files(project_root),
         {:ok, findings} <- scan_staged(project_root, staged_files, domain_pack) do
      decision =
        if enforce and Enum.any?(findings, fn f -> f.decision == "block" end) do
          "block"
        else
          if length(findings) > 0, do: "warn", else: "allow"
        end

      {:ok,
       %{
         decision: decision,
         summary: "#{length(findings)} finding(s) in #{length(staged_files)} staged file(s)",
         findings: findings,
         staged_files: staged_files,
         enforce: enforce
       }}
    else
      {:ok, []} ->
        {:ok, %{decision: "allow", summary: "No staged files to check.", findings: []}}

      {:error, _reason} = error ->
        error
    end
  end

  def uninstall(project_root) do
    hook_path = Path.join([project_root, ".git", "hooks", "pre-commit"])

    case File.read(hook_path) do
      {:ok, content} ->
        if String.contains?(content, "controlkeel") do
          File.rm(hook_path)
          {:ok, :uninstalled}
        else
          {:ok, :not_controlkeel_hook}
        end

      {:error, _} ->
        {:ok, :no_hook_found}
    end
  end

  defp install_git_hook(project_root, enforce) do
    hooks_dir = Path.join([project_root, ".git", "hooks"])

    unless File.dir?(hooks_dir) do
      File.mkdir_p!(hooks_dir)
    end

    hook_path = Path.join(hooks_dir, "pre-commit")
    enforce_flag = if enforce, do: "--enforce", else: ""

    hook_content = """
    #!/bin/sh
    # ControlKeel pre-commit hook
    # Scans staged files for policy violations before allowing the commit
    controlkeel precommit-check #{enforce_flag}
    exit $?
    """

    case File.read(hook_path) do
      {:ok, existing} when byte_size(existing) > 0 ->
        if String.contains?(existing, "controlkeel") do
          File.write!(hook_path, hook_content)
          {:ok, :updated}
        else
          {:error, :hook_exists}
        end

      _ ->
        File.write!(hook_path, hook_content)
        :ok = File.chmod(hook_path, 0o755)
        {:ok, :installed}
    end
  end

  defp get_staged_files(project_root) do
    args = ["diff", "--cached", "--name-only", "-z", "--diff-filter=ACMRT"]

    case System.cmd("git", args, cd: project_root, stderr_to_stdout: true) do
      {output, 0} -> {:ok, String.split(output, "\0", trim: true)}
      {output, _status} -> {:error, "Could not list the staged files: #{String.trim(output)}"}
    end
  end

  defp scan_staged(project_root, staged_files, domain_pack) do
    Enum.reduce_while(staged_files, {:ok, []}, fn file_path, {:ok, findings} ->
      with {:ok, content} <- staged_content(project_root, file_path),
           {:ok, found} <- scan_file(file_path, content, domain_pack) do
        {:cont, {:ok, findings ++ found}}
      else
        {:error, reason} -> {:halt, {:error, "Could not check #{file_path}: #{reason}"}}
      end
    end)
  end

  # The commit holds the staged version, which can differ from the file on disk.
  defp staged_content(project_root, file_path) do
    case System.cmd("git", ["ls-files", "--stage", "-z", "--", ":(top,literal)" <> file_path],
           cd: project_root
         ) do
      # A submodule is only a commit ID.
      {"160000 " <> _, 0} ->
        {:ok, ""}

      {entry, 0} when entry != "" ->
        read_blob(project_root, entry |> String.split(" ") |> Enum.at(1))

      _ ->
        {:error, "it is not in the git index"}
    end
  end

  defp read_blob(project_root, id) do
    case System.cmd("git", ["cat-file", "blob", id], cd: project_root) do
      {content, 0} -> {:ok, content}
      _ -> {:error, "git could not read it"}
    end
  end

  defp scan_file(file_path, content, domain_pack) do
    input = %{
      content: content,
      path: file_path,
      session_id: nil,
      project_root: nil,
      domain_pack: domain_pack
    }

    case Scanner.FastPath.scan(input) do
      %{findings: findings} -> {:ok, findings}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end
end
