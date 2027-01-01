defmodule ControlKeelWeb.APIHelpers do
  @moduledoc """
  Shared helpers for `/api/v1` controllers: workspace-scoped authorization
  (bootstrap vs service-account), integer param parsing, workspace resolution,
  and changeset error rendering.

  Extracted from `ApiController` so per-resource controllers (FindingController,
  …) share one authorization surface instead of duplicating privates.
  Controllers `import ControlKeel.Web.APIHelpers` — call sites stay unchanged.
  """

  alias ControlKeel.Mission
  alias ControlKeel.Platform
  alias ControlKeel.Runtime.Mode

  @doc false
  def authorize_session_access(conn, session_id, scope) do
    with {:ok, parsed_id} <- parse_path_id(session_id),
         %{} = session <- Mission.get_session(parsed_id) do
      authorize_record(conn, session.workspace_id, scope)
    else
      {:error, :invalid_integer} -> {:error, :not_found}
      nil -> {:error, :not_found}
    end
  end

  @doc false
  def authorize_finding_access(conn, finding, scope) do
    with %{} = session <- Mission.get_session(finding.session_id) do
      authorize_record(conn, session.workspace_id, scope)
    else
      nil -> {:error, :not_found}
    end
  end

  @doc false
  def authorize_task_access(conn, task_id, scope) do
    with {:ok, parsed_id} <- parse_path_id(task_id),
         %{} = task <- Mission.get_task(parsed_id),
         %{} = session <- Mission.get_session(task.session_id) do
      authorize_record(conn, session.workspace_id, scope)
    else
      {:error, :invalid_integer} -> {:error, :not_found}
      nil -> {:error, :not_found}
    end
  end

  @doc """
  Checks access to a stored record. One in another workspace answers
  `:not_found`, so the reply does not reveal that it exists.
  """
  def authorize_record(conn, workspace_id, scope) do
    case conn.assigns[:api_auth] do
      %{type: :service_account, service_account: %{workspace_id: own}} when own != workspace_id ->
        {:error, :not_found}

      _ ->
        authorize_workspace_for_conn(conn, workspace_id, scope)
    end
  end

  @doc false
  def authorize_workspace_access(conn, workspace_id, scope) do
    with {:ok, parsed_id} <- parse_path_id(workspace_id) do
      authorize_workspace_for_conn(conn, parsed_id, scope)
    else
      {:error, :invalid_integer} -> {:error, :not_found}
    end
  end

  @doc false
  def authorize_workspace_for_conn(conn, workspace_id, scope) do
    case conn.assigns[:api_auth] do
      %{type: type} when type in [:bootstrap, :local] ->
        if Mode.current() == :local, do: :ok, else: {:error, :forbidden}

      %{type: :service_account, service_account: service_account} ->
        if service_account.workspace_id == workspace_id and
             Platform.service_account_has_scope?(service_account, scope) do
          :ok
        else
          {:error, :forbidden}
        end

      # No credential was ever established (ApiAuth did not run, or a future
      # branch forgets to assign). Fail closed rather than authorize.
      _ ->
        {:error, :forbidden}
    end
  end

  @doc """
  Checks `scope` for an endpoint that lists the caller's own workspace, or the
  whole local database for a local caller. `nil` means the endpoint checks access
  itself.
  """
  def authorize_own_workspace(_conn, nil), do: :ok

  def authorize_own_workspace(conn, scope),
    do: authorize_workspace_for_conn(conn, current_workspace_id(conn), scope)

  @doc """
  Refuses service accounts: they are what agents hold, and an agent must not
  approve its own plan or clear its own findings.
  """
  def authorize_human_decision(conn) do
    case conn.assigns[:api_auth] do
      %{type: :service_account} -> {:error, :forbidden}
      _ -> :ok
    end
  end

  @doc """
  Resolves the `project_root` an API caller may operate on.

  Authenticated callers (bootstrap token or service account) may pass any
  root, preserving CLI/automation workflows.

  Unauthenticated callers (local no-token default) are pinned to the
  server's governed root: an absent param resolves to it, and a supplied
  root that resolves elsewhere is rejected with
  `{:error, :project_root_not_authorized}`. This keeps the skills/config
  endpoints from becoming arbitrary-filesystem read/write primitives.
  """
  def authorized_project_root(conn, params) do
    supplied = Map.get(params, "project_root")

    case {Mode.current(), conn.assigns[:api_auth]} do
      {:local, %{type: auth_type}} when auth_type in [:bootstrap, :service_account] ->
        {:ok, supplied || File.cwd!()}

      _ ->
        governed_root = ControlKeel.Project.Root.resolve(File.cwd!())

        case supplied do
          nil ->
            {:ok, governed_root}

          root when is_binary(root) and root != "" ->
            if ControlKeel.Project.Root.resolve(root) == governed_root do
              {:ok, governed_root}
            else
              {:error, :project_root_not_authorized}
            end

          _ ->
            {:error, :project_root_not_authorized}
        end
    end
  end

  @doc false
  def current_workspace_id(conn) do
    case conn.assigns[:api_auth] do
      %{type: :service_account, service_account: %{workspace_id: ws_id}} when is_integer(ws_id) ->
        ws_id

      _ ->
        nil
    end
  end

  @doc false
  def parse_integer_param(value) when is_integer(value), do: {:ok, value}

  def parse_integer_param(value) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} -> {:ok, parsed}
      _ -> {:error, :invalid_integer}
    end
  end

  def parse_integer_param(_), do: {:error, :invalid_integer}

  @doc false
  def parse_path_id(value) do
    case parse_integer_param(value) do
      {:ok, id} when id > 0 and id <= 9_223_372_036_854_775_807 -> {:ok, id}
      _ -> {:error, :invalid_integer}
    end
  end

  @doc false
  def finding_summary(finding) do
    summary = %{
      id: Map.get(finding, :id),
      rule_id: finding.rule_id,
      category: finding.category,
      severity: finding.severity,
      status: Map.get(finding, :status, "open"),
      plain_message: finding.plain_message,
      auto_fix_available: Map.get(finding, :auto_fix_available, false)
    }

    if ControlKeel.Governance.SecurityWorkflow.vulnerability_case?(finding) do
      Map.put(
        summary,
        :security_lifecycle,
        ControlKeel.Governance.SecurityWorkflow.vulnerability_case_summary(finding)
      )
    else
      summary
    end
  end

  @doc false
  def changeset_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Enum.reduce(opts, msg, fn {key, value}, acc ->
        String.replace(acc, "%{#{key}}", to_string(value))
      end)
    end)
  end
end
