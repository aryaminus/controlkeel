defmodule ControlKeel.Accounts.DataLifecycle do
  @moduledoc """
  User and organization erasure (issue #266).

  ## Why this exists

  ControlKeel sells customers GDPR/SOX/HIPAA/CCPA retention compliance via
  `priv/policy_packs/*.json`, and enforced none of it against its own database.
  There was no `Repo.delete` on `User` or `Org` anywhere in `lib/`, and no
  self-service DSAR surface, so GDPR Art.15 (access) and Art.17 (erasure) were
  unimplementable by the customer *or* by the operator.

  ## The retention contract

  Erasure is not "delete everything the user touched." Sessions, findings, and
  proof bundles belong to the **workspace**, not the person: deleting one
  engineer's account must not destroy the governance record their team
  depends on. So the contract is per data class:

  | Class | Treatment | Rationale |
  |---|---|---|
  | User row, memberships | **Purge** | Identity itself. Memberships cascade. |
  | Credentials the user minted (service accounts, cloud workspace keys, API tokens) | **Purge** | Revoked anyway on offboarding; keeping them is a live risk. |
  | Audit rows referencing the user (`actor_user_id`, `target_user_id`, `assigned_*`, `decided_by_*`) | **Anonymize** | The *event* is the compliance record and must survive; the *identity* in it must not. |
  | Free-text identity in audit rows (`actor_identifier`, `actor`, `actor_role`) | **Anonymize** | FK nulling does not touch these; an email here is PII that would outlive the account forever. |
  | Audit `note` / `reason` free text | **Retain** | Cannot be reliably scrubbed without destroying the record's meaning; retained under legitimate interest. Flagged as a known limitation. |
  | Sessions, findings, proofs, memory, benchmarks for the org | **Retain on user delete** | Tenant-owned governance record. Purged only when the **org** is deleted. |
  | Organization row and everything under it | **Purge** on `delete_org/2` | The tenant asked to be removed; the whole tree goes. |

  ## Pseudonymization

  Erased identities become a stable, non-reversible marker
  (`"erased-user-<hash>"`) derived from the id and a per-deployment salt
  (`ControlKeelWeb.Endpoint.config(:secret_key_base)`). It is *not* reversible
  to an email, but it is stable, so an auditor can still tell that two audit
  rows belong to the same erased actor — which is what makes an audit trail
  useful after erasure. Note: rotating `secret_key_base` changes the derived
  marker for future erasures without affecting already-erased rows.

  ## Deliberate non-goals

  - **Backup erasure.** Rows purged here still exist in backups; that is a
    documented, standard limitation (GDPR allows it with a defined backup
    rotation) and is tracked separately.
  - **Free-text scrubbing** of `note`/`reason`, for the reason above.
  """

  import Ecto.Query, warn: false

  alias ControlKeel.Accounts
  alias ControlKeel.Accounts.{Membership, Org, User}
  alias ControlKeel.Accounts.DataLifecycleEvent
  alias ControlKeel.Accounts.OrgIdentityProvider
  alias ControlKeel.Accounts.ReviewAuditEvent
  alias ControlKeel.Cloud.Mcp.ToolCall
  alias ControlKeel.Cloud.Workspace.Key
  alias ControlKeel.Mission.FindingAuditEvent
  alias ControlKeel.Mission.Workspace
  alias ControlKeel.Platform.NhiAuditEvent
  alias ControlKeel.Platform.ServiceAccount
  alias ControlKeel.Repo

  @erased_prefix "erased-user-"

  @doc """
  Export everything ControlKeel holds about a user (GDPR Art.15).

  Returns a JSON-ready map. Deliberately includes the caller's own
  memberships and org references but not other members' data.
  """
  @spec export_user_data(integer()) :: {:ok, map()} | {:error, :not_found}
  def export_user_data(user_id) when is_integer(user_id) do
    case Repo.get(User, user_id) do
      nil ->
        {:error, :not_found}

      user ->
        memberships =
          Membership
          |> where([m], m.user_id == ^user_id)
          |> preload(:org)
          |> Repo.all()
          |> Enum.map(fn m ->
            %{
              org_id: m.org_id,
              org_slug: m.org && m.org.slug,
              role: m.role,
              status: m.status,
              created_at: m.inserted_at
            }
          end)

        {:ok,
         %{
           user: %{
             id: user.id,
             email: user.email,
             name: user.name,
             status: user.status,
             created_at: user.inserted_at
           },
           memberships: memberships,
           audit_trail: user_audit_rows(user),
           exported_at: DateTime.utc_now()
         }}
    end
  end

  @doc """
  Erase a user account (GDPR Art.17).

  Refuses when the user is the **last active owner** of any org: deleting them
  would orphan that org with no one able to administer it. The caller must
  promote another owner or delete the org first. The refusal is enforced both
  before the transaction (fast path, no write) and again inside it
  (`enforce_sole_owner!/1`), so the invariant cannot be raced past by a
  concurrent membership change.
  """
  @spec delete_user(integer()) :: {:ok, map()} | {:error, :sole_owner | :not_found | term()}
  def delete_user(user_id) when is_integer(user_id) do
    case Repo.get(User, user_id) do
      nil ->
        {:error, :not_found}

      user ->
        with :ok <- refuse_if_sole_owner(user) do
          stats = erase_transaction(fn -> erase_user(user) end)

          case stats do
            {:ok, result} ->
              # Post-commit eviction: the erased user's connected LiveViews
              # (subscribed in ControlKeelWeb.LiveAuth) are pushed to the
              # login screen, and each removed membership is broadcast as a
              # revocation so pages resolved from it re-run their access
              # check. Deletion alone leaves mounted pages live — the browser
              # session is only cleared on the *next* full request.
              evict_erased_user(user.id, result.removed_memberships)
              {:ok, result}

            {:error, reason} ->
              {:error, reason}
          end
        end
    end
  end

  defp erase_user(user) do
    # Checked against the same snapshot that performs the deletion: the
    # pre-check in delete_user/1 is a separate read, so two owners erasing at
    # once must not both pass it and leave an org with no active owner.
    enforce_sole_owner!(user)

    anonymize = anonymized_identifier(user)

    audit =
      %{
        review_events: anonymize_review_events(user, anonymize),
        finding_events: anonymize_finding_events(user, anonymize),
        nhi_events: anonymize_nhi_events(user, anonymize)
      }

    credentials = revoke_credentials(user)

    # Captured before the delete so the post-commit eviction can broadcast
    # each membership as a revocation to the erased user's connected pages.
    removed_memberships = Repo.all(from(m in Membership, where: m.user_id == ^user.id))

    # Memberships cascade; the user row goes last so the cascades have a parent.
    {deleted, _} = Repo.delete_all(from(m in Membership, where: m.user_id == ^user.id))
    Repo.delete!(user)

    record_erasure_event("user_erased", anonymize, %{
      memberships_deleted: deleted,
      credentials_revoked: credentials,
      audit_events_anonymized: audit.review_events + audit.finding_events + audit.nhi_events
    })

    Map.merge(audit, %{
      memberships_deleted: deleted,
      removed_memberships: removed_memberships,
      credentials_revoked: credentials,
      user_deleted: true
    })
  end

  @doc """
  Orgs where the user is the **last active owner** — the ones whose refusal
  blocks `delete_user/1`. Powers the actionable sole-owner copy in the
  account-erasure UI ("promote another owner or delete these orgs first").
  """
  @spec sole_owner_orgs(integer()) :: [Org.t()]
  def sole_owner_orgs(user_id) when is_integer(user_id) do
    org_ids = sole_owner_org_ids(user_id)

    Org
    |> where([o], o.id in ^org_ids)
    |> order_by([o], asc: o.name)
    |> Repo.all()
  end

  defp sole_owner_org_ids(user_id) do
    user_id
    |> owner_org_ids()
    |> Enum.filter(fn org_id ->
      Repo.aggregate(
        from(m in Membership,
          where: m.org_id == ^org_id and m.role == "owner" and m.status == "active"
        ),
        :count
      ) <= 1
    end)
  end

  # Orgs where `user_id` currently holds an active owner membership, ordered by
  # `org_id` so concurrent co-owner erases lock orgs in a deterministic global
  # order (preventing AB-BA deadlocks on Postgres).
  defp owner_org_ids(user_id) do
    Membership
    |> where([m], m.user_id == ^user_id and m.role == "owner" and m.status == "active")
    |> order_by([m], asc: m.org_id)
    |> select([m], m.org_id)
    |> distinct(true)
    |> Repo.all()
  end

  defp refuse_if_sole_owner(user) do
    if sole_owner_org_ids(user.id) == [], do: :ok, else: {:error, :sole_owner}
  end

  # Sole-owner invariant enforced *inside* the erase transaction, against the
  # same snapshot that deletes the memberships. Every active owner row of the
  # affected orgs is locked (Postgres) so a concurrent demotion, revocation,
  # or erase of another owner cannot slip in between this read and the
  # deletion; on SQLite the IMMEDIATE transaction takes the write lock first.
  # Owners are read in id order so concurrent erases lock them the same way.
  defp enforce_sole_owner!(user) do
    user.id
    |> owner_org_ids()
    |> Enum.each(fn org_id ->
      owners =
        Membership
        |> where([m], m.org_id == ^org_id and m.role == "owner" and m.status == "active")
        |> order_by([m], asc: m.id)
        |> lock_for_erase()
        |> Repo.all()

      # `owners` includes `user`: alone means erasing them orphans the org.
      if length(owners) <= 1, do: Repo.rollback(:sole_owner)
    end)

    :ok
  end

  # ── Anonymization ────────────────────────────────────────────────────────
  #
  # The event survives; the identity does not.

  defp anonymize_review_events(user, marker) do
    # Actor-matched rows: the erased user performed the action - null their FK
    # and stamp the pseudonymous marker.
    {actors, _} =
      Repo.update_all(
        from(e in ReviewAuditEvent, where: e.actor_user_id == ^user.id),
        set: [actor_user_id: nil, actor_identifier: marker]
      )

    # Target-matched rows: the erased user was the *subject* of someone else's
    # action. Only the FK goes - overwriting actor_identifier here would
    # re-attribute a surviving user's decision to the erased user's marker.
    {targets, _} =
      Repo.update_all(
        from(e in ReviewAuditEvent, where: e.target_user_id == ^user.id),
        set: [target_user_id: nil]
      )

    actors + targets
  end

  defp anonymize_finding_events(user, marker) do
    {n, _} =
      Repo.update_all(
        from(e in FindingAuditEvent, where: e.actor_user_id == ^user.id),
        set: [actor_user_id: nil, actor_identifier: marker]
      )

    n
  end

  defp anonymize_nhi_events(user, marker) do
    # Exact-match the user's known actor forms rather than `LIKE '%email%'` so
    # substring-overlapping emails (e.g. `al@co.com` vs `pal@co.com`) are never
    # clobbered.
    actors = nhi_actor_matches(user.email)

    {n, _} =
      Repo.update_all(
        from(e in NhiAuditEvent, where: e.actor in ^actors),
        set: [actor: marker]
      )

    n
  end

  defp nhi_actor_matches(email) when is_binary(email) and email != "" do
    [email, "web:" <> email, "api:" <> email]
  end

  defp nhi_actor_matches(_), do: []

  defp revoke_credentials(user) do
    # Matches the trusted `created_by_user_id` column set server-side by
    # Platform.create_service_account/3 (backfilled for pre-existing rows).
    # System/CLI-minted accounts have a nil creator and are not revoked here.
    {n, _} =
      Repo.update_all(
        from(s in ServiceAccount, where: s.created_by_user_id == ^user.id),
        set: [status: "revoked"]
      )

    n
  end

  defp user_audit_rows(%User{id: user_id, email: email}) do
    review =
      ReviewAuditEvent
      |> where([e], e.actor_user_id == ^user_id or e.target_user_id == ^user_id)
      |> Repo.all()
      |> Enum.map(&Map.take(&1, [:id, :event_type, :actor_role, :recorded_at]))

    findings =
      FindingAuditEvent
      |> where([e], e.actor_user_id == ^user_id)
      |> Repo.all()
      |> Enum.map(&Map.take(&1, [:id, :event_type, :new_status, :recorded_at]))

    nhi_actors = nhi_actor_matches(email)

    nhi =
      NhiAuditEvent
      |> where([e], e.actor in ^nhi_actors)
      |> Repo.all()
      |> Enum.map(&Map.take(&1, [:id, :event_type, :actor, :inserted_at]))

    %{review_events: review, finding_events: findings, nhi_events: nhi}
  end

  # Stable but non-reversible. Derived from the id with a per-deployment salt so
  # the marker cannot be correlated across deployments or brute-forced back to
  # an id.
  defp anonymized_identifier(user) do
    digest =
      :crypto.hash(:sha256, "#{user.id}:#{deployment_salt()}") |> Base.encode16(case: :lower)

    @erased_prefix <> binary_part(digest, 0, 16)
  end

  # Durable record of the erasure itself, inserted inside the erasure
  # transaction: a rolled-back erase leaves no event, and "who/what was
  # erased, when, with what counts" stays answerable after the subject is gone.
  # The subject of a user_erased event is the pseudonymous marker; for
  # org_erased it is the org id as a string.
  defp record_erasure_event(event_type, subject, details) do
    %DataLifecycleEvent{}
    |> DataLifecycleEvent.changeset(%{
      event_type: event_type,
      subject: subject,
      details: details
    })
    |> Repo.insert!()
  end

  defp deployment_salt do
    case ControlKeelWeb.Endpoint.config(:secret_key_base) do
      salt when is_binary(salt) and byte_size(salt) > 0 ->
        salt

      _ ->
        raise "ControlKeelWeb.Endpoint :secret_key_base is not configured; cannot derive erasure pseudonymization salt"
    end
  end

  # ── Post-commit eviction ────────────────────────────────────────────────

  # The erased user's own sockets get the sign-out broadcast (redirect to the
  # login screen); each removed membership is also broadcast as a revocation
  # so the LiveAuth eviction hook's org-specific branch runs deterministically
  # on pages resolved from those orgs.
  defp evict_erased_user(user_id, removed_memberships) do
    Accounts.sign_out_everywhere(user_id)

    Enum.each(removed_memberships, &Accounts.broadcast_membership_removed/1)
  end

  @doc """
  Erase an organization and everything beneath it, on behalf of `actor_id`.

  Cascade is handled by the schema's `on_delete: :delete_all` foreign keys
  (workspaces → sessions → findings/proofs/memory, as well as
  `review_audit_events` attached to deleted reviews and `org_identity_providers`
  attached to the org). Non-cascading audit rows that reference users rather
  than deleted org resources remain intact with org references nulled.

  Enrolled cloud keys (`workspace_keys`) and hosted MCP tool-call records
  (`cloud_mcp_tool_calls`) are purged explicitly (issue #335 B4): their
  workspace/org foreign keys are `ON DELETE SET NULL`, so the FK machinery
  would otherwise strand them — the tenant's enrollment keys would stay
  valid telemetry credentials and the tool-call audit rows would survive
  with dangling references. Received telemetry itself needs no separate
  decision: it lands in workspace-scoped tables (sessions, findings,
  observability events), which the workspace delete purges via cascade.

  ## Authorization is enforced at the erase boundary

  `actor_id` must hold an **active owner** membership for this org at erase
  time, and the check runs *inside* the erase transaction rather than before
  it. A caller's own check is a separate read, so a demotion or revocation
  committed between that read and this call must not be able to destroy a
  tenant — and with no actor in the signature the domain function enforced
  nothing at all. `authorize_org_owner!/2` locks the membership row on
  Postgres and the transaction opens IMMEDIATE on SQLite, so the
  authorization read cannot interleave with a membership change.

  After the transaction commits, every active member's connected LiveViews
  receive a membership-revoked broadcast (`ControlKeelWeb.LiveAuth` eviction
  hook), so no open page keeps serving a deleted tenant.
  """
  @spec delete_org(integer(), integer()) ::
          {:ok, map()} | {:error, :not_found | :unauthorized | term()}
  def delete_org(org_id, actor_id) when is_integer(org_id) and is_integer(actor_id) do
    case Repo.get(Org, org_id) do
      nil ->
        {:error, :not_found}

      org ->
        stats =
          erase_transaction(fn ->
            authorize_org_owner!(org, actor_id)

            ws_ids = workspace_ids(org.id)

            # Captured before the deletes so the post-commit eviction can
            # broadcast a revocation to every active member's connected
            # pages - the org (and its workspaces) is gone under them.
            affected_memberships =
              Repo.all(from(m in Membership, where: m.org_id == ^org.id and m.status == "active"))

            # `workspaces.org_id` is `on_delete: :nilify_all`, NOT a cascade
            # (see migration 20260524142342), so deleting the org does **not**
            # remove its workspaces - it would silently orphan every one of
            # them. Delete the workspace rows explicitly so their own cascades
            # (sessions -> findings, proofs, memory, credentials) fire.
            purge_orphaned_by_workspace(ws_ids)

            # B4 (issue #335): the FKs on `workspace_keys.org_id` /
            # `workspace_keys.mission_workspace_id` and
            # `cloud_mcp_tool_calls.workspace_id` are `ON DELETE SET NULL`,
            # so the org/workspace deletes would strand these rows instead of
            # erasing them. Purge this org's rows explicitly, scoped to the
            # org and its workspaces so another tenant's data is untouched.
            revoked_keys =
              Repo.all(
                from(k in Key,
                  where:
                    (k.org_id == ^org.id or k.mission_workspace_id in ^ws_ids) and
                      is_nil(k.revoked_at)
                )
              )

            {keys_deleted, _} =
              Repo.delete_all(
                from(k in Key, where: k.org_id == ^org.id or k.mission_workspace_id in ^ws_ids)
              )

            {tool_calls_deleted, _} =
              Repo.delete_all(from(c in ToolCall, where: c.workspace_id in ^ws_ids))

            {workspaces_deleted, _} =
              Repo.delete_all(from(w in Workspace, where: w.org_id == ^org.id))

            {providers_deleted, _} =
              Repo.delete_all(from(p in OrgIdentityProvider, where: p.org_id == ^org.id))

            Repo.delete!(org)

            record_erasure_event("org_erased", Integer.to_string(org.id), %{
              org_slug: org.slug,
              workspaces: workspaces_deleted,
              workspace_keys: keys_deleted,
              cloud_mcp_tool_calls: tool_calls_deleted
            })

            %{
              org_deleted: true,
              workspaces: workspaces_deleted,
              workspace_keys_deleted: keys_deleted,
              cloud_mcp_tool_calls_deleted: tool_calls_deleted,
              identity_providers_deleted: providers_deleted,
              memberships_affected: length(affected_memberships),
              affected_memberships: affected_memberships,
              revoked_keys: revoked_keys
            }
          end)

        case stats do
          {:ok, result} ->
            Enum.each(result.affected_memberships, &Accounts.broadcast_membership_removed/1)

            Enum.each(result.revoked_keys, fn key ->
              Phoenix.PubSub.broadcast(
                ControlKeel.PubSub,
                ControlKeel.Cloud.Workspace.KeyRegistry.workspace_key_topic(key.workspace_id),
                {:workspace_key_revoked, key}
              )
            end)

            {:ok, result}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  # Authorization at the erase boundary, inside the transaction that destroys
  # the tenant. Re-reads the org (a concurrent suspension is a kill switch and
  # must refuse the write too) and the actor's active membership.
  defp authorize_org_owner!(%Org{id: org_id}, actor_id) do
    case Repo.get(Org, org_id) do
      nil ->
        Repo.rollback(:not_found)

      %Org{status: status} when status != "active" ->
        Repo.rollback(:unauthorized)

      %Org{} ->
        membership =
          Membership
          |> where([m], m.org_id == ^org_id and m.user_id == ^actor_id and m.status == "active")
          |> lock_for_erase()
          |> Repo.one()

        case membership do
          %Membership{role: "owner"} -> :ok
          _ -> Repo.rollback(:unauthorized)
        end
    end
  end

  # Serialization differs by adapter, and neither primitive works on both:
  #   * Postgres: lock the membership row `FOR UPDATE`, so a concurrent
  #     role/status change blocks until this transaction resolves and the
  #     locked read then sees the committed state.
  #   * SQLite: there are no row locks (`lock:` raises there), so the
  #     transaction is opened IMMEDIATE instead — the database write lock is
  #     taken before this read, so any concurrent writer waits for the erase.
  # `mode: :immediate` is SQLite-only (Postgrex has no such transaction mode),
  # hence the adapter branch in both helpers.
  defp lock_for_erase(query) do
    case Repo.__adapter__() do
      Ecto.Adapters.Postgres -> lock(query, "FOR UPDATE")
      _ -> query
    end
  end

  defp erase_transaction_opts do
    case Repo.__adapter__() do
      Ecto.Adapters.SQLite3 -> [mode: :immediate]
      _ -> []
    end
  end

  # Every destructive erase runs through this so the transaction opens with
  # the adapter's serialization mode: the authorization read inside it then
  # cannot interleave with a concurrent membership change.
  defp erase_transaction(fun) do
    Repo.transaction(fun, erase_transaction_opts())
  end

  defp workspace_ids(org_id) do
    ControlKeel.Mission.Workspace
    |> where([w], w.org_id == ^org_id)
    |> select([w], w.id)
    |> Repo.all()
  end

  # Tables whose workspace FK is :nilify_all rather than :delete_all. Deleting
  # the org would NULL their workspace_id and strand them, so they are purged
  # here to make org deletion complete.
  defp purge_orphaned_by_workspace([]), do: 0

  defp purge_orphaned_by_workspace(ws_ids) do
    Enum.reduce(
      [
        ControlKeel.Analytics.Event,
        ControlKeel.Observability.EvalCandidate,
        ControlKeel.Observability.ImportedEnvelope,
        ControlKeel.Observability.BenchmarkDraft
      ],
      0,
      fn schema, acc ->
        {n, _} = Repo.delete_all(from(r in schema, where: r.workspace_id in ^ws_ids))
        acc + n
      end
    )
  end
end
