defmodule ControlKeel.Platform do
  @moduledoc false

  import Ecto.Query, warn: false

  alias Ecto.Multi
  alias ControlKeel.{AuditExports, Budget, Mission, Repo}
  alias ControlKeel.Authz.Scopes
  alias ControlKeel.Mission.Decomposition
  alias ControlKeel.Mission.{ProofBundle, Session, SessionTranscript, Task}

  alias ControlKeel.Platform.{
    Export,
    IntegrationDelivery,
    IntegrationWebhook,
    NhiAuditEvent,
    PolicySet,
    RevokedAccessToken,
    ServiceAccount,
    TaskCheckResult,
    TaskEdge,
    TaskGraph,
    TaskRun,
    WorkspacePolicySet,
    OutboundGuard
  }

  alias ControlKeel.Policy.Rule
  alias ControlKeel.Utils

  @webhook_events [
    "task.ready",
    "task.started",
    "task.waiting_callback",
    "task.completed",
    "task.failed",
    "task.verified",
    "finding.created",
    "finding.approved",
    "finding.rejected",
    "proof.generated",
    "audit.exported"
  ]
  @retry_backoff_ms [0, 100, 250]
  # `response_body` is varchar(255) on Postgres.
  @stored_reply_length 255

  def webhook_events, do: @webhook_events

  def list_service_accounts(workspace_id) do
    ServiceAccount
    |> where([account], account.workspace_id == ^workspace_id)
    |> order_by([account], asc: account.name, asc: account.id)
    |> Repo.all()
  end

  def list_all_service_accounts do
    ServiceAccount
    |> order_by([account], asc: account.workspace_id, asc: account.id)
    |> Repo.all()
  end

  def get_service_account(id), do: Repo.get(ServiceAccount, id)

  @doc """
  Fetches a service account only when it belongs to `workspace_id`.

  Credential mutations take client-supplied ids on both the admin UI and the
  JSON API, so the lookup itself must be workspace-scoped — an
  authorize-after-fetch step is easy to forget on a new surface, and the
  LiveView revoke/rotate handlers shipped without one. Returns `nil` for a
  missing or foreign id without distinguishing the two.
  """
  @spec get_service_account_for_workspace(integer(), integer()) ::
          ServiceAccount.t() | nil
  def get_service_account_for_workspace(id, workspace_id)
      when is_integer(id) and is_integer(workspace_id) do
    case Repo.get(ServiceAccount, id) do
      %ServiceAccount{workspace_id: ^workspace_id} = account -> account
      _other -> nil
    end
  end

  @doc """
  Provisions a service account and returns its plaintext token exactly once.

  Callers may bound the credential lifetime with either key:

    * `"expires_in_days"` — positive integer (or numeric string); the account
      expires that many days from now
    * `"expires_at"` — absolute `:utc_datetime` or ISO8601 string

  `"expires_in_days"` wins when both are supplied. Omitting both uses the
  configured default lifetime, or else the configured maximum. With neither
  configured, `expires_at` is `nil` and the credential never expires.

  Options:

    * `:created_by_user_id` — id of the authenticated user minting the
      credential, recorded as trusted ownership. Always overrides any
      `created_by_user_id` present in `attrs`. Omitted (nil) for
      system/CLI-minted accounts, which user erasure must not revoke.
    * `:granted_by` — the service account making the request, if any. It can only
      hand out scopes it holds, and nothing that outlives it; otherwise
      `{:error, :forbidden}` is returned. Without an expiry, its own is used.

  Returns `{:error, %Ecto.Changeset{}}` when either key is malformed, when
  an explicit expiry is not in the future, so a credential can never be
  created already dead, or when it is past the configured maximum.
  """
  def create_service_account(workspace_id, attrs, opts \\ []) do
    token = generate_token()
    {expiry_opts, attrs} = pop_expiry_opts(attrs)
    # Trusted ownership: always overwritten here from the authenticated caller
    # (via opts), never taken from client attrs. `nil` means system/CLI-minted.
    created_by = Keyword.get(opts, :created_by_user_id)

    attrs =
      attrs
      |> Utils.stringify_keys_deep_list()
      # A client-supplied date here would hide a dormant account.
      |> Map.drop(["last_used_at", "rotated_at"])
      |> Map.put("workspace_id", workspace_id)
      |> Map.put("token_hash", token_hash(token))
      |> Map.put_new("status", "active")
      |> Map.put_new("metadata", %{})
      |> Map.put("created_by_user_id", created_by)

    with {:ok, expires_at} <- parse_expiry(expiry_opts),
         :ok <- ensure_future_expiry(expires_at),
         :ok <- ensure_within_max_lifetime(expires_at),
         expires_at =
           expires_at ||
             earliest(default_expiry(), opts[:granted_by] && opts[:granted_by].expires_at),
         changeset =
           ServiceAccount.changeset(%ServiceAccount{}, Map.put(attrs, "expires_at", expires_at)),
         :ok <- ensure_grantable(opts[:granted_by], Ecto.Changeset.apply_changes(changeset)),
         {:ok, account} <- Repo.insert(changeset) do
      {:ok, %{service_account: account, token: token}}
    end
  end

  # A service account must not obtain scopes it lacks, or a longer life, by minting
  # or rotating another account. People and local callers pass no `granted_by`.
  defp ensure_grantable(nil, _account), do: :ok

  # A replaced token must not turn its last minutes into a fresh credential.
  defp ensure_grantable(%ServiceAccount{superseded_token: true}, _account),
    do: {:error, :forbidden}

  defp ensure_grantable(%ServiceAccount{} = granter, account) do
    if Scopes.covers?(ServiceAccount.scope_list(granter), ServiceAccount.scope_list(account)) and
         not outlives?(account.expires_at, granter.expires_at),
       do: :ok,
       else: {:error, :forbidden}
  end

  defp outlives?(_expires_at, nil), do: false
  defp outlives?(nil, _limit), do: true
  defp outlives?(expires_at, limit), do: DateTime.after?(expires_at, limit)

  @no_previous_token %{previous_token_hash: nil, previous_token_expires_at: nil}

  def revoke_service_account(id) when is_integer(id) do
    case Repo.get(ServiceAccount, id) do
      nil ->
        {:error, :not_found}

      account ->
        account
        |> ServiceAccount.changeset(%{status: "revoked"})
        |> Ecto.Changeset.change(@no_previous_token)
        |> Repo.update()
    end
  end

  @doc """
  Issues a fresh token for `id` and stamps `rotated_at`.

  Rotation replaces the secret, it does not renew the credential. Without
  expiry options the existing `expires_at` is kept, so rotation can never
  silently extend a lifetime. It is only ever shortened: an account without an
  expiry gets the configured default, and none outlasts the configured maximum.
  Pass `:expires_in_days` or `:expires_at` to deliberately re-arm one.

  With `rotation_overlap_minutes` configured, the replaced token keeps working for
  that long. Only the latest replaced token does, so rotating twice ends it.

  An already-expired account is not rotated unless a fresh expiry is supplied,
  which would otherwise hand back a token that fails on first use. A revoked
  account is never rotated, because that would bring it back.

  `:granted_by` works as in `create_service_account/3`.
  """
  def rotate_service_account(id, opts \\ []) when is_integer(id) do
    case Repo.get(ServiceAccount, id) do
      nil ->
        {:error, :not_found}

      %ServiceAccount{status: "revoked"} ->
        {:error, :revoked}

      account ->
        with :ok <- ensure_grantable(opts[:granted_by], account),
             {:ok, expires_at} <- rotation_expiry(account, opts),
             :ok <- ensure_grantable(opts[:granted_by], %{account | expires_at: expires_at}) do
          token = generate_token()

          changeset =
            account
            |> ServiceAccount.changeset(%{
              token_hash: token_hash(token),
              last_used_at: nil,
              status: "active",
              rotated_at: now(),
              expires_at: expires_at
            })
            |> Ecto.Changeset.change(previous_token_attrs(account))

          with {:ok, updated} <- Repo.update(changeset) do
            {:ok, %{service_account: updated, token: token}}
          end
        end
    end
  end

  # Only a token that works right now may keep working.
  defp previous_token_attrs(account) do
    minutes = service_account_config(:rotation_overlap_minutes) || 0

    if minutes > 0 and ServiceAccount.usable?(account) do
      %{
        previous_token_hash: account.token_hash,
        previous_token_expires_at: DateTime.add(now(), minutes, :minute)
      }
    else
      @no_previous_token
    end
  end

  @doc """
  Sets, extends, or clears the expiry of an existing credential.

  Accepts `:expires_at` (`:utc_datetime`, ISO8601 string, or `nil` to clear)
  or `:expires_in_days` (positive integer). Unlike creation, a past
  `:expires_at` is accepted: expiring a credential immediately is a valid
  administrative action, and `expire_service_account/1` builds on it. The
  configured default and maximum lifetimes apply, so clearing an expiry sets the
  default when there is one.
  """
  @spec update_service_account_expiry(integer(), keyword()) ::
          {:ok, ServiceAccount.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def update_service_account_expiry(id, opts \\ []) when is_integer(id) do
    case Repo.get(ServiceAccount, id) do
      nil ->
        {:error, :not_found}

      account ->
        with {:ok, expires_at} <- requested_expiry(opts),
             :ok <- ensure_within_max_lifetime(expires_at),
             expires_at = expires_at || default_expiry(),
             {:ok, updated} <-
               account |> ServiceAccount.changeset(%{expires_at: expires_at}) |> Repo.update() do
          record_nhi_event(updated.id, "expiry_updated",
            actor: Keyword.get(opts, :actor),
            metadata: %{
              "name" => updated.name,
              "expires_at" => expires_at && DateTime.to_iso8601(expires_at)
            }
          )

          {:ok, updated}
        end
    end
  end

  @doc """
  Expires a credential immediately by setting `expires_at` to now, leaving
  `status` untouched. The token stops authenticating on the next request; the
  row stays visible for audit and can be revived by extending the expiry.
  """
  @spec expire_service_account(integer(), keyword()) ::
          {:ok, ServiceAccount.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def expire_service_account(id, opts \\ []) when is_integer(id) do
    case Repo.get(ServiceAccount, id) do
      nil ->
        {:error, :not_found}

      account ->
        expired_at = now()

        with {:ok, updated} <-
               account
               |> ServiceAccount.changeset(%{expires_at: expired_at})
               |> Ecto.Changeset.change(@no_previous_token)
               |> Repo.update() do
          record_nhi_event(updated.id, "expired",
            actor: Keyword.get(opts, :actor),
            metadata: %{
              "name" => updated.name,
              "expires_at" => DateTime.to_iso8601(expired_at)
            }
          )

          {:ok, updated}
        end
    end
  end

  def authenticate_service_account(token) when is_binary(token) do
    # An expired credential answers exactly like a revoked or unknown one:
    # callers keep their existing `:unauthorized` handling and the response
    # body cannot be used to probe which tokens exist.
    with %ServiceAccount{} = account <- account_for_token(token_hash(token)),
         true <- ServiceAccount.usable?(account),
         :ok <- check_dormant(account) do
      {:ok, _updated} =
        account |> ServiceAccount.changeset(%{last_used_at: now()}) |> Repo.update()

      {:ok, Repo.preload(account, :workspace)}
    else
      _ -> {:error, :unauthorized}
    end
  end

  defp account_for_token(hash) do
    with nil <- Repo.get_by(ServiceAccount, token_hash: hash),
         %ServiceAccount{} = account <- Repo.get_by(ServiceAccount, previous_token_hash: hash),
         true <- ServiceAccount.previous_token_valid?(account) do
      %{account | superseded_token: true}
    end
  end

  # Records the use of a long unused account, and revokes it if configured to.
  defp check_dormant(account) do
    if ServiceAccount.dormant?(account) do
      revoke? = service_account_config(:revoke_dormant) == true

      record_nhi_event(account.id, "dormant_used",
        actor: "system",
        metadata: %{
          "name" => account.name,
          "last_used_at" => account.last_used_at && DateTime.to_iso8601(account.last_used_at),
          "revoked" => revoke?
        }
      )

      if revoke?, do: revoke_agent_identity(account.id, actor: "system"), else: :ok
    else
      :ok
    end
  end

  @doc """
  Puts one OAuth access token on the denylist until `expires_at`, and drops the
  entries that are no longer needed.
  """
  def revoke_access_token(%ServiceAccount{} = account, jti, %DateTime{} = expires_at) do
    now = now()
    Repo.delete_all(from(t in RevokedAccessToken, where: t.expires_at < ^now))

    Repo.insert!(
      %RevokedAccessToken{jti: jti, expires_at: DateTime.truncate(expires_at, :second)},
      on_conflict: :nothing,
      conflict_target: :jti
    )

    record_nhi_event(account.id, "access_token_revoked",
      actor: "sa:#{account.id}",
      metadata: %{"name" => account.name, "jti" => jti}
    )

    :ok
  end

  def access_token_revoked?(jti), do: Repo.get_by(RevokedAccessToken, jti: jti) != nil

  def service_account_has_scope?(%ServiceAccount{} = account, required_scopes) do
    granted = ServiceAccount.scope_list(account)

    required_scopes
    |> List.wrap()
    |> Enum.any?(&Scopes.matches?(granted, &1))
  end

  def list_policy_sets(org_id)

  def list_policy_sets(org_id) when is_integer(org_id) do
    PolicySet
    |> where([policy_set], policy_set.org_id == ^org_id)
    |> order_by([policy_set], asc: policy_set.name, asc: policy_set.id)
    |> Repo.all()
  end

  # Transitional: legacy org-less sets (pre org-ownership migration) are
  # invisible to listings until the deferred data migration backfills them.
  def list_policy_sets(nil), do: []

  def create_policy_set(attrs) do
    attrs =
      attrs
      |> Utils.stringify_keys_deep_list()
      |> Map.put_new("status", "active")
      |> Map.put_new("metadata", %{})

    %PolicySet{}
    |> PolicySet.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Enabled assignments for `workspace_id` (every workspace when `nil`), ordered
  by precedence. Rule evaluation path — disabled assignments never run.
  """
  def list_workspace_policy_sets(workspace_id \\ nil)

  def list_workspace_policy_sets(workspace_id)
      when is_nil(workspace_id) or is_integer(workspace_id) do
    workspace_id
    |> workspace_policy_set_query()
    |> where([assignment], assignment.enabled == true)
    |> Repo.all()
  end

  @doc """
  All assignments for `workspace_id` (every workspace when `nil`), including
  disabled ones. Display counterpart to `list_workspace_policy_sets/1`.
  """
  def list_workspace_policy_assignments(workspace_id \\ nil)

  def list_workspace_policy_assignments(workspace_id)
      when is_nil(workspace_id) or is_integer(workspace_id) do
    workspace_id
    |> workspace_policy_set_query()
    |> Repo.all()
  end

  @doc """
  All assignments (including disabled ones) for workspaces of `org_id`,
  ordered by workspace id then precedence. Display counterpart used by the
  org policy sets tab to show where an org's sets are applied.
  """
  def list_org_policy_assignments(org_id) when is_integer(org_id) do
    WorkspacePolicySet
    |> join(:inner, [assignment], workspace in assoc(assignment, :workspace))
    |> where([_assignment, workspace], workspace.org_id == ^org_id)
    |> order_by([assignment, workspace],
      asc: workspace.id,
      asc: assignment.precedence,
      asc: assignment.id
    )
    |> preload(:policy_set)
    |> preload(:workspace)
    |> Repo.all()
  end

  defp workspace_policy_set_query(workspace_id) do
    WorkspacePolicySet
    |> maybe_where_workspace(workspace_id)
    |> order_by([assignment], asc: assignment.precedence, asc: assignment.id)
    |> preload(:policy_set)
  end

  defp maybe_where_workspace(query, nil), do: query

  defp maybe_where_workspace(query, workspace_id) when is_integer(workspace_id),
    do: where(query, [assignment], assignment.workspace_id == ^workspace_id)

  def apply_policy_set(workspace_id, policy_set_id, attrs \\ %{}) do
    attrs =
      attrs
      |> Utils.stringify_keys_deep_list()
      |> Map.put("workspace_id", workspace_id)
      |> Map.put("policy_set_id", policy_set_id)
      |> Map.put_new("enabled", true)

    %WorkspacePolicySet{}
    |> WorkspacePolicySet.changeset(attrs)
    |> Repo.insert(
      on_conflict: [set: [precedence: attrs["precedence"] || 100, enabled: attrs["enabled"]]],
      conflict_target: [:workspace_id, :policy_set_id]
    )
  end

  def remove_workspace_policy_set(workspace_id, policy_set_id)
      when is_integer(workspace_id) and is_integer(policy_set_id) do
    case Repo.get_by(WorkspacePolicySet, workspace_id: workspace_id, policy_set_id: policy_set_id) do
      nil ->
        {:error, :not_found}

      assignment ->
        Repo.delete(assignment)
    end
  end

  def workspace_policy_rules(workspace_id) when is_integer(workspace_id) do
    workspace_id
    |> list_workspace_policy_sets()
    |> Enum.flat_map(fn assignment -> PolicySet.rule_entries(assignment.policy_set) end)
    |> Enum.flat_map(&decode_rule/1)
  end

  def session_policy_rules(session_id) do
    case Mission.get_session(session_id) do
      %Session{workspace_id: workspace_id} -> workspace_policy_rules(workspace_id)
      _ -> []
    end
  end

  def list_webhooks(workspace_id) do
    IntegrationWebhook
    |> where([webhook], webhook.workspace_id == ^workspace_id)
    |> order_by([webhook], asc: webhook.name, asc: webhook.id)
    |> Repo.all()
  end

  def get_webhook(id), do: Repo.get(IntegrationWebhook, id)

  def create_webhook(workspace_id, attrs) do
    attrs =
      attrs
      |> Utils.stringify_keys_deep_list()
      |> Map.put("workspace_id", workspace_id)
      |> Map.put_new("status", "active")
      |> Map.put_new("metadata", %{})
      |> Map.put_new_lazy("secret", &generate_token/0)

    %IntegrationWebhook{}
    |> IntegrationWebhook.changeset(attrs)
    |> Repo.insert()
  end

  def list_deliveries(workspace_id) do
    IntegrationDelivery
    |> where([delivery], delivery.workspace_id == ^workspace_id)
    |> order_by([delivery], desc: delivery.inserted_at, desc: delivery.id)
    |> preload(:webhook)
    |> Repo.all()
  end

  defp replay_delivery(id) when is_integer(id) do
    case IntegrationDelivery |> Repo.get(id) |> Repo.preload(:webhook) do
      nil ->
        {:error, :not_found}

      delivery ->
        run_delivery(delivery)
    end
  end

  @doc "Replays a webhook's last delivery, only if the workspace owns the webhook."
  def replay_webhook(id, workspace_id) when is_integer(id) and is_integer(workspace_id) do
    if Repo.get_by(IntegrationWebhook, id: id, workspace_id: workspace_id),
      do: replay_webhook(id),
      else: {:error, :not_found}
  end

  def replay_webhook(id) when is_integer(id) do
    IntegrationDelivery
    |> where([delivery], delivery.webhook_id == ^id)
    |> order_by([delivery], desc: delivery.inserted_at, desc: delivery.id)
    |> limit(1)
    |> Repo.one()
    |> case do
      nil -> {:error, :not_found}
      delivery -> replay_delivery(delivery.id)
    end
  end

  def emit_event(event, payload, opts \\ []) when is_binary(event) and is_map(payload) do
    workspace_id =
      opts[:workspace_id] ||
        payload["workspace_id"] ||
        payload[:workspace_id]

    async? = Keyword.get(opts, :async, true)

    if workspace_id do
      active_webhooks_for_event(workspace_id, event)
      |> Enum.each(fn webhook ->
        {:ok, delivery} =
          %IntegrationDelivery{}
          |> IntegrationDelivery.changeset(%{
            webhook_id: webhook.id,
            workspace_id: webhook.workspace_id,
            event: event,
            payload: Utils.stringify_keys_deep_list(payload),
            status: "pending",
            metadata: %{}
          })
          |> Repo.insert()

        if async? do
          Elixir.Task.start(fn -> run_delivery(delivery.id) end)
        else
          _ = run_delivery(delivery.id)
        end
      end)
    end

    :ok
  end

  def ensure_session_graph(session_id) do
    tasks = list_session_tasks(session_id)
    existing_edges = list_task_edges(session_id)

    if tasks != [] and existing_edges == [] do
      TaskGraph.build_edges(tasks)
      |> Enum.each(fn attrs ->
        %TaskEdge{}
        |> TaskEdge.changeset(attrs)
        |> Repo.insert(
          on_conflict: :nothing,
          conflict_target: [:session_id, :from_task_id, :to_task_id]
        )
      end)
    end

    graph(session_id)
  end

  def list_task_edges(session_id) do
    TaskEdge
    |> where([edge], edge.session_id == ^session_id)
    |> order_by([edge], asc: edge.id)
    |> Repo.all()
  end

  def list_task_runs(opts \\ %{}) do
    session_id = Map.get(opts, :session_id) || Map.get(opts, "session_id")
    task_id = Map.get(opts, :task_id) || Map.get(opts, "task_id")

    TaskRun
    |> maybe_filter(:session_id, session_id)
    |> maybe_filter(:task_id, task_id)
    |> order_by([run], asc: run.id)
    |> preload([:service_account, :check_results])
    |> Repo.all()
  end

  def graph(session_id) do
    tasks = list_session_tasks(session_id)
    edges = list_task_edges(session_id)
    ready_ids = TaskGraph.ready_task_ids(tasks, edges)
    incoming = Enum.group_by(edges, & &1.to_task_id)
    outgoing = Enum.group_by(edges, & &1.from_task_id)

    %{
      session_id: session_id,
      tasks:
        Enum.map(tasks, fn task ->
          %{
            id: task.id,
            title: task.title,
            status: task.status,
            position: task.position,
            incoming_count: length(Map.get(incoming, task.id, [])),
            outgoing_count: length(Map.get(outgoing, task.id, [])),
            decomposition: Decomposition.task_summary(task, tasks, edges)
          }
        end),
      edges:
        Enum.map(edges, fn edge ->
          %{
            id: edge.id,
            from_task_id: edge.from_task_id,
            to_task_id: edge.to_task_id,
            dependency_type: edge.dependency_type,
            decomposition: Decomposition.edge_summary(edge, tasks)
          }
        end),
      decomposition: Decomposition.session_summary(tasks, edges),
      ready_task_ids: ready_ids,
      task_runs: Enum.map(list_task_runs(%{session_id: session_id}), &task_run_summary/1)
    }
  end

  def execute_session(session_id, opts \\ %{}) do
    _ = ensure_session_graph(session_id)
    tasks = list_session_tasks(session_id)
    edges = list_task_edges(session_id)
    ready_ids = TaskGraph.ready_task_ids(tasks, edges)
    execution_mode = Map.get(opts, "execution_mode", Map.get(opts, :execution_mode, "local"))

    tasks
    |> Enum.filter(&(&1.id in ready_ids and &1.status == "queued"))
    |> Enum.each(fn task ->
      {:ok, _task} = Mission.update_task(task, %{status: "ready"})
    end)

    ready_ids
    |> Enum.map(&Mission.get_task/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.each(fn task ->
      if is_nil(active_task_run(task.id)) do
        {:ok, _run} =
          %TaskRun{}
          |> TaskRun.changeset(%{
            task_id: task.id,
            session_id: task.session_id,
            status: "ready",
            execution_mode: execution_mode,
            output: %{},
            metadata: %{}
          })
          |> Repo.insert()

        emit_event("task.ready", task_event_payload(task),
          workspace_id: workspace_id_for_task(task)
        )
      end
    end)

    {:ok, graph(session_id)}
  end

  @doc """
  Claims a task and starts a run, if the session budget has room.

  People and local callers may skip the budget check. A service account may not,
  and cannot talk its way past it either: the task's own estimate is the least it
  is charged with, and its claimed provider is not taken as free.
  """
  def claim_task(task_id, service_account \\ nil, attrs \\ %{}) do
    with %Task{} = task <- Mission.get_task(task_id),
         true <- task.status in ["ready", "queued", "in_progress"] || {:error, :invalid_status} do
      normalized = Utils.stringify_keys_deep_list(attrs)

      skip_budget_check =
        is_nil(service_account) &&
          Enum.any?(
            ~w(skip_budget_check allow_budget_exhausted force),
            &Utils.truthy?(Map.get(normalized, &1))
          )

      estimated_cost =
        case Map.get(normalized, "estimated_cost_cents") do
          value when is_integer(value) and value >= 0 ->
            value

          value when is_binary(value) ->
            try do
              String.to_integer(value)
            rescue
              _ -> task.estimated_cost_cents || 0
            end

          _ ->
            task.estimated_cost_cents || 0
        end

      provider = Map.get(normalized, "provider") || "openai"

      {provider, estimated_cost} =
        if service_account,
          do: {"openai", max(estimated_cost, task.estimated_cost_cents || 0)},
          else: {provider, estimated_cost}

      budget_ok =
        if skip_budget_check do
          true
        else
          Budget.provider_has_headroom?(task.session_id, provider, estimated_cost)
        end

      if not budget_ok do
        {:error, :budget_exhausted}
      else
        run = active_task_run(task.id)

        attrs =
          normalized
          |> Map.put_new("execution_mode", execution_mode_for(service_account))
          |> Map.put_new("metadata", %{})
          |> Map.put_new("output", %{})
          |> Map.put("claimed_at", now())
          |> Map.put("started_at", now())
          |> Map.put("status", "in_progress")
          |> Map.put("task_id", task.id)
          |> Map.put("session_id", task.session_id)
          |> maybe_put_service_account(service_account)

        result =
          if run do
            run |> TaskRun.changeset(attrs) |> Repo.update()
          else
            %TaskRun{} |> TaskRun.changeset(attrs) |> Repo.insert()
          end

        with {:ok, task_run} <- result,
             {:ok, task} <- Mission.update_task(task, %{status: "in_progress"}) do
          emit_event("task.started", task_event_payload(task),
            workspace_id: workspace_id_for_task(task)
          )

          {:ok, Repo.preload(task_run, [:service_account, :check_results])}
        end
      end
    else
      nil -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  def heartbeat_task(task_id, service_account \\ nil, attrs \\ %{}) do
    with %TaskRun{} = run <- active_task_run(task_id) do
      metadata =
        run.metadata
        |> Kernel.||(%{})
        |> Map.merge(%{
          "last_heartbeat_at" => DateTime.to_iso8601(now()),
          "progress" => Map.get(attrs, "progress", Map.get(attrs, :progress)),
          "note" => Map.get(attrs, "note", Map.get(attrs, :note))
        })

      attrs =
        %{
          metadata: metadata
        }
        |> maybe_put_service_account(service_account)

      run |> TaskRun.changeset(attrs) |> Repo.update()
    else
      nil -> {:error, :not_found}
    end
  end

  def record_task_checks(task_id, service_account \\ nil, checks, project_root \\ nil)
      when is_list(checks) do
    with %Task{} = task <- Mission.get_task(task_id),
         %TaskRun{} = run <- active_task_run(task_id) do
      git = git_context(project_root)

      checks
      |> Enum.map(&normalize_task_check(&1, git))
      |> Enum.with_index()
      |> Enum.reduce(Multi.new(), fn {check, index}, multi ->
        Multi.insert(multi, {:check, index}, fn _changes ->
          %TaskCheckResult{}
          |> TaskCheckResult.changeset(%{
            task_run_id: run.id,
            task_id: task.id,
            session_id: task.session_id,
            check_type: Map.get(check, "check_type", "external"),
            status: Map.get(check, "status", "passed"),
            summary: Map.get(check, "summary"),
            payload: Map.get(check, "payload", %{}),
            metadata: Map.get(check, "metadata", %{})
          })
        end)
      end)
      |> Repo.transaction()
      |> case do
        {:ok, inserted} ->
          _ = service_account
          {:ok, Map.values(inserted)}

        {:error, _step, reason, _changes} ->
          {:error, reason}
      end
    else
      nil -> {:error, :not_found}
    end
  end

  defp normalize_task_check(check, git) when is_map(check) do
    normalized = Utils.stringify_keys_deep_list(check)
    payload = Map.get(normalized, "payload", %{}) |> normalize_check_map()
    metadata = Map.get(normalized, "metadata", %{}) |> normalize_check_map()
    proof = task_check_proof_metadata(payload, metadata, git)

    normalized
    |> Map.put("payload", maybe_put_output_hash(payload, proof))
    |> Map.put("metadata", Map.merge(metadata, proof))
  end

  defp normalize_task_check(_check, _git), do: %{"payload" => %{}, "metadata" => %{}}

  defp normalize_check_map(value) when is_map(value), do: Utils.stringify_keys_deep_list(value)
  defp normalize_check_map(_value), do: %{}

  defp task_check_proof_metadata(payload, metadata, git) do
    full_output = check_full_output(payload)
    output_excerpt = output_excerpt(full_output)
    explicit_output_hash = first_binary(metadata, ["output_sha256"])
    output_hash = explicit_output_hash || sha256(full_output)

    output_truncated? =
      full_output && output_excerpt && byte_size(full_output) > byte_size(output_excerpt)

    command = first_binary(metadata, ["command"]) || first_binary(payload, ["command"])
    exit_code = first_value(metadata, ["exit_code"]) || first_value(payload, ["exit_code"])

    artifact_uri =
      first_binary(metadata, ["artifact_uri", "artifact_url"]) ||
        first_binary(payload, ["artifact_uri", "artifact_url"])

    proof_inputs =
      metadata
      |> Map.put("command", command)
      |> Map.put("exit_code", exit_code)
      |> Map.put("artifact_uri", artifact_uri)

    %{
      "proof_strength" => proof_strength(proof_inputs, output_hash),
      "proof_normalized_at" => DateTime.to_iso8601(now())
    }
    |> maybe_put_binary("command", redact_secret_text(command))
    |> maybe_put_value("exit_code", exit_code)
    |> maybe_put_binary("output_sha256", output_hash)
    |> maybe_put_value("output_bytes", full_output && byte_size(full_output))
    |> maybe_put_value("output_excerpt_bytes", output_excerpt && byte_size(output_excerpt))
    |> maybe_put_value("output_truncated", output_truncated?)
    |> maybe_put_binary("artifact_sha256", first_binary(metadata, ["artifact_sha256"]))
    |> maybe_put_binary("artifact_uri", redact_secret_text(artifact_uri))
    |> maybe_put_binary("git_head_sha", git[:head_sha])
    |> maybe_put_value("working_tree_dirty", git[:dirty])
  end

  defp maybe_put_output_hash(payload, %{"output_sha256" => hash}) when is_binary(hash),
    do: Map.put_new(payload, "output_sha256", hash)

  defp maybe_put_output_hash(payload, _proof), do: payload

  defp proof_strength(metadata, output_hash) do
    explicit = first_binary(metadata, ["proof_strength"])

    cond do
      explicit in proof_strength_values() ->
        explicit

      first_binary(metadata, ["artifact_sha256"]) ->
        "cryptographic"

      output_hash && (Map.has_key?(metadata, "command") || Map.has_key?(metadata, "exit_code")) ->
        "command_output"

      first_binary(metadata, ["artifact_uri", "artifact_url"]) ->
        "external_artifact"

      output_hash ->
        "claimed"

      true ->
        "weak"
    end
  end

  defp proof_strength_values,
    do: ["none", "weak", "claimed", "command_output", "external_artifact", "cryptographic"]

  defp check_full_output(payload) do
    ["output", "stdout", "stderr"]
    |> Enum.map(&Map.get(payload, &1))
    |> Enum.filter(&is_binary/1)
    |> Enum.join("
")
    |> case do
      "" -> nil
      output -> output
    end
  end

  defp output_excerpt(nil), do: nil
  defp output_excerpt(output), do: String.slice(output, 0, 32_000)

  defp sha256(nil), do: nil
  defp sha256(value), do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)

  defp git_context(nil), do: %{}

  defp git_context(project_root) when is_binary(project_root) do
    %{head_sha: git_head_sha(project_root), dirty: git_working_tree_dirty(project_root)}
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp git_head_sha(project_root) do
    case ControlKeel.Git.cmd(["rev-parse", "HEAD"], cd: project_root, stderr_to_stdout: true) do
      {sha, 0} -> String.trim(sha)
      _ -> nil
    end
  end

  # stderr is merged so git advisories (safe.directory, autocrlf) and the
  # not-a-repo fatal never leak to the host console. Dirtiness is then decided
  # only by lines matching git's stable `--porcelain` format (`XY <path>`), so
  # a merged warning line can't masquerade as a pending change.
  defp git_working_tree_dirty(project_root) do
    case ControlKeel.Git.cmd(["status", "--porcelain"], cd: project_root, stderr_to_stdout: true) do
      {output, 0} when is_binary(output) ->
        output
        |> String.split("\n", trim: true)
        |> Enum.any?(&ControlKeel.Git.porcelain_entry?/1)

      _ ->
        nil
    end
  end

  # Porcelain v1 entries begin with a two-character status field drawn from a
  # fixed alphabet followed by a space; warning/fatal/hint text cannot match.

  defp redact_secret_text(nil), do: nil

  defp redact_secret_text(value) when is_binary(value) do
    value
    |> String.replace(~r/(api[_-]?key|token|secret|password)=([^\s&]+)/i, "\1=[REDACTED]")
    |> String.replace(~r/(Authorization:\s*Bearer\s+)[^\s]+/i, "\1[REDACTED]")
    |> String.replace(~r/(X-[A-Za-z0-9_-]*Token:\s*)[^\s]+/i, "\1[REDACTED]")
    |> String.replace(
      ~r/([?&](?:X-Amz-Signature|signature|sig|token|access_token)=)[^&\s]+/i,
      "\1[REDACTED]"
    )
  end

  defp first_binary(map, keys) do
    keys
    |> Enum.map(&Map.get(map, &1))
    |> Enum.find(&is_binary/1)
  end

  defp first_value(map, keys) do
    keys
    |> Enum.map(&Map.get(map, &1))
    |> Enum.find(&(!is_nil(&1)))
  end

  defp maybe_put_binary(map, _key, nil), do: map
  defp maybe_put_binary(map, key, value) when is_binary(value), do: Map.put(map, key, value)
  defp maybe_put_binary(map, _key, _value), do: map

  defp maybe_put_value(map, _key, nil), do: map
  defp maybe_put_value(map, key, value), do: Map.put(map, key, value)

  def report_task(task_id, service_account \\ nil, attrs) do
    requested_status = Map.get(attrs, "status", Map.get(attrs, :status, "done"))

    with %Task{} = task <- Mission.get_task(task_id),
         %TaskRun{} = run <- active_task_run(task_id) do
      output = Map.get(attrs, "output", Map.get(attrs, :output, %{}))
      metadata = Map.get(attrs, "metadata", Map.get(attrs, :metadata, %{}))

      run_attrs =
        %{
          output: output,
          metadata: Map.merge(run.metadata || %{}, Utils.stringify_keys_deep_list(metadata)),
          finished_at:
            if(requested_status in ["done", "failed", "blocked", "paused"], do: now(), else: nil),
          status: requested_status
        }
        |> maybe_put_service_account(service_account)

      with {:ok, updated_run} <- run |> TaskRun.changeset(run_attrs) |> Repo.update(),
           {:ok, task} <- apply_task_report(task, requested_status, output, metadata) do
        emit_report_event(task.status, task)
        maybe_release_downstream(task.session_id)
        {:ok, Repo.preload(updated_run, [:service_account, :check_results])}
      end
    else
      nil -> {:error, :not_found}
    end
  end

  def export_audit_log(session_id, format), do: export_audit_log(session_id, format, [])

  def export_audit_log(session_id, format, opts) when format in ["json", "csv", "html"] do
    with %Session{} = session <- Mission.get_session_context(session_id),
         {:ok, audit_log} <- Mission.audit_log(session_id),
         graph <- ensure_session_graph(session_id),
         proofs <- session_proofs(session_id),
         {:ok, payload, metadata} <-
           AuditExports.render(session, audit_log, graph, proofs, format),
         {:ok, export} <- persist_audit_export(session_id, format, metadata) do
      emit_event(
        "audit.exported",
        %{
          "workspace_id" => session.workspace_id,
          "session_id" => session.id,
          "audit_export_id" => export.id,
          "format" => format,
          "checksum" => export.checksum
        },
        workspace_id: session.workspace_id
      )

      record_audit_export_event(session, export, Keyword.get(opts, :actor, "platform"))

      {:ok, %{export: export, payload: payload}}
    else
      nil -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  def list_audit_exports(session_id, limit \\ 5) when is_integer(session_id) do
    Export
    |> where([e], e.session_id == ^session_id)
    |> order_by([e], desc: e.id)
    |> limit(^limit)
    |> Repo.all()
  end

  defp record_audit_export_event(%Session{} = session, %Export{} = export, actor) do
    checksum_prefix = String.slice(export.checksum || "", 0, 12)

    _ =
      SessionTranscript.record(%{
        "session_id" => session.id,
        "event_type" => "audit.exported",
        "actor" => actor,
        "summary" => "Audit log exported (#{export.format}) — checksum #{checksum_prefix}",
        "payload" => %{
          "format" => export.format,
          "checksum" => export.checksum,
          "audit_export_id" => export.id
        },
        "metadata" => %{}
      })

    :ok
  end

  def persist_proof_generated(%ProofBundle{} = proof) do
    session = Mission.get_session(proof.session_id)

    emit_event(
      "proof.generated",
      %{
        "workspace_id" => session && session.workspace_id,
        "session_id" => proof.session_id,
        "task_id" => proof.task_id,
        "proof_id" => proof.id,
        "deploy_ready" => proof.deploy_ready
      },
      workspace_id: session && session.workspace_id
    )
  end

  defp run_delivery(id) when is_integer(id) do
    case IntegrationDelivery |> Repo.get(id) |> Repo.preload(:webhook) do
      nil -> {:error, :not_found}
      delivery -> run_delivery(delivery)
    end
  end

  defp run_delivery(%IntegrationDelivery{} = delivery) do
    body = Jason.encode!(delivery.payload)
    signature = sign_payload(body, delivery.webhook.secret)

    {result, attempts} =
      @retry_backoff_ms
      |> Enum.with_index(1)
      |> Enum.reduce_while(nil, fn {backoff_ms, attempt}, _acc ->
        if backoff_ms > 0, do: Process.sleep(backoff_ms)

        case post_delivery(delivery, body, signature) do
          {:ok, %{status: status}} = ok when status in 200..299 -> {:halt, {ok, attempt}}
          other -> {:cont, {other, attempt}}
        end
      end)

    attrs =
      Map.merge(
        %{
          signature: signature,
          attempts: delivery.attempts + attempts,
          last_attempted_at: now()
        },
        delivery_outcome(result)
      )

    delivery
    |> IntegrationDelivery.changeset(attrs)
    |> Repo.update()
  end

  defp post_delivery(delivery, body, signature) do
    with {:ok, target} <- OutboundGuard.request_options(delivery.webhook.url) do
      Req.post(target ++ delivery_options(delivery, body, signature))
    end
  end

  defp delivery_options(delivery, body, signature) do
    [
      body: body,
      headers: [
        {"content-type", "application/json"},
        {"user-agent", "ControlKeel/#{Application.spec(:controlkeel, :vsn) || "0.2.0"}"},
        {"x-controlkeel-event", delivery.event},
        {"x-controlkeel-signature", signature}
      ],
      receive_timeout: 5_000,
      # The body is stored as text, so a JSON reply must not become a map.
      decode_body: false,
      # Retries are counted here; Req's own would hide them.
      retry: false
    ]
  end

  # Postgres counts code points, and rejects invalid UTF-8 and NUL bytes.
  defp storable_reply(text) do
    text
    |> String.replace_invalid()
    |> String.replace(<<0>>, "")
    |> String.codepoints()
    |> Enum.take(@stored_reply_length)
    |> Enum.join()
  end

  defp delivery_outcome({:ok, response}) do
    delivered? = response.status in 200..299

    %{
      response_code: response.status,
      response_body: response.body |> to_string() |> storable_reply(),
      status: if(delivered?, do: "delivered", else: "failed"),
      next_retry_at: nil
    }
  end

  defp delivery_outcome({:error, reason}) do
    %{
      response_body: reason |> inspect() |> storable_reply(),
      status: "failed",
      next_retry_at: nil
    }
  end

  defp persist_audit_export(session_id, format, metadata) do
    %Export{}
    |> Export.changeset(%{
      session_id: session_id,
      format: format,
      status: "generated",
      checksum: metadata.checksum,
      artifact_path_or_ref: metadata.artifact_path_or_ref,
      generated_at: metadata.generated_at,
      metadata: %{}
    })
    |> Repo.insert()
  end

  defp active_webhooks_for_event(workspace_id, event) do
    list_webhooks(workspace_id)
    |> Enum.filter(fn webhook ->
      webhook.status == "active" and event in IntegrationWebhook.event_list(webhook)
    end)
  end

  defp task_run_summary(run) do
    %{
      id: run.id,
      task_id: run.task_id,
      status: run.status,
      execution_mode: run.execution_mode,
      external_ref: run.external_ref,
      check_results:
        Enum.map(
          run.check_results || [],
          &%{id: &1.id, check_type: &1.check_type, status: &1.status}
        )
    }
  end

  defp task_event_payload(task) do
    %{
      "workspace_id" => workspace_id_for_task(task),
      "session_id" => task.session_id,
      "task_id" => task.id,
      "title" => task.title,
      "status" => task.status,
      "validation_gate" => task.validation_gate
    }
  end

  defp workspace_id_for_task(task) do
    case Mission.get_session(task.session_id) do
      nil -> nil
      session -> session.workspace_id
    end
  end

  defp execution_mode_for(%ServiceAccount{}), do: "external"
  defp execution_mode_for(_other), do: "local"

  defp active_task_run(task_id) do
    TaskRun
    |> where([run], run.task_id == ^task_id and run.status not in ["done", "failed"])
    |> order_by([run], desc: run.id)
    |> limit(1)
    |> Repo.one()
    |> case do
      nil -> nil
      run -> Repo.preload(run, [:service_account, :check_results])
    end
  end

  # `review_gate` records a person's plan approval; a worker's report must not
  # be able to open it.
  defp merge_reported_metadata(task, metadata) do
    reported = metadata |> Utils.stringify_keys_deep_list() |> Map.delete("review_gate")
    Map.merge(task.metadata || %{}, reported)
  end

  defp apply_task_report(task, "done", output, metadata) do
    with {:ok, updated_task} <-
           Mission.update_task(task, %{
             metadata: merge_reported_metadata(task, metadata)
           }),
         {:ok, done_task} <- Mission.complete_task(updated_task.id) do
      _ = output
      {:ok, done_task}
    else
      {:error, :unresolved_findings, findings} ->
        {:ok, blocked_task} = Mission.update_task(task, %{status: "blocked"})
        {:error, {:unresolved_findings, findings, blocked_task}}

      other ->
        other
    end
  end

  defp apply_task_report(task, status, output, metadata)
       when status in ["failed", "waiting_callback", "paused", "blocked"] do
    _ = output

    Mission.update_task(task, %{
      status: status,
      metadata: merge_reported_metadata(task, metadata)
    })
  end

  defp apply_task_report(_task, _status, _output, _metadata), do: {:error, :invalid_status}

  defp emit_report_event("done", task),
    do:
      emit_event("task.completed", task_event_payload(task),
        workspace_id: workspace_id_for_task(task)
      )

  defp emit_report_event("verified", task) do
    :ok =
      emit_event("task.completed", task_event_payload(task),
        workspace_id: workspace_id_for_task(task)
      )

    emit_event("task.verified", task_event_payload(task),
      workspace_id: workspace_id_for_task(task)
    )
  end

  defp emit_report_event("waiting_callback", task),
    do:
      emit_event("task.waiting_callback", task_event_payload(task),
        workspace_id: workspace_id_for_task(task)
      )

  defp emit_report_event("failed", task),
    do:
      emit_event("task.failed", task_event_payload(task),
        workspace_id: workspace_id_for_task(task)
      )

  defp emit_report_event(_status, _task), do: :ok

  defp maybe_release_downstream(session_id) do
    _ = execute_session(session_id)
    :ok
  end

  defp list_session_tasks(session_id) do
    Task
    |> where([task], task.session_id == ^session_id)
    |> order_by([task], asc: task.position, asc: task.id)
    |> Repo.all()
  end

  defp session_proofs(session_id) do
    ProofBundle
    |> where([proof], proof.session_id == ^session_id)
    |> order_by([proof], asc: proof.task_id, desc: proof.version)
    |> preload(:task)
    |> Repo.all()
    |> Enum.group_by(& &1.task_id)
    |> Enum.map(fn {_task_id, [proof | _rest]} -> proof end)
  end

  defp now do
    DateTime.utc_now() |> DateTime.truncate(:second)
  end

  # ── Credential expiry ───────────────────────────────────────────────────────
  #
  # A credential with no `expires_at` never expires. Rotation never lengthens
  # an expiry unless the caller asks, so a secret refresh can never quietly
  # become a lifetime extension.

  defp service_account_config(key),
    do: :controlkeel |> Application.get_env(:service_accounts, []) |> Keyword.get(key)

  # The expiry of an account that asks for none.
  defp default_expiry, do: days_from_now(service_account_config(:default_days)) || max_expiry()

  defp max_expiry, do: days_from_now(service_account_config(:max_days))

  defp days_from_now(nil), do: nil
  defp days_from_now(days), do: DateTime.add(now(), days, :day)

  defp earliest(nil, other), do: other
  defp earliest(other, nil), do: other
  defp earliest(a, b), do: Enum.min([a, b], DateTime)

  defp ensure_within_max_lifetime(expires_at) do
    limit = max_expiry()

    if expires_at && outlives?(expires_at, limit),
      do:
        {:error,
         expiry_error("expires_at", "must be within #{service_account_config(:max_days)} days")},
      else: :ok
  end

  # Rotation keeps the current expiry, or shortens it to the configured limits,
  # unless the caller supplies a new one.
  defp rotation_expiry(account, opts) do
    expiry_given? =
      Keyword.get(opts, :expires_in_days) != nil or Keyword.has_key?(opts, :expires_at)

    cond do
      expiry_given? ->
        with {:ok, expires_at} <- parse_expiry(opts),
             :ok <- ensure_within_max_lifetime(expires_at),
             do: {:ok, expires_at || default_expiry()}

      ServiceAccount.expired?(account) ->
        {:error, :expired}

      true ->
        {:ok, earliest(account.expires_at || default_expiry(), max_expiry())}
    end
  end

  # Explicit administrative update: the caller must say which expiry they
  # want, so an empty call can never read as "clear the expiry".
  defp requested_expiry(opts) do
    if opts == [] or opts == %{} do
      {:error, expiry_error("expires_at", "is required")}
    else
      parse_expiry(opts)
    end
  end

  defp parse_expiry(opts) when is_list(opts),
    do: parse_expiry(Enum.into(opts, %{}, fn {key, value} -> {to_string(key), value} end))

  defp parse_expiry(opts) when is_map(opts) do
    case Map.get(opts, "expires_in_days") do
      nil -> parse_expires_at(Map.get(opts, "expires_at"))
      value -> with {:ok, at} <- expires_in_days_to_datetime(value), do: parse_expires_at(at)
    end
  end

  defp expires_in_days_to_datetime(value) when value in 1..36_500,
    do: {:ok, DateTime.add(now(), value, :day)}

  defp expires_in_days_to_datetime(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {days, ""} -> expires_in_days_to_datetime(days)
      _ -> expires_in_days_to_datetime(nil)
    end
  end

  defp expires_in_days_to_datetime(_value),
    do: {:error, expiry_error("expires_in_days", "must be a whole number from 1 to 36500")}

  defp parse_expires_at(nil), do: {:ok, nil}
  defp parse_expires_at(%DateTime{} = at), do: {:ok, DateTime.truncate(at, :second)}

  defp parse_expires_at(value) when is_binary(value) do
    case DateTime.from_iso8601(String.trim(value)) do
      {:ok, at, _offset} -> {:ok, DateTime.truncate(at, :second)}
      {:error, _reason} -> {:error, expiry_error("expires_at", "must be an ISO8601 timestamp")}
    end
  end

  defp parse_expires_at(_value),
    do: {:error, expiry_error("expires_at", "must be a UTC timestamp")}

  defp ensure_future_expiry(nil), do: :ok

  defp ensure_future_expiry(%DateTime{} = expires_at) do
    if DateTime.compare(expires_at, now()) == :gt do
      :ok
    else
      {:error, expiry_error("expires_at", "must be in the future")}
    end
  end

  defp expiry_error(field, message) do
    %ServiceAccount{}
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.add_error(field, message)
  end

  @expiry_opts [:expires_at, :expires_in_days]

  # Lifted out before `stringify_keys_deep_list/1`, which walks maps
  # structurally and would descend into a `%DateTime{}` expiry value.
  defp pop_expiry_opts(attrs) when is_map(attrs) do
    Enum.reduce(@expiry_opts, {%{}, attrs}, fn key, {opts, rest} ->
      string_key = Atom.to_string(key)

      case {Map.fetch(rest, key), Map.fetch(rest, string_key)} do
        {{:ok, value}, _} ->
          {Map.put(opts, string_key, value), Map.delete(rest, key)}

        {_, {:ok, value}} ->
          {Map.put(opts, string_key, value), Map.delete(rest, string_key)}

        _other ->
          {opts, rest}
      end
    end)
  end

  defp pop_expiry_opts(other), do: {%{}, other}

  defp sign_payload(body, secret) do
    :crypto.mac(:hmac, :sha256, secret, body) |> Base.encode16(case: :lower)
  end

  defp maybe_filter(query, _field, nil), do: query
  defp maybe_filter(query, field, value), do: where(query, [row], field(row, ^field) == ^value)

  defp maybe_put_service_account(attrs, %ServiceAccount{} = account),
    do: Map.put(attrs, "service_account_id", account.id)

  defp maybe_put_service_account(attrs, _other), do: attrs

  defp token_hash(token) do
    :crypto.hash(:sha256, token) |> Base.encode16(case: :lower)
  end

  defp generate_token do
    32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
  end

  defp decode_rule(raw_rule) do
    case raw_rule do
      %{
        "id" => id,
        "category" => category,
        "severity" => severity,
        "action" => action,
        "plain_message" => plain_message,
        "matcher" => matcher
      }
      when is_map(matcher) and action in ["warn", "block", "escalate_to_human"] ->
        [
          %Rule{
            id: id,
            category: category,
            severity: severity,
            action: action,
            plain_message: plain_message,
            matcher: matcher
          }
        ]

      _other ->
        []
    end
  end

  # ---------------------------------------------------------------------------
  # NHI lifecycle management
  # ---------------------------------------------------------------------------

  @doc """
  Provisions a new agent identity (service account) and records a
  `"provisioned"` NHI audit event.

  Returns `{:ok, %{service_account: sa, token: token}}` on success.
  """
  @spec provision_agent_identity(integer(), map(), keyword()) ::
          {:ok, %{service_account: ServiceAccount.t(), token: String.t()}}
          | {:error, term()}
  def provision_agent_identity(workspace_id, attrs, opts \\ []) do
    actor = Keyword.get(opts, :actor)

    with {:ok, %{service_account: account, token: token}} <-
           create_service_account(
             workspace_id,
             attrs,
             Keyword.take(opts, [:created_by_user_id, :granted_by])
           ) do
      record_nhi_event(account.id, "provisioned",
        actor: actor,
        metadata: %{
          "workspace_id" => workspace_id,
          "name" => account.name,
          "scopes" => ServiceAccount.scope_list(account)
        }
      )

      {:ok, %{service_account: account, token: token}}
    end
  end

  @doc """
  Revokes an agent identity and records a `"deprovisioned"` NHI audit event.
  """
  @spec revoke_agent_identity(integer(), keyword()) ::
          {:ok, ServiceAccount.t()} | {:error, :not_found | term()}
  def revoke_agent_identity(id, opts \\ []) when is_integer(id) do
    actor = Keyword.get(opts, :actor)

    with {:ok, account} <- revoke_service_account(id) do
      record_nhi_event(id, "deprovisioned",
        actor: actor,
        metadata: %{
          "name" => account.name,
          "workspace_id" => account.workspace_id
        }
      )

      {:ok, account}
    end
  end

  @doc """
  Rotates the token for an agent identity and records a `"token_rotated"` event.
  """
  @spec rotate_agent_identity_token(integer(), keyword()) ::
          {:ok, %{service_account: ServiceAccount.t(), token: String.t()}}
          | {:error, :not_found | term()}
  def rotate_agent_identity_token(id, opts \\ []) when is_integer(id) do
    actor = Keyword.get(opts, :actor)

    with {:ok, %{service_account: account, token: token}} <-
           rotate_service_account(id, Keyword.take(opts, [:granted_by])) do
      record_nhi_event(id, "token_rotated",
        actor: actor,
        metadata: %{
          "name" => account.name,
          "previous_token_expires_at" =>
            account.previous_token_expires_at &&
              DateTime.to_iso8601(account.previous_token_expires_at)
        }
      )

      {:ok, %{service_account: account, token: token}}
    end
  end

  @doc """
  Appends a raw NHI lifecycle event for `service_account_id`.

  Options:
    - `:actor` — string identifying who/what triggered the event
    - `:metadata` — map of additional context (encoded as JSON)
    - `:occurred_at` — override timestamp (defaults to `DateTime.utc_now/0`)
  """
  @spec record_nhi_event(integer(), String.t(), keyword()) ::
          {:ok, NhiAuditEvent.t()} | {:error, Ecto.Changeset.t()}
  def record_nhi_event(service_account_id, event_type, opts \\ []) do
    actor = Keyword.get(opts, :actor)
    metadata = Jason.encode!(Keyword.get(opts, :metadata, %{}))

    occurred_at =
      Keyword.get(opts, :occurred_at) || DateTime.utc_now() |> DateTime.truncate(:second)

    %NhiAuditEvent{}
    |> NhiAuditEvent.changeset(%{
      service_account_id: service_account_id,
      event_type: event_type,
      actor: actor,
      metadata: metadata,
      occurred_at: occurred_at
    })
    |> Repo.insert()
  end

  @doc """
  Returns all NHI audit events for `service_account_id`, ordered by
  `occurred_at` ascending.
  """
  @spec list_nhi_audit_events(integer()) :: [NhiAuditEvent.t()]
  def list_nhi_audit_events(service_account_id) do
    NhiAuditEvent
    |> where([e], e.service_account_id == ^service_account_id)
    |> order_by([e], asc: e.occurred_at)
    |> Repo.all()
  end

  @doc """
  Returns the full NHI lifecycle summary for all service accounts in
  `workspace_id`: provisioned count, active count, deprovisioned count, and
  the last event per identity.
  """
  @spec nhi_lifecycle_summary(integer()) :: map()
  def nhi_lifecycle_summary(workspace_id) when is_integer(workspace_id) do
    accounts = list_service_accounts(workspace_id)

    identities =
      Enum.map(accounts, fn account ->
        events = list_nhi_audit_events(account.id)
        last_event = List.last(events)

        %{
          id: account.id,
          name: account.name,
          status: account.status,
          expired: ServiceAccount.expired?(account),
          last_used_at: account.last_used_at,
          expires_at: account.expires_at,
          rotated_at: account.rotated_at,
          provisioned_at: account.inserted_at,
          last_event_type: last_event && last_event.event_type,
          last_event_at: last_event && last_event.occurred_at,
          event_count: length(events)
        }
      end)

    %{
      total: length(accounts),
      active: Enum.count(accounts, &ServiceAccount.active?/1),
      expired: Enum.count(accounts, &ServiceAccount.expired?/1),
      revoked: Enum.count(accounts, &(&1.status == "revoked")),
      identities: identities
    }
  end
end
